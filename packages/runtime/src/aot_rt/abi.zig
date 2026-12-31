//! Stable C/Zig Runtime ABI (`libhome-aot-rt`) called directly by AOT-compiled native code (#1077, D017).
//!
//! All values cross in 64-bit registers as NaN-boxed `u64` (`nanbox.Value`). Zero FFI marshalling,
//! zero JIT threads, zero parser/bytecode VM unless explicitly enabled.

const std = @import("std");
const nb = @import("nanbox.zig");
const cs = @import("compiled_shape.zig");
const arrays = @import("compiled_array.zig");
const sm = @import("stackmap.zig");
const fm = @import("feature_mask.zig");
const http_request = @import("http_request.zig");
const windows = @import("windows.zig");
const sockets = if (is_windows) @import("sockets_win32.zig") else @import("sockets_posix.zig");
const node_path = if (is_windows) @import("path_win32.zig") else @import("path_posix.zig");

const Value = nb.Value;
const StrCell = nb.StrCell;
const AotObjectHeader = cs.AotObjectHeader;
const CompiledShape = cs.CompiledShape;
const AotHeap = sm.AotHeap;

/// Per-site monomorphic inline cache living in `.data` beside dynamic `get_prop`/`set_prop` sites.
pub const PropIcSlot = extern struct {
    cached_shape: ?*const CompiledShape = null,
    slot_index: u16 = 0,
    kind: cs.FieldKind = .nanbox,
    _pad: [5]u8 = @splat(0),
};

/// Stackless coroutine / Promise continuation queued on the AOT microtask loop (#1085).
pub const Microtask = struct {
    resume_fn: *const fn (*AotRuntime, *anyopaque, u64, bool) callconv(.c) void,
    state_ptr: *anyopaque,
    value_bits: u64,
    is_throw: bool,
};

pub const PromiseState = enum(u8) { pending = 0, fulfilled = 1, rejected = 2 };

pub const PromiseCell = struct {
    state: PromiseState = .pending,
    result_bits: u64 = Value.undefinedVal().bits(),
    waiters: std.ArrayListUnmanaged(struct {
        resume_fn: *const fn (*AotRuntime, *anyopaque, u64, bool) callconv(.c) void,
        state_ptr: *anyopaque,
    }) = .empty,
};

pub const PcLocation = extern struct {
    pc: u64,
    fn_name: [*]const u8,
    fn_name_len: u32,
    file_name: [*]const u8,
    file_name_len: u32,
    line: u32,
    col: u32,
};

/// Root runtime context owned by an AOT-compiled process.
pub const AotRuntime = struct {
    allocator: std.mem.Allocator,
    heap: AotHeap,
    features: fm.RuntimeFeatureMask,
    current_exception: ?Value = null,
    microtasks: std.ArrayListUnmanaged(Microtask) = .empty,
    microtask_head: usize = 0,
    draining_microtasks: bool = false,
    promises: std.ArrayListUnmanaged(*PromiseCell) = .empty,
    promise_index: std.AutoHashMapUnmanaged(usize, *PromiseCell) = .empty,
    pc_table: []const PcLocation = &.{},
    /// Optional captured stdout buffer for deterministic in-process testing.
    test_stdout: ?*std.ArrayListUnmanaged(u8) = null,

    fn visitRuntimeRoots(ctx: ?*anyopaque, heap: *AotHeap, to_bump: *usize) void {
        const self: *AotRuntime = @ptrCast(@alignCast(ctx orelse return));
        if (self.current_exception) |*exc| {
            heap.visitRootSlot(exc, to_bump);
        }
        if (self.microtask_head < self.microtasks.items.len) {
            for (self.microtasks.items[self.microtask_head..]) |*mt| {
                heap.visitRawHeapPtr(&mt.state_ptr, to_bump);
                var v = Value.fromBits(mt.value_bits);
                heap.visitRootSlot(&v, to_bump);
                mt.value_bits = v.bits();
            }
        }
        for (self.promises.items) |p| {
            var v = Value.fromBits(p.result_bits);
            heap.visitRootSlot(&v, to_bump);
            p.result_bits = v.bits();
            for (p.waiters.items) |*w| {
                heap.visitRawHeapPtr(&w.state_ptr, to_bump);
            }
        }
    }

    pub fn create(allocator: std.mem.Allocator, features: fm.RuntimeFeatureMask) !*AotRuntime {
        const rt = try allocator.create(AotRuntime);
        errdefer allocator.destroy(rt);
        rt.* = .{
            .allocator = allocator,
            .heap = try AotHeap.init(allocator, 256 * 1024),
            .features = features,
        };
        rt.heap.extra_root_ctx = rt;
        rt.heap.extra_root_fn = visitRuntimeRoots;
        return rt;
    }

    pub fn destroy(self: *AotRuntime) void {
        for (self.promises.items) |p| {
            p.waiters.deinit(self.allocator);
            self.allocator.destroy(p);
        }
        self.promise_index.deinit(self.allocator);
        self.promises.deinit(self.allocator);
        self.microtasks.deinit(self.allocator);
        self.heap.deinit();
        self.allocator.destroy(self);
    }

    pub fn writeStdout(self: *AotRuntime, bytes: []const u8) void {
        if (self.test_stdout) |buf| {
            buf.appendSlice(self.allocator, bytes) catch {};
            return;
        }
        writeAllFd(1, bytes);
    }
};

const is_windows = @import("builtin").os.tag == .windows;

const win32 = struct {
    const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));
    const STD_ERROR_HANDLE: u32 = @bitCast(@as(i32, -12));
    extern "kernel32" fn GetStdHandle(id: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn WriteFile(file: ?*anyopaque, buf: [*]const u8, len: u32, written: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetSystemTimePreciseAsFileTime(time: *[2]u32) callconv(.winapi) void;
    extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(frequency: *i64) callconv(.winapi) c_int;
    extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
    const BCRYPT_USE_SYSTEM_PREFERRED_RNG: u32 = 0x0000_0002;
    extern "bcrypt" fn BCryptGenRandom(hAlgorithm: ?*anyopaque, pbBuffer: [*]u8, cbBuffer: u32, dwFlags: u32) callconv(.winapi) i32;
};

/// Writes to standard output (1) or standard error (2) as is.
fn writeAllFd(fd: c_int, bytes: []const u8) void {
    var off: usize = 0;
    if (comptime is_windows) {
        // Not the C runtime: its text mode turns every `\n` into `\r\n`.
        const file = win32.GetStdHandle(if (fd == 2) win32.STD_ERROR_HANDLE else win32.STD_OUTPUT_HANDLE);
        while (off < bytes.len) {
            var written: u32 = 0;
            const chunk: u32 = @intCast(@min(bytes.len - off, 1 << 30));
            if (win32.WriteFile(file, bytes.ptr + off, chunk, &written, null) == 0 or written == 0) return;
            off += written;
        }
        return;
    }
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        if (n < 0 and std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
        break;
    }
}

pub export fn __home_rt_noop() callconv(.c) void {}

// ============================================================================
// Exported C ABI (`__home_rt_*`) called by AArch64 / x86-64 AOT machine code
// ============================================================================

pub export fn __home_rt_init(feature_bits: u32) callconv(.c) ?*AotRuntime {
    return AotRuntime.create(std.heap.c_allocator, .{ .bits = feature_bits }) catch null;
}

pub export fn __home_rt_shutdown(rt: *AotRuntime) callconv(.c) void {
    rt.destroy();
}

pub export fn __home_rt_alloc_aot_obj(rt: *AotRuntime, shape: *const CompiledShape) callconv(.c) u64 {
    const obj = rt.heap.allocAotObject(shape) catch return Value.undefinedVal().bits();
    return Value.fromObjectPtr(obj).bits();
}

pub export fn __home_rt_get_prop_ic(
    rt: *AotRuntime,
    obj_bits: u64,
    key_ptr: [*]const u8,
    key_len: u32,
    ic: ?*PropIcSlot,
) callconv(.c) u64 {
    _ = rt;
    const v = Value.fromBits(obj_bits);
    if (v.tag() == .string) {
        const key = key_ptr[0..key_len];
        if (std.mem.eql(u8, key, "length")) {
            return Value.fromI64(@intCast(v.strSlice().len)).bits();
        }
        return Value.undefinedVal().bits();
    }
    if (v.tag() == .array) {
        const key = key_ptr[0..key_len];
        if (std.mem.eql(u8, key, "length")) {
            return Value.fromI64(v.asPtr(sm.ArrayCell).len).bits();
        }
        return Value.undefinedVal().bits();
    }
    if (v.tag() != .object) return Value.undefinedVal().bits();
    const obj = v.asPtr(AotObjectHeader);

    // Monomorphic IC fast path (no overflow deletions).
    if (obj.shape) |shape| {
        if (ic) |slot| {
            if (slot.cached_shape == shape and obj.overflow == null) {
                const raw = obj.readRawSlot(slot.slot_index);
                return switch (slot.kind) {
                    .nanbox, .aot_obj, .js_string, .js_array => raw,
                    .i32_val => Value.fromI32(@bitCast(@as(u32, @truncate(raw)))).bits(),
                    .i64_val => Value.fromI64(@bitCast(raw)).bits(),
                    .f64_val => Value.fromNumber(@bitCast(raw)).bits(),
                    .bool_val => Value.fromBool(raw != 0).bits(),
                };
            }
        }

        const key = key_ptr[0..key_len];
        if (ic) |slot| {
            if (shape.findField(key)) |f| {
                slot.cached_shape = shape;
                slot.slot_index = f.slot_index;
                slot.kind = f.kind;
            }
        }
        return obj.getProperty(key).bits();
    }
    return obj.getProperty(key_ptr[0..key_len]).bits();
}

fn jsFloatToI32(n: f64) i32 {
    if (!std.math.isFinite(n) or n == 0.0) return 0;
    const trunc = @trunc(n);
    const mod_val = @rem(trunc, 4294967296.0);
    var iv: i64 = @intFromFloat(mod_val);
    if (iv >= 2147483648) iv -= 4294967296 else if (iv < -2147483648) iv += 4294967296;
    return @intCast(iv);
}

fn jsFloatToI64(n: f64) i64 {
    if (!std.math.isFinite(n) or n == 0.0) return 0;
    if (n >= 9223372036854774784.0) return std.math.maxInt(i64);
    if (n <= -9223372036854775808.0) return std.math.minInt(i64);
    return @intFromFloat(@trunc(n));
}

pub export fn __home_rt_set_prop_ic(
    rt: *AotRuntime,
    obj_bits: u64,
    key_ptr: [*]const u8,
    key_len: u32,
    val_bits: u64,
    ic: ?*PropIcSlot,
) callconv(.c) u64 {
    const v = Value.fromBits(obj_bits);
    if (v.tag() != .object) return val_bits;
    const obj = v.asPtr(AotObjectHeader);
    const shape_frozen = if (obj.shape) |s| s.isFrozen() else false;
    if ((obj.flags & cs.ObjectFlags.frozen) != 0 or shape_frozen) return val_bits;

    // Monomorphic IC fast path: O(1) inline slot write without key hash/search.
    if (obj.shape) |shape| {
        if (ic) |slot| {
            if (slot.cached_shape == shape and obj.overflow == null) {
                const val = Value.fromBits(val_bits);
                const raw: u64 = switch (slot.kind) {
                    .nanbox, .aot_obj, .js_string, .js_array => val_bits,
                    .i32_val => @as(u32, @bitCast(jsFloatToI32(val.toNumber()))),
                    .i64_val => @bitCast(jsFloatToI64(val.toNumber())),
                    .f64_val => @bitCast(val.toNumber()),
                    .bool_val => @intFromBool(val.toBoolean()),
                };
                obj.writeRawSlot(slot.slot_index, raw);
                return val_bits;
            }
        }
    }

    const key = key_ptr[0..key_len];
    const val = Value.fromBits(val_bits);
    if (obj.shape) |shape| {
        if (shape.findField(key)) |f| {
            if (ic) |slot| {
                slot.cached_shape = shape;
                slot.slot_index = f.slot_index;
                slot.kind = f.kind;
            }
            if (obj.overflow) |ov| {
                ov.clearInlineDeleted(f.slot_index);
            }
            const raw: u64 = switch (f.kind) {
                .nanbox, .aot_obj, .js_string, .js_array => val_bits,
                .i32_val => @as(u32, @bitCast(jsFloatToI32(val.toNumber()))),
                .i64_val => @bitCast(jsFloatToI64(val.toNumber())),
                .f64_val => @bitCast(val.toNumber()),
                .bool_val => @intFromBool(val.toBoolean()),
            };
            obj.writeRawSlot(f.slot_index, raw);
            return val_bits;
        }
    }

    _ = obj.setProperty(rt.allocator, key, val) catch false;
    if (obj.overflow != null) rt.heap.has_overflow_maps = true;
    return val_bits;
}

pub export fn __home_rt_alloc_array(rt: *AotRuntime, initial_cap: u32) callconv(.c) u64 {
    const cap = @max(initial_cap, 4);
    const backing = rt.allocator.alloc(Value, cap) catch return Value.undefinedVal().bits();
    rt.heap.aux_value_allocs.ensureUnusedCapacity(rt.heap.allocator, 1) catch {
        rt.allocator.free(backing);
        return Value.undefinedVal().bits();
    };
    const mem = rt.heap.allocRawUninit(@sizeOf(sm.ArrayCell)) catch {
        rt.allocator.free(backing);
        return Value.undefinedVal().bits();
    };
    const arr: *sm.ArrayCell = @ptrCast(mem.ptr);
    arr.* = .{
        .gc = nb.GcHeader.init(.array, @sizeOf(sm.ArrayCell), false),
        .len = 0,
        .cap = cap,
        .data = backing.ptr,
    };
    rt.heap.aux_value_allocs.putAssumeCapacity(@intFromPtr(backing.ptr), backing.len);
    return Value.fromArrayPtr(arr).bits();
}

pub export fn __home_rt_array_push(rt: *AotRuntime, arr_bits: u64, val_bits: u64) callconv(.c) u64 {
    const v = Value.fromBits(arr_bits);
    if (v.tag() != .array) return Value.fromI64(0).bits();
    const arr = v.asPtr(sm.ArrayCell);
    if (arr.len >= arr.cap) {
        const doubled = std.math.mul(u32, arr.cap, 2) catch return Value.fromI64(arr.len).bits();
        const new_cap = @max(doubled, 8);
        const new_buf = rt.allocator.alloc(Value, new_cap) catch return Value.fromI64(arr.len).bits();
        if (arr.data) |old| {
            @memcpy(new_buf[0..arr.len], old[0..arr.len]);
        }
        // O(1) swap & free of old backing slice via AutoHashMap index.
        rt.heap.replaceAuxValues(arr.data, new_buf);
        arr.data = new_buf.ptr;
        arr.cap = new_cap;
    }
    arr.data.?[arr.len] = Value.fromBits(val_bits);
    arr.len += 1;
    return Value.fromI64(arr.len).bits();
}

pub export fn __home_rt_get_elem(arr_bits: u64, index: i64) callconv(.c) u64 {
    const v = Value.fromBits(arr_bits);
    if (v.tag() != .array or index < 0) return Value.undefinedVal().bits();
    const arr = v.asPtr(sm.ArrayCell);
    const idx: usize = @intCast(index);
    if (idx >= arr.len) return Value.undefinedVal().bits();
    return arr.data.?[idx].bits();
}

pub export fn __home_rt_set_elem(arr_bits: u64, index: i64, val_bits: u64) callconv(.c) u64 {
    const v = Value.fromBits(arr_bits);
    if (v.tag() != .array or index < 0) return val_bits;
    const arr = v.asPtr(sm.ArrayCell);
    const idx: usize = @intCast(index);
    if (idx < arr.len) {
        arr.data.?[idx] = Value.fromBits(val_bits);
    }
    return val_bits;
}

pub export fn __home_rt_alloc_closure(
    rt: *AotRuntime,
    fn_ptr: *const anyopaque,
    arity: u16,
    env_len: u16,
) callconv(.c) u64 {
    // Allocate `env` and reserve aux tracking capacity BEFORE allocating the GC cell
    // so an OOM can never leave a zeroed 32-byte ClosureCell header in `from_space`.
    var env_slice: ?[]Value = null;
    if (env_len > 0) {
        const env = rt.allocator.alloc(Value, env_len) catch return Value.undefinedVal().bits();
        @memset(env, Value.undefinedVal());
        rt.heap.aux_value_allocs.ensureUnusedCapacity(rt.allocator, 1) catch {
            rt.allocator.free(env);
            return Value.undefinedVal().bits();
        };
        env_slice = env;
    }
    const mem = rt.heap.allocRaw(@sizeOf(sm.ClosureCell)) catch {
        if (env_slice) |env| rt.allocator.free(env);
        return Value.undefinedVal().bits();
    };
    if (env_slice) |env| {
        rt.heap.aux_value_allocs.putAssumeCapacity(@intFromPtr(env.ptr), env.len);
    }
    const clo: *sm.ClosureCell = @ptrCast(mem.ptr);
    clo.* = .{
        .gc = nb.GcHeader.init(.closure, @sizeOf(sm.ClosureCell), false),
        .fn_ptr = fn_ptr,
        .arity = arity,
        .env_len = env_len,
        .env = if (env_slice) |env| env.ptr else null,
    };
    return Value.fromClosurePtr(clo).bits();
}

pub export fn __home_rt_alloc_cell(rt: *AotRuntime, init_bits: u64) callconv(.c) u64 {
    const cell = rt.heap.allocBoxCell(Value.fromBits(init_bits)) catch return Value.undefinedVal().bits();
    return Value.fromObjectPtr(cell).bits();
}

pub export fn __home_rt_str_new(rt: *AotRuntime, ptr: [*]const u8, len: u32) callconv(.c) u64 {
    const s = rt.heap.allocString(ptr[0..len]) catch return Value.undefinedVal().bits();
    return Value.fromStringPtr(s).bits();
}

pub export fn __home_rt_str_concat(rt: *AotRuntime, a_bits: u64, b_bits: u64) callconv(.c) u64 {
    const av = Value.fromBits(a_bits);
    const bv = Value.fromBits(b_bits);
    // Fast path: both operands are already strings -> single allocation, zero formatValueAlloc.
    if (av.tag() == .string and bv.tag() == .string) {
        const sa = av.strSlice();
        const sb = bv.strSlice();
        if (sa.len == 0) return b_bits;
        if (sb.len == 0) return a_bits;
        const s = rt.heap.allocStringConcat(sa, sb) catch return Value.undefinedVal().bits();
        return Value.fromStringPtr(s).bits();
    }
    const a_txt = formatValueAlloc(rt.allocator, av) catch return Value.undefinedVal().bits();
    defer rt.allocator.free(a_txt);
    const b_txt = formatValueAlloc(rt.allocator, bv) catch return Value.undefinedVal().bits();
    defer rt.allocator.free(b_txt);
    const s = rt.heap.allocStringConcat(a_txt, b_txt) catch return Value.undefinedVal().bits();
    return Value.fromStringPtr(s).bits();
}

pub export fn __home_rt_add(rt: *AotRuntime, a_bits: u64, b_bits: u64) callconv(.c) u64 {
    const a = Value.fromBits(a_bits);
    const b = Value.fromBits(b_bits);
    if (a.isNumber() and b.isNumber()) {
        return Value.fromNumber(a.asNumber() + b.asNumber()).bits();
    }
    if (a.tag() == .string or b.tag() == .string) {
        return __home_rt_str_concat(rt, a_bits, b_bits);
    }
    return Value.fromNumber(a.toNumber() + b.toNumber()).bits();
}

pub export fn __home_rt_sub(a_bits: u64, b_bits: u64) callconv(.c) u64 {
    const a = Value.fromBits(a_bits);
    const b = Value.fromBits(b_bits);
    if (a.isNumber() and b.isNumber()) return Value.fromNumber(a.asNumber() - b.asNumber()).bits();
    return Value.fromNumber(a.toNumber() - b.toNumber()).bits();
}

pub export fn __home_rt_mul(a_bits: u64, b_bits: u64) callconv(.c) u64 {
    const a = Value.fromBits(a_bits);
    const b = Value.fromBits(b_bits);
    if (a.isNumber() and b.isNumber()) return Value.fromNumber(a.asNumber() * b.asNumber()).bits();
    return Value.fromNumber(a.toNumber() * b.toNumber()).bits();
}

pub export fn __home_rt_div(a_bits: u64, b_bits: u64) callconv(.c) u64 {
    return Value.fromNumber(Value.fromBits(a_bits).toNumber() / Value.fromBits(b_bits).toNumber()).bits();
}

pub export fn __home_rt_mod(a_bits: u64, b_bits: u64) callconv(.c) u64 {
    return Value.fromNumber(@rem(Value.fromBits(a_bits).toNumber(), Value.fromBits(b_bits).toNumber())).bits();
}

pub export fn __home_rt_strict_eq(a_bits: u64, b_bits: u64) callconv(.c) u64 {
    return Value.fromBool(Value.strictEquals(Value.fromBits(a_bits), Value.fromBits(b_bits))).bits();
}

pub export fn __home_rt_eq(a_bits: u64, b_bits: u64) callconv(.c) u64 {
    return Value.fromBool(Value.looseEquals(Value.fromBits(a_bits), Value.fromBits(b_bits))).bits();
}

pub export fn __home_rt_lt(a_bits: u64, b_bits: u64) callconv(.c) u64 {
    const va = Value.fromBits(a_bits);
    const vb = Value.fromBits(b_bits);
    if (va.tag() == .string and vb.tag() == .string) {
        const sa = va.strSlice();
        const sb = vb.strSlice();
        return Value.fromBool(std.mem.order(u8, sa, sb) == .lt).bits();
    }
    return Value.fromBool(va.toNumber() < vb.toNumber()).bits();
}

pub export fn __home_rt_to_boolean(val_bits: u64) callconv(.c) u8 {
    return @intFromBool(Value.fromBits(val_bits).toBoolean());
}

pub export fn __home_rt_typeof(rt: *AotRuntime, val_bits: u64) callconv(.c) u64 {
    const v = Value.fromBits(val_bits);
    const label: []const u8 = if (v.isNumber())
        "number"
    else switch (v.tag() orelse .undefined) {
        .undefined => "undefined",
        .boolean => "boolean",
        .string => "string",
        .closure => "function",
        .null, .object, .array => "object",
    };
    return __home_rt_str_new(rt, label.ptr, @intCast(label.len));
}

pub export fn __home_rt_throw(rt: *AotRuntime, exc_bits: u64) callconv(.c) void {
    rt.current_exception = Value.fromBits(exc_bits);
}

pub export fn __home_rt_has_exception(rt: *const AotRuntime) callconv(.c) u8 {
    return @intFromBool(rt.current_exception != null);
}

pub export fn __home_rt_take_exception(rt: *AotRuntime) callconv(.c) u64 {
    const exc = rt.current_exception orelse return Value.undefinedVal().bits();
    rt.current_exception = null;
    return exc.bits();
}

pub export fn __home_rt_promise_new(rt: *AotRuntime) callconv(.c) ?*PromiseCell {
    const p = rt.allocator.create(PromiseCell) catch return null;
    p.* = .{};
    rt.promises.append(rt.allocator, p) catch {
        rt.allocator.destroy(p);
        return null;
    };
    rt.promise_index.put(rt.allocator, @intFromPtr(p), p) catch {};
    return p;
}

var g_default_rt: ?*AotRuntime = null;

fn getDefaultRuntime() ?*AotRuntime {
    if (g_default_rt) |rt| return rt;
    const rt = AotRuntime.create(std.heap.c_allocator, .{}) catch return null;
    g_default_rt = rt;
    return rt;
}

pub export fn __home_rt_default_runtime() callconv(.c) ?*AotRuntime {
    return getDefaultRuntime();
}

pub export fn __home_rt_promise_new_simple() callconv(.c) ?*PromiseCell {
    const rt = getDefaultRuntime() orelse return null;
    return __home_rt_promise_new(rt);
}

pub export fn __home_rt_promise_resolve(rt_opt: ?*AotRuntime, p: *PromiseCell, val_bits: u64) callconv(.c) void {
    if (p.state != .pending) return;
    p.state = .fulfilled;
    p.result_bits = val_bits;
    const rt = rt_opt orelse getDefaultRuntime() orelse {
        p.waiters.clearRetainingCapacity();
        return;
    };
    for (p.waiters.items) |w| {
        rt.microtasks.append(rt.allocator, .{
            .resume_fn = w.resume_fn,
            .state_ptr = w.state_ptr,
            .value_bits = val_bits,
            .is_throw = false,
        }) catch {};
    }
    p.waiters.clearRetainingCapacity();
}

pub export fn __home_rt_promise_reject(rt_opt: ?*AotRuntime, p: *PromiseCell, err_bits: u64) callconv(.c) void {
    if (p.state != .pending) return;
    p.state = .rejected;
    p.result_bits = err_bits;
    const rt = rt_opt orelse getDefaultRuntime() orelse {
        p.waiters.clearRetainingCapacity();
        return;
    };
    for (p.waiters.items) |w| {
        rt.microtasks.append(rt.allocator, .{
            .resume_fn = w.resume_fn,
            .state_ptr = w.state_ptr,
            .value_bits = err_bits,
            .is_throw = true,
        }) catch {};
    }
    p.waiters.clearRetainingCapacity();
}

pub export fn __home_rt_await_attach(
    rt_opt: ?*AotRuntime,
    p: *PromiseCell,
    resume_fn: *const fn (*AotRuntime, *anyopaque, u64, bool) callconv(.c) void,
    state_ptr: *anyopaque,
) callconv(.c) void {
    const rt = rt_opt orelse getDefaultRuntime() orelse return;
    if (p.state == .pending) {
        p.waiters.append(rt.allocator, .{ .resume_fn = resume_fn, .state_ptr = state_ptr }) catch {};
    } else {
        rt.microtasks.append(rt.allocator, .{
            .resume_fn = resume_fn,
            .state_ptr = state_ptr,
            .value_bits = p.result_bits,
            .is_throw = (p.state == .rejected),
        }) catch {};
    }
}

/// NaN-box-safe `await` attachment called by `coroutine_lower.zig` (Finding #90):
/// O(1) lookup via `rt.promise_index` for tracked `PromiseCell`s; otherwise immediately
/// enqueues a microtask resuming with `awaited_bits` (ECMAScript `Promise.resolve(x)`).
pub export fn __home_rt_await_attach_val(
    rt_opt: ?*AotRuntime,
    awaited_bits: u64,
    resume_fn: *const fn (*AotRuntime, *anyopaque, u64, bool) callconv(.c) void,
    state_ptr: *anyopaque,
) callconv(.c) void {
    const rt = rt_opt orelse getDefaultRuntime() orelse return;
    const v = Value.fromBits(awaited_bits);
    if (v.tag() == .object) {
        const addr: usize = @intCast(v.payload());
        if (rt.promise_index.get(addr)) |p| {
            __home_rt_await_attach(rt, p, resume_fn, state_ptr);
            return;
        }
    }
    if (v.tag() == null) {
        const addr: usize = @truncate(awaited_bits);
        if (rt.promise_index.get(addr)) |p| {
            __home_rt_await_attach(rt, p, resume_fn, state_ptr);
            return;
        }
    }
    rt.microtasks.append(rt.allocator, .{
        .resume_fn = resume_fn,
        .state_ptr = state_ptr,
        .value_bits = awaited_bits,
        .is_throw = false,
    }) catch {};
}

/// Resolve an `AotObjectHeader` pointer from either a NaN-boxed `.object` value
/// or a verified raw pointer residing in the active nursery or GC heap.
/// Rejects arbitrary IEEE-754 `f64` bit patterns (e.g. `42.0`) so dynamic property
/// lookups on numbers never dereference invalid memory.
fn resolveAotObjectPtr(obj_bits: u64) ?*AotObjectHeader {
    if (obj_bits == 0) return null;
    const v = Value.fromBits(obj_bits);
    if (v.tag()) |t| {
        if (t != .object) return null;
        const addr: usize = @intCast(v.payload());
        if (addr == 0 or (addr & 7) != 0) return null;
        return @ptrFromInt(addr);
    }
    // Unboxed raw AOT object pointers have upper 16 bits == 0, are 8-byte aligned,
    // and live inside an active nursery slab or GC heap.
    if ((obj_bits >> 48) != 0) return null;
    const addr: usize = @truncate(obj_bits);
    if (addr < 4096 or (addr & 7) != 0) return null;
    if (g_nursery.contains(addr)) return @ptrFromInt(addr);
    if (g_default_rt) |rt| {
        if (rt.heap.contains(addr)) return @ptrFromInt(addr);
    }
    return null;
}

/// Names, slots and representations of the fields of a compiled object, by the shape id in its
/// header. The program fills this in before anything else runs, when it reads properties by name.
const ShapeField = struct { name: []const u8, slot: u16, kind: cs.FieldKind, elements: arrays.ElementKind };
var g_shape_fields: std.ArrayListUnmanaged(std.ArrayListUnmanaged(ShapeField)) = .empty;

pub export fn __home_rt_shape_field(shape_id: u64, slot: u64, kind: u64, name: ?*const SimpleStr) callconv(.c) void {
    const key = std.heap.c_allocator.dupe(u8, (name orelse return).slice()) catch return;
    const id = std.math.cast(usize, shape_id) orelse return;
    while (g_shape_fields.items.len <= id) g_shape_fields.append(std.heap.c_allocator, .empty) catch return;
    g_shape_fields.items[id].append(std.heap.c_allocator, .{
        .name = key,
        .slot = @intCast(slot),
        .kind = @enumFromInt(@as(u8, @truncate(kind & 0xFF))),
        .elements = .fromCode(@intCast((kind >> 8) & 0xFFFF)),
    }) catch return;
}

/// Class names by shape id. Objects without a class are not in it.
var g_shape_names: std.ArrayListUnmanaged([]const u8) = .empty;

pub export fn __home_rt_shape_name(shape_id: u64, name: ?*const SimpleStr) callconv(.c) void {
    const text = std.heap.c_allocator.dupe(u8, (name orelse return).slice()) catch return;
    const id = std.math.cast(usize, shape_id) orelse return;
    while (g_shape_names.items.len <= id) g_shape_names.append(std.heap.c_allocator, "") catch return;
    g_shape_names.items[id] = text;
}

pub fn className(obj: *const AotObjectHeader) []const u8 {
    const id: usize = @intCast(obj.gc.word >> 32);
    return if (id < g_shape_names.items.len) g_shape_names.items[id] else "";
}

/// Whether the cell at `addr`, which is in the heap, starts like a compiled object.
pub fn isCompiledObject(addr: usize) bool {
    const header = @as(*const nb.GcHeader, @ptrFromInt(addr)).*;
    if (header.kind() != .aot_object) return false;
    const size = header.sizeBytes();
    return size > AotObjectHeader.SLOTS_OFFSET and size % 8 == 0;
}

/// Compiled code also keeps pointers to objects and arrays unboxed. Box one that comes without its
/// type, and return any other value as it is.
pub fn boxedValue(bits: u64) Value {
    const v = Value.fromBits(bits);
    if (bits >> 48 != 0 or bits < 4096 or bits & 7 != 0) return v;
    const addr: usize = @intCast(bits);
    if (g_nursery.contains(addr)) {
        if (isCompiledObject(addr)) return Value.fromObjectPtr(@ptrFromInt(addr));
        if (!g_nursery.contains(addr + @sizeOf(PackedArray) - 1)) return v;
        const arr: *PackedArray = @ptrFromInt(addr);
        return if (arr.info.isValid()) Value.fromArrayPtr(arr) else v;
    }
    return if (resolveAotObjectPtr(bits)) |obj| Value.fromObjectPtr(obj) else v;
}

pub const Property = struct { key: []const u8, value: Value, elements: ?arrays.ElementKind = null };

/// The own properties of a compiled object, in the order they were added.
pub fn ownProperties(allocator: std.mem.Allocator, obj: *const AotObjectHeader) std.mem.Allocator.Error![]const Property {
    var out: std.ArrayListUnmanaged(Property) = .empty;
    const id: usize = @intCast(obj.gc.word >> 32);
    if (id != 0 and id < g_shape_fields.items.len) {
        for (g_shape_fields.items[id].items) |f| {
            try out.append(allocator, .{ .key = f.name, .value = readShapeField(obj, f), .elements = if (f.kind == .js_array) f.elements else null });
        }
    } else if (obj.shape) |sh| {
        for (sh.fieldSlice()) |fd| try out.append(allocator, .{ .key = fd.name.slice(), .value = obj.getProperty(fd.name.slice()) });
    }
    if (obj.overflow) |ov| {
        for (ov.entries.items) |entry| try out.append(allocator, .{ .key = entry.key, .value = entry.value });
    }
    return out.items;
}

fn findShapeField(obj: *const AotObjectHeader, key: []const u8) ?ShapeField {
    const id: usize = @intCast(obj.gc.word >> 32);
    if (id >= g_shape_fields.items.len) return null;
    for (g_shape_fields.items[id].items) |f| {
        if (std.mem.eql(u8, f.name, key)) return f;
    }
    return null;
}

fn readShapeField(obj: *const AotObjectHeader, f: ShapeField) Value {
    const raw = obj.readRawSlot(f.slot);
    const ptr: ?*anyopaque = if (raw >> 48 == 0) @ptrFromInt(raw) else null;
    return switch (f.kind) {
        .nanbox => Value.fromBits(raw),
        .i32_val => Value.fromI32(@bitCast(@as(u32, @truncate(raw)))),
        .i64_val => Value.fromI64(@bitCast(raw)),
        .f64_val => Value.fromNumber(@bitCast(raw)),
        .bool_val => Value.fromBool(raw != 0),
        // `null` and `undefined` are boxed, also among pointers.
        .aot_obj, .js_string, .js_array => if (ptr) |p| switch (f.kind) {
            .aot_obj => Value.fromObjectPtr(p),
            .js_string => Value.fromStringPtr(p),
            else => Value.fromArrayPtr(p),
        } else if (raw != 0) Value.fromBits(raw) else Value.undefinedVal(),
    };
}

fn writeShapeField(obj: *AotObjectHeader, f: ShapeField, val: Value) void {
    const raw: u64 = switch (f.kind) {
        .nanbox => val.bits(),
        .i32_val => @as(u32, @bitCast(@as(i32, @truncate(__home_rt_unbox_i64(val.bits()))))),
        .i64_val => @bitCast(__home_rt_unbox_i64(val.bits())),
        .f64_val => @bitCast(__home_rt_unbox_f64(val.bits())),
        .bool_val => @intFromBool(val.toBoolean()),
        .aot_obj, .js_string, .js_array => __home_rt_unbox_ptr(val.bits()),
    };
    obj.writeRawSlot(f.slot, raw);
}

/// A `.string` value as the string type of compiled code.
fn compiledStr(v: Value) ?*const SimpleStr {
    if (v.payload() == 0) return __home_rt_str_from_lit("", 0);
    const cell = v.strCell() orelse return v.asPtr(SimpleStr);
    return __home_rt_str_from_lit(cell.ptr, cell.len);
}

/// The pointer in a NaN-boxed string, object, array or closure; 0 for any other value.
/// Compiled code also keeps pointers unboxed, and those pass through.
pub export fn __home_rt_unbox_ptr(bits: u64) callconv(.c) u64 {
    const v = Value.fromBits(bits);
    if (v.tag()) |t| {
        return switch (t) {
            .string => @intFromPtr(compiledStr(v)),
            .object, .closure, .array => v.payload(),
            else => 0,
        };
    }
    return if (bits >> 48 == 0) bits else 0;
}

/// Box a pointer to a cell of the type `tag` says; a null pointer is `undefined`.
pub export fn __home_rt_box_ptr(ptr: ?*anyopaque, tag: u64) callconv(.c) u64 {
    const p = ptr orelse return Value.undefinedVal().bits();
    // The place of a pointer can also hold a boxed `null` or `undefined`.
    if (@intFromPtr(p) >> 48 != 0) return @intFromPtr(p);
    return switch (@as(nb.Tag, @enumFromInt(@as(u3, @intCast(tag))))) {
        .string => Value.fromStringPtr(p),
        .array => Value.fromArrayPtr(p),
        .closure => Value.fromClosurePtr(p),
        else => Value.fromObjectPtr(p),
    }.bits();
}

/// Box an array whose elements are what `elem_kind`, an `ElementKind`, says.
pub export fn __home_rt_box_arr(arr_opt: ?*PackedArray, elem_kind: i64) callconv(.c) u64 {
    const arr = arr_opt orelse return Value.undefinedVal().bits();
    // The place of an array can also hold a boxed `null` or `undefined`.
    const bits = @intFromPtr(arr);
    if (bits >> 48 != 0) return bits;
    arr.info.describe(.fromCode(elem_kind));
    return Value.fromArrayPtr(arr).bits();
}

/// Box an object or array whose type is only known when the program runs.
pub export fn __home_rt_box_any(bits: u64) callconv(.c) u64 {
    return boxedValue(bits).bits();
}

/// A copy of an array that holds its elements, which are what `elem_kind` says, as boxed values.
pub export fn __home_rt_packed_arr_box(arr_opt: ?*const PackedArray, elem_kind: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    if (@intFromPtr(arr) >> 48 != 0) return @constCast(arr);
    const out = __home_rt_packed_arr_clone(arr) orelse return null;
    const data = out.data orelse return out;
    const kind = arrays.ElementKind.fromCode(elem_kind);
    for (data[0..@intCast(out.len)], 0..) |*slot, i| slot.* = kind.boxed(i, slot.*).bits();
    return out;
}

/// Give a new typed array its fixed length.
pub export fn __home_rt_packed_arr_seal(arr_opt: ?*PackedArray) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    if (@intFromPtr(arr) >> 48 == 0) arr.info.fixed = true;
    return arr;
}

/// Standalone dynamic property read for `get_prop_ic` (handles both shaped and unshaped AOT objects).
pub export fn __home_rt_get_prop_dyn(obj_bits: u64, key_ptr: [*]const u8, key_len: u64) callconv(.c) u64 {
    const key = key_ptr[0..@intCast(key_len)];
    const v_raw = Value.fromBits(obj_bits);
    if (v_raw.tag()) |tag| {
        if (tag == .string and std.mem.eql(u8, key, "length")) {
            const slen: usize = if (compiledStr(v_raw)) |ss| ss.len else 0;
            return Value.fromNumber(@floatFromInt(slen)).bits();
        }
        if (tag == .array and std.mem.eql(u8, key, "length")) {
            const arr: *const PackedArray = v_raw.asPtr(PackedArray);
            return Value.fromNumber(@floatFromInt(arr.len)).bits();
        }
    }
    const obj = resolveAotObjectPtr(obj_bits) orelse return Value.undefinedVal().bits();
    if (obj.shape != null) {
        return obj.getProperty(key).bits();
    }
    if (obj.overflow) |ov| {
        if (ov.get(key)) |val| return val.bits();
    }
    if (findShapeField(obj, key)) |f| return readShapeField(obj, f).bits();
    return Value.undefinedVal().bits();
}

/// Standalone dynamic property write for `set_prop_ic` (handles both shaped and unshaped AOT objects).
pub export fn __home_rt_set_prop_dyn(obj_bits: u64, key_ptr: [*]const u8, key_len: u64, val_bits: u64) callconv(.c) void {
    const obj = resolveAotObjectPtr(obj_bits) orelse return;
    if ((obj.flags & cs.ObjectFlags.frozen) != 0) return;
    const key = key_ptr[0..@intCast(key_len)];
    const val = Value.fromBits(val_bits);
    if (obj.shape != null) {
        _ = obj.setProperty(std.heap.c_allocator, key, val) catch false;
        return;
    }
    if (findShapeField(obj, key)) |f| return writeShapeField(obj, f, val);
    if ((obj.flags & cs.ObjectFlags.sealed) != 0) {
        if (obj.overflow) |ov| {
            if (ov.get(key) != null) ov.put(key, val) catch {};
        }
        return;
    }
    if (obj.overflow == null) {
        obj.overflow = cs.OverflowMap.create(std.heap.c_allocator) catch return;
        obj.flags |= cs.ObjectFlags.has_overflow;
    }
    obj.overflow.?.put(key, val) catch {};
}

/// Standalone dynamic property delete for JS `delete obj.prop` (returns 1 on success, 0 if frozen/sealed).
pub export fn __home_rt_delete_prop_dyn(obj_bits: u64, key_ptr: [*]const u8, key_len: u64) callconv(.c) i64 {
    const obj = resolveAotObjectPtr(obj_bits) orelse return 1;
    if ((obj.flags & (cs.ObjectFlags.frozen | cs.ObjectFlags.sealed)) != 0) return 0;
    const key = key_ptr[0..@intCast(key_len)];
    if (obj.shape != null) {
        return if (obj.deleteProperty(std.heap.c_allocator, key) catch true) 1 else 0;
    }
    if (obj.overflow) |ov| {
        _ = ov.deleteKey(key);
    }
    return 1;
}

/// Standalone dynamic `key in obj` check (returns 1 if present, else 0).
pub export fn __home_rt_has_prop_dyn(obj_bits: u64, key_ptr: [*]const u8, key_len: u64) callconv(.c) i64 {
    const obj = resolveAotObjectPtr(obj_bits) orelse return 0;
    const key = key_ptr[0..@intCast(key_len)];
    if (obj.shape) |shape| {
        if (shape.findField(key)) |f| {
            if (obj.overflow) |ov| {
                if (ov.isInlineDeleted(f.slot_index)) {
                    return if (ov.get(key) != null) 1 else 0;
                }
            }
            return 1;
        }
    }
    if (obj.overflow) |ov| {
        if (ov.get(key) != null) return 1;
    }
    return if (findShapeField(obj, key) != null) 1 else 0;
}

/// Standalone dynamic property delete taking a `SimpleStr` key (for `delete obj.prop` / `delete obj[k]`).
pub export fn __home_rt_delete_prop_str(obj_bits: u64, key_opt: ?*const SimpleStr) callconv(.c) i64 {
    const key = (key_opt orelse return 1).slice();
    return __home_rt_delete_prop_dyn(obj_bits, key.ptr, key.len);
}

/// Standalone dynamic `key in obj` check taking a `SimpleStr` key.
pub export fn __home_rt_has_prop_str(obj_bits: u64, key_opt: ?*const SimpleStr) callconv(.c) i64 {
    const key = (key_opt orelse return 0).slice();
    return __home_rt_has_prop_dyn(obj_bits, key.ptr, key.len);
}

/// Exact ECMAScript nullish check (`val === null || val === undefined`) for NaN-boxed `Value` bits.
pub export fn __home_rt_is_nullish_nanbox(val_bits: u64) callconv(.c) i64 {
    const v = Value.fromBits(val_bits);
    const t = v.tag() orelse return 0;
    return if (t == .null or t == .undefined) 1 else 0;
}

/// Exact ECMAScript `val === undefined` check for NaN-boxed `Value` bits (used by destructuring defaults).
pub export fn __home_rt_is_undef_nanbox(val_bits: u64) callconv(.c) i64 {
    const v = Value.fromBits(val_bits);
    const t = v.tag() orelse return 0;
    return if (t == .undefined) 1 else 0;
}

pub export fn __home_rt_run_microtasks(rt: *AotRuntime) callconv(.c) void {
    if (rt.draining_microtasks) return;
    rt.draining_microtasks = true;
    defer rt.draining_microtasks = false;
    while (rt.microtask_head < rt.microtasks.items.len) {
        const task = rt.microtasks.items[rt.microtask_head];
        rt.microtask_head += 1;
        task.resume_fn(rt, task.state_ptr, task.value_bits, task.is_throw);
        // Periodically compact drained prefix so long chains stay O(1) memory.
        if (rt.microtask_head >= 64 and rt.microtask_head * 2 >= rt.microtasks.items.len) {
            const rem = rt.microtasks.items.len - rt.microtask_head;
            if (rem > 0) {
                std.mem.copyForwards(Microtask, rt.microtasks.items[0..rem], rt.microtasks.items[rt.microtask_head..]);
            }
            rt.microtasks.items.len = rem;
            rt.microtask_head = 0;
        }
    }
    rt.microtasks.clearRetainingCapacity();
    rt.microtask_head = 0;
}

pub export fn __home_rt_gc_collect(rt: *AotRuntime) callconv(.c) void {
    rt.heap.collect();
}

pub export fn __home_rt_root_push(rt: *AotRuntime, slot: *u64) callconv(.c) void {
    rt.heap.pinned_roots.append(rt.allocator, @ptrCast(slot)) catch {};
}

pub export fn __home_rt_root_pop(rt: *AotRuntime, count: u32) callconv(.c) void {
    const n: usize = @min(@as(usize, count), rt.heap.pinned_roots.items.len);
    rt.heap.pinned_roots.items.len -= n;
}

pub export fn __home_rt_print_val(rt: *AotRuntime, val_bits: u64) callconv(.c) void {
    const txt = formatValueAlloc(rt.allocator, Value.fromBits(val_bits)) catch return;
    defer rt.allocator.free(txt);
    rt.writeStdout(txt);
    rt.writeStdout("\n");
}

pub export fn __home_rt_print_i64(rt: *AotRuntime, n: i64) callconv(.c) void {
    var buf: [32]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "{d}\n", .{n}) catch return;
    rt.writeStdout(txt);
}

/// Zero-copy / bump-allocated string header used by AOT-compiled native code.
/// Caches ASCII status and UTF-16 code-unit length so repeated `str.length` and
/// `str.charCodeAt(i)` calls run in O(1) instead of O(N) per call.
pub const SimpleStr = extern struct {
    ptr: [*]const u8,
    len: u64,
    /// Cached UTF-16 code unit length (`-1` when uncomputed).
    utf16_len: i64 = -1,
    /// 0 = unknown, 1 = guaranteed all-ASCII, 2 = contains non-ASCII.
    ascii_state: u8 = 0,

    pub fn slice(self: *const SimpleStr) []const u8 {
        return self.ptr[0..self.len];
    }

    pub fn isAsciiFast(self: *const SimpleStr) bool {
        if (self.ascii_state == 1) return true;
        if (self.ascii_state == 2) return false;
        return isAllAscii(self.slice());
    }

    pub fn utf16LenFast(self: *const SimpleStr) usize {
        if (self.utf16_len >= 0) return @intCast(self.utf16_len);
        if (self.ascii_state == 1) return @intCast(self.len);
        return utf16CodeUnitLen(self.slice());
    }
};

/// Unboxed contiguous 64-bit element array (`i64` or `f64` bit patterns) for Tier-A AOT code.
/// Fixed ABI layout allows inline bounds-checked loads/stores and NEON/SSE2 SIMD loops:
/// `data` at +0, `len` at +8, `cap` at +16.
pub const PackedArray = extern struct {
    data: ?[*]u64,
    len: u64,
    cap: u64,
    info: arrays.Info = .{},
};

/// Compact closure pair (`fn_ptr` at +0, `env` at +8) for direct `blr`/`call` indirect invocation.
pub const SimpleClosure = extern struct {
    fn_ptr: *const anyopaque,
    env: ?*const anyopaque,
};

/// Fast bump-pointer nursery slab for zero-ceremony AOT object/string/array allocation.
const Slab = struct {
    next: ?*Slab = null,
    buf: []align(8) u8,
};

const BumpNursery = struct {
    cur: ?[*]align(8) u8 = null,
    end: usize = 0,
    slabs: ?*Slab = null,
    next_slab_cap: usize = 256 * 1024,
    /// Nursery-owned `PackedArray`s whose C-heap `data` buffers must be freed on `reset()`.
    packed_arrays: std.ArrayListUnmanaged(*PackedArray) = .empty,
    /// Nursery-owned `SimpleMap`s whose C-heap `buckets`/`entries` must be freed on `reset()`.
    simple_maps: std.ArrayListUnmanaged(*SimpleMap) = .empty,

    fn contains(self: *const BumpNursery, addr: usize) bool {
        var cur = self.slabs;
        while (cur) |s| : (cur = s.next) {
            const start = @intFromPtr(s.buf.ptr);
            if (addr >= start and addr < start + s.buf.len) return true;
        }
        return false;
    }

    fn allocUninit(self: *BumpNursery, bytes: usize) ?[*]align(8) u8 {
        const base_sz = @max(bytes, 8);
        if (base_sz > std.math.maxInt(usize) - 8) return null;
        const aligned = std.mem.alignForward(usize, base_sz, 8);
        if (self.cur) |p| {
            const addr = @intFromPtr(p);
            const next_addr = std.math.add(usize, addr, aligned) catch return null;
            if (next_addr <= self.end) {
                self.cur = @ptrFromInt(next_addr);
                return p;
            }
        }
        const doubled = std.math.mul(usize, aligned, 2) catch aligned;
        if (doubled > std.math.maxInt(usize) - 4096) return null;
        const slab_cap = std.mem.alignForward(usize, @max(doubled, self.next_slab_cap), 4096);
        if (self.next_slab_cap < 4 * 1024 * 1024) self.next_slab_cap *= 2;
        const raw = std.heap.c_allocator.alignedAlloc(u8, .@"8", slab_cap) catch return null;
        const node = std.heap.c_allocator.create(Slab) catch {
            std.heap.c_allocator.free(raw);
            return null;
        };
        node.* = .{ .next = self.slabs, .buf = raw };
        self.slabs = node;
        self.cur = @ptrFromInt(@intFromPtr(raw.ptr) + aligned);
        self.end = @intFromPtr(raw.ptr) + raw.len;
        return raw.ptr;
    }

    fn alloc(self: *BumpNursery, bytes: usize) ?[*]align(8) u8 {
        const base_sz = @max(bytes, 8);
        if (base_sz > std.math.maxInt(usize) - 8) return null;
        const aligned = std.mem.alignForward(usize, base_sz, 8);
        const p = self.allocUninit(aligned) orelse return null;
        @memset(p[0..aligned], 0);
        return p;
    }

    fn allocatedBytes(self: *const BumpNursery) usize {
        var total: usize = 0;
        var cur = self.slabs;
        while (cur) |s| : (cur = s.next) {
            total += s.buf.len;
        }
        return total;
    }

    /// Reclaim all allocated nursery slabs and tracked C-heap backing buffers back to the C allocator.
    fn reset(self: *BumpNursery) void {
        for (self.packed_arrays.items) |arr| {
            if (arr.data) |d| {
                std.c.free(@ptrCast(d));
                arr.data = null;
            }
        }
        self.packed_arrays.deinit(std.heap.c_allocator);
        self.packed_arrays = .empty;

        for (self.simple_maps.items) |m| {
            if (m.buckets) |b| {
                std.c.free(@ptrCast(b));
                m.buckets = null;
            }
            if (m.entries) |e| {
                std.c.free(@ptrCast(e));
                m.entries = null;
            }
        }
        self.simple_maps.deinit(std.heap.c_allocator);
        self.simple_maps = .empty;

        var cur = self.slabs;
        while (cur) |s| {
            const next = s.next;
            std.heap.c_allocator.free(s.buf);
            std.heap.c_allocator.destroy(s);
            cur = next;
        }
        self.slabs = null;
        self.cur = null;
        self.end = 0;
    }
};

var g_nursery: BumpNursery = .{};

pub export fn __home_rt_nursery_reset() callconv(.c) void {
    g_nursery.reset();
}

pub export fn __home_rt_nursery_bytes() callconv(.c) u64 {
    return @intCast(g_nursery.allocatedBytes());
}
threadlocal var g_simple_exc_active: bool = false;
threadlocal var g_simple_exc_bits: u64 = Value.undefinedVal().bits();

noinline fn formatF64Into(buf: []u8, v: f64, newline: bool) ?[]const u8 {
    return cs.formatJsF64Into(buf, v, newline);
}

noinline fn parseF64Shared(s: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, s) catch null;
}

noinline fn formatI64Into(buf: *[32]u8, n: i64, newline: bool) []const u8 {
    var pos: usize = buf.len;
    if (newline) {
        pos -= 1;
        buf[pos] = '\n';
    }
    var mag: u64 = if (n < 0) @bitCast(-%n) else @intCast(n);
    while (true) {
        pos -= 1;
        buf[pos] = @intCast('0' + (mag % 10));
        mag /= 10;
        if (mag == 0) break;
    }
    if (n < 0) {
        pos -= 1;
        buf[pos] = '-';
    }
    return buf[pos..];
}

/// Direct runtime-free stdout print helpers for unboxed AOT-compiled `console.log`.
pub export fn __home_rt_console_log_i64(n: i64) callconv(.c) void {
    var buf: [32]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "{d}\n", .{n}) catch return;
    writeAllFd(1, txt);
}

pub export fn __home_rt_console_log_f64(v: f64) callconv(.c) void {
    var buf: [64]u8 = undefined;
    const txt = formatF64Into(&buf, v, true) orelse return;
    writeAllFd(1, txt);
}

pub export fn __home_rt_console_write_i64(n: i64) callconv(.c) void {
    var buf: [32]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return;
    writeAllFd(1, txt);
}

pub export fn __home_rt_console_write_f64(v: f64) callconv(.c) void {
    var buf: [64]u8 = undefined;
    const txt = formatF64Into(&buf, v, false) orelse return;
    writeAllFd(1, txt);
}

pub export fn __home_rt_console_write_str(s: ?*const SimpleStr) callconv(.c) void {
    const str = s orelse {
        writeAllFd(1, "undefined");
        return;
    };
    const bytes = str.slice();
    if (bytes.len > 0) writeAllFd(1, bytes);
}

pub export fn __home_rt_console_write_val(val_bits: u64) callconv(.c) void {
    const v = boxedValue(val_bits);
    if (v.isNumber()) {
        __home_rt_console_write_f64(v.asNumber());
        return;
    }
    switch (v.tag() orelse .undefined) {
        .undefined => {
            writeAllFd(1, "undefined");
            return;
        },
        .null => {
            writeAllFd(1, "null");
            return;
        },
        .boolean => {
            writeAllFd(1, if (v.asBool()) "true" else "false");
            return;
        },
        .closure => {
            writeAllFd(1, "[Function]");
            return;
        },
        .string => {
            const s = v.strSlice();
            if (s.len > 0) writeAllFd(1, s);
            return;
        },
        .object, .array => {},
    }
    const allocator = std.heap.c_allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    arrays.inspectValue(allocator, &out, v) catch return;
    writeAllFd(1, out.items);
}

/// What `console.log` prints for a value.
pub export fn __home_rt_inspect(val_bits: u64) callconv(.c) ?*const SimpleStr {
    const v = boxedValue(val_bits);
    const allocator = std.heap.c_allocator;
    if (v.isNumber() or v.tag() == .string) return __home_rt_nanbox_to_str(v.bits());
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    arrays.inspectValue(allocator, &out, v) catch return null;
    return strCopyNursery(out.items);
}

pub export fn __home_rt_console_write_space() callconv(.c) void {
    writeAllFd(1, " ");
}

pub export fn __home_rt_console_write_nl() callconv(.c) void {
    writeAllFd(1, "\n");
}

pub export fn __home_rt_console_log_str(s: ?*const SimpleStr) callconv(.c) void {
    const str = s orelse {
        writeAllFd(1, "undefined\n");
        return;
    };
    const bytes = str.slice();
    // Single-syscall stack buffer fast path for strings <= 4095 bytes (zero malloc!).
    if (bytes.len < 4096) {
        var stack_buf: [4096]u8 = undefined;
        @memcpy(stack_buf[0..bytes.len], bytes);
        stack_buf[bytes.len] = '\n';
        writeAllFd(1, stack_buf[0 .. bytes.len + 1]);
        return;
    }
    writeAllFd(1, bytes);
    writeAllFd(1, "\n");
}

/// Print an array like Node.js. `elem_kind` is an `ElementKind`.
pub export fn __home_rt_console_print_packed_arr(arr_opt: ?*const PackedArray, elem_kind: i64, with_nl: i64) callconv(.c) void {
    const allocator = std.heap.c_allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    if (arr_opt) |arr| {
        arrays.inspect(allocator, &out, arr, .fromCode(elem_kind)) catch return;
    } else out.appendSlice(allocator, "undefined") catch return;
    if (with_nl != 0) out.append(allocator, '\n') catch return;
    writeAllFd(1, out.items);
}

pub export fn __home_rt_console_log_val(val_bits: u64) callconv(.c) void {
    const v = boxedValue(val_bits);
    if (v.isNumber()) {
        __home_rt_console_log_f64(v.asNumber());
        return;
    }
    switch (v.tag() orelse .undefined) {
        .undefined => {
            const s = "undefined\n";
            writeAllFd(1, s);
            return;
        },
        .null => {
            const s = "null\n";
            writeAllFd(1, s);
            return;
        },
        .boolean => {
            const s = if (v.asBool()) "true\n" else "false\n";
            writeAllFd(1, s);
            return;
        },
        .closure => {
            const s = "[Function]\n";
            writeAllFd(1, s);
            return;
        },
        .string => {
            const s = v.strSlice();
            const ss = SimpleStr{ .ptr = s.ptr, .len = s.len };
            __home_rt_console_log_str(&ss);
            return;
        },
        .object, .array => {},
    }
    const allocator = std.heap.c_allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    arrays.inspectValue(allocator, &out, v) catch return;
    out.append(allocator, '\n') catch return;
    writeAllFd(1, out.items);
}

/// Fast bump-nursery zero-initialized AotObject allocator for closed-world fixed-offset classes.
pub export fn __home_rt_obj_alloc_simple(slot_count: u32) callconv(.c) ?*anyopaque {
    const slots = @max(@as(usize, slot_count), 1);
    const total = cs.AotObjectHeader.SLOTS_OFFSET + slots * @sizeOf(u64);
    const ptr = g_nursery.alloc(total) orelse return null;
    return @ptrCast(ptr);
}

/// Allocate an AOT object storing `shape_id` in the upper 32 bits of `GcHeader.word`
/// so polymorphic method dispatch and runtime `instanceof` work in O(1) without extra memory!
pub export fn __home_rt_obj_alloc_shaped(slot_count: u32, shape_id: u32) callconv(.c) ?*anyopaque {
    const slots = @max(@as(usize, slot_count), 1);
    const total = cs.AotObjectHeader.SLOTS_OFFSET + slots * @sizeOf(u64);
    const ptr = g_nursery.alloc(total) orelse return null;
    const hdr: *cs.AotObjectHeader = @ptrCast(@alignCast(ptr));
    hdr.gc = nb.GcHeader.init(.aot_object, @intCast(total), false);
    hdr.gc.word |= (@as(u64, shape_id) << 32);
    return @ptrCast(ptr);
}

/// Read the runtime `shape_id` tag stored in an AOT object's `GcHeader`.
pub export fn __home_rt_obj_get_shape_id(obj: ?*const anyopaque) callconv(.c) i64 {
    const p = obj orelse return 0;
    const hdr: *const cs.AotObjectHeader = @ptrCast(@alignCast(p));
    return @intCast(hdr.gc.word >> 32);
}

/// Zero-copy string wrapper pointing into `.rodata` or bump-allocated byte slice.
/// Precomputes ASCII/UTF-16 metadata once so `str_len` and `charCodeAt` are O(1).
pub export fn __home_rt_str_from_lit(ptr: [*]const u8, len: u64) callconv(.c) ?*SimpleStr {
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr)) orelse return null;
    const s: *SimpleStr = @ptrCast(mem);
    const bytes = ptr[0..len];
    if (isAllAscii(bytes)) {
        s.* = .{ .ptr = ptr, .len = len, .utf16_len = @intCast(len), .ascii_state = 1 };
    } else {
        s.* = .{ .ptr = ptr, .len = len, .utf16_len = @intCast(utf16CodeUnitLen(bytes)), .ascii_state = 2 };
    }
    return s;
}

/// Vectorized 8-byte SWAR ASCII check: returns `true` iff every byte is `< 0x80`.
/// Enables O(1)-per-word fast path for UTF-16 string length, indexing, and slicing!
inline fn isAllAscii(bytes: []const u8) bool {
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const w = std.mem.readInt(u64, bytes[i..][0..8], .little);
        if ((w & 0x8080_8080_8080_8080) != 0) return false;
    }
    while (i < bytes.len) : (i += 1) {
        if ((bytes[i] & 0x80) != 0) return false;
    }
    return true;
}

/// Count UTF-16 code units in a UTF-8 byte slice (ASCII fast path -> `bytes.len`).
pub fn utf16CodeUnitLen(bytes: []const u8) usize {
    if (isAllAscii(bytes)) return bytes.len;
    var units: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            units += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len) {
            units += 1;
            i += 1;
            continue;
        }
        units += if (seq_len == 4) 2 else 1;
        i += seq_len;
    }
    return units;
}

/// Map a UTF-16 code-unit index to its byte offset inside UTF-8 `bytes`.
fn utf16IndexToByteOffset(bytes: []const u8, target_u16: usize) usize {
    if (isAllAscii(bytes)) return @min(target_u16, bytes.len);
    var u16_pos: usize = 0;
    var i: usize = 0;
    while (i < bytes.len and u16_pos < target_u16) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            u16_pos += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len) {
            u16_pos += 1;
            i += 1;
            continue;
        }
        u16_pos += if (seq_len == 4) 2 else 1;
        i += seq_len;
    }
    return i;
}

/// Convert a UTF-8 byte offset to its UTF-16 code-unit index.
fn byteOffsetToUtf16Index(bytes: []const u8, byte_off: usize) usize {
    return utf16CodeUnitLen(bytes[0..@min(byte_off, bytes.len)]);
}

pub export fn __home_rt_str_len(s: ?*const SimpleStr) callconv(.c) i64 {
    const str = s orelse return 0;
    return @intCast(str.utf16LenFast());
}

/// Fast content equality for AOT `SimpleStr` values (pointer eq -> len eq -> memcmp).
pub export fn __home_rt_str_eq(a: ?*const SimpleStr, b: ?*const SimpleStr) callconv(.c) i64 {
    if (a == b) return 1;
    const sa = (a orelse return 0).slice();
    const sb = (b orelse return 0).slice();
    return if (std.mem.eql(u8, sa, sb)) 1 else 0;
}

/// Decode the next UTF-16 code unit from a UTF-8 byte slice (supporting astral surrogate pairs).
const Utf16Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,
    pending_low: u16 = 0,

    fn next(self: *Utf16Cursor) ?u16 {
        if (self.pending_low != 0) {
            const lo = self.pending_low;
            self.pending_low = 0;
            return lo;
        }
        if (self.pos >= self.bytes.len) return null;
        const b = self.bytes[self.pos];
        if (b < 0x80) {
            self.pos += 1;
            return b;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            self.pos += 1;
            return b;
        };
        if (self.pos + seq_len > self.bytes.len) {
            self.pos += 1;
            return b;
        }
        const cp = std.unicode.utf8Decode(self.bytes[self.pos .. self.pos + seq_len]) catch {
            self.pos += 1;
            return b;
        };
        self.pos += seq_len;
        if (cp <= 0xFFFF) return @intCast(cp);
        const adj = cp - 0x10000;
        self.pending_low = @intCast(0xDC00 + (adj & 0x3FF));
        return @intCast(0xD800 + (adj >> 10));
    }
};

/// Lexicographical UTF-16 code-unit comparison matching ECMA-262 relational string operators (`<`, `<=`, `>`, `>=`).
pub export fn __home_rt_str_cmp(a: ?*const SimpleStr, b: ?*const SimpleStr) callconv(.c) i64 {
    if (a == b) return 0;
    const sa = if (a) |p| p.slice() else "";
    const sb = if (b) |p| p.slice() else "";
    if (isAllAscii(sa) and isAllAscii(sb)) {
        return switch (std.mem.order(u8, sa, sb)) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
    }
    var ca = Utf16Cursor{ .bytes = sa };
    var cb = Utf16Cursor{ .bytes = sb };
    while (true) {
        const ua = ca.next();
        const ub = cb.next();
        if (ua == null and ub == null) return 0;
        if (ua == null) return -1;
        if (ub == null) return 1;
        if (ua.? != ub.?) return if (ua.? < ub.?) -1 else 1;
    }
}

pub export fn __home_rt_str_char_code_at(s: ?*const SimpleStr, idx: i64) callconv(.c) i64 {
    const str = s orelse return -1;
    if (idx < 0) return -1;
    const bytes = str.slice();
    const target: usize = @intCast(idx);
    if (str.isAsciiFast()) {
        if (target >= bytes.len) return -1;
        return bytes[target];
    }
    var u16_pos: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            if (u16_pos == target) return bytes[i];
            u16_pos += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len) {
            if (u16_pos == target) return bytes[i];
            u16_pos += 1;
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(bytes[i .. i + seq_len]) catch bytes[i];
        if (cp <= 0xFFFF) {
            if (u16_pos == target) return @intCast(cp);
            u16_pos += 1;
        } else {
            const adj = cp - 0x10000;
            if (u16_pos == target) return @intCast(0xD800 + (adj >> 10));
            if (u16_pos + 1 == target) return @intCast(0xDC00 + (adj & 0x3FF));
            u16_pos += 2;
        }
        i += seq_len;
    }
    return -1;
}

pub export fn __home_rt_str_index_of(hay_opt: ?*const SimpleStr, needle_opt: ?*const SimpleStr) callconv(.c) i64 {
    const hay = (hay_opt orelse return -1).slice();
    const needle = (needle_opt orelse return -1).slice();
    if (std.mem.indexOf(u8, hay, needle)) |pos| {
        return @intCast(byteOffsetToUtf16Index(hay, pos));
    }
    return -1;
}

pub export fn __home_rt_str_slice(s_opt: ?*const SimpleStr, start_raw: i64, end_raw: i64) callconv(.c) ?*SimpleStr {
    const s_ptr = s_opt orelse return __home_rt_str_from_lit("", 0);
    const src = s_ptr.slice();
    const is_ascii = s_ptr.isAsciiFast();
    const len_u16: i64 = @intCast(s_ptr.utf16LenFast());
    const s_clamped: usize = @intCast(std.math.clamp(if (start_raw < 0) len_u16 + start_raw else start_raw, 0, len_u16));
    const e_clamped: usize = @intCast(std.math.clamp(if (end_raw < 0) len_u16 + end_raw else end_raw, 0, len_u16));
    if (e_clamped <= s_clamped) return __home_rt_str_from_lit("", 0);
    const b_start = if (is_ascii) s_clamped else utf16IndexToByteOffset(src, s_clamped);
    const b_end = if (is_ascii) e_clamped else utf16IndexToByteOffset(src, e_clamped);
    if (b_end <= b_start) return __home_rt_str_from_lit("", 0);
    // Zero-copy slice into the immutable backing bytes!
    return __home_rt_str_from_lit(src.ptr + b_start, b_end - b_start);
}

pub export fn __home_rt_str_substring(s_opt: ?*const SimpleStr, start_raw: i64, end_raw: i64) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    const len_u16: i64 = @intCast(utf16CodeUnitLen(src));
    var a: usize = @intCast(std.math.clamp(start_raw, 0, len_u16));
    var b: usize = @intCast(std.math.clamp(end_raw, 0, len_u16));
    if (a > b) std.mem.swap(usize, &a, &b);
    if (b <= a) return __home_rt_str_from_lit("", 0);
    const b_start = utf16IndexToByteOffset(src, a);
    const b_end = utf16IndexToByteOffset(src, b);
    if (b_end <= b_start) return __home_rt_str_from_lit("", 0);
    return __home_rt_str_from_lit(src.ptr + b_start, b_end - b_start);
}

pub export fn __home_rt_str_ends_with(s_opt: ?*const SimpleStr, suf_opt: ?*const SimpleStr) callconv(.c) i64 {
    const src = (s_opt orelse return 0).slice();
    const suf = (suf_opt orelse return 0).slice();
    return if (std.mem.endsWith(u8, src, suf)) 1 else 0;
}

pub export fn __home_rt_str_trim(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    const trimmed = std.mem.trim(u8, src, " \t\n\r\x0B\x0C");
    return __home_rt_str_from_lit(trimmed.ptr, trimmed.len);
}

pub export fn __home_rt_str_trim_start(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    const trimmed = std.mem.trimStart(u8, src, " \t\n\r\x0B\x0C");
    return __home_rt_str_from_lit(trimmed.ptr, trimmed.len);
}

pub export fn __home_rt_str_trim_end(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    const trimmed = std.mem.trimEnd(u8, src, " \t\n\r\x0B\x0C");
    return __home_rt_str_from_lit(trimmed.ptr, trimmed.len);
}

pub export fn __home_rt_str_last_index_of(hay_opt: ?*const SimpleStr, needle_opt: ?*const SimpleStr) callconv(.c) i64 {
    const hay = (hay_opt orelse return -1).slice();
    const needle = (needle_opt orelse return -1).slice();
    if (std.mem.lastIndexOf(u8, hay, needle)) |pos| {
        return @intCast(byteOffsetToUtf16Index(hay, pos));
    }
    return -1;
}

pub export fn __home_rt_str_replace(
    s_opt: ?*const SimpleStr,
    from_opt: ?*const SimpleStr,
    to_opt: ?*const SimpleStr,
    replace_all: i64,
) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    const from = (from_opt orelse return @constCast(s_opt.?)).slice();
    const to = (to_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    if (from.len == 0) {
        if (replace_all == 0) {
            return __home_rt_str_concat_simple(to_opt, s_opt);
        }
        // ECMA-262 String.prototype.replaceAll("", to): insert `to` before each code unit and at end.
        var total_bytes: usize = to.len;
        var scan_i: usize = 0;
        while (scan_i < src.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(src[scan_i]) catch 1;
            const step = if (scan_i + seq_len <= src.len) seq_len else 1;
            total_bytes = std.math.add(usize, total_bytes, step) catch return null;
            total_bytes = std.math.add(usize, total_bytes, to.len) catch return null;
            scan_i += step;
        }
        const alloc_sz = std.math.add(usize, @sizeOf(SimpleStr), total_bytes) catch return null;
        const mem = g_nursery.allocUninit(alloc_sz) orelse return null;
        const out: *SimpleStr = @ptrCast(mem);
        const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
        var dst_off: usize = 0;
        @memcpy(dst[dst_off .. dst_off + to.len], to);
        dst_off += to.len;
        scan_i = 0;
        while (scan_i < src.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(src[scan_i]) catch 1;
            const step = if (scan_i + seq_len <= src.len) seq_len else 1;
            @memcpy(dst[dst_off .. dst_off + step], src[scan_i .. scan_i + step]);
            dst_off += step;
            @memcpy(dst[dst_off .. dst_off + to.len], to);
            dst_off += to.len;
            scan_i += step;
        }
        out.* = .{ .ptr = dst, .len = dst_off };
        return out;
    }
    if (replace_all == 0) {
        const pos = std.mem.indexOf(u8, src, from) orelse return @constCast(s_opt.?);
        const total = std.math.add(usize, src.len - from.len, to.len) catch return null;
        const alloc_sz = std.math.add(usize, @sizeOf(SimpleStr), total) catch return null;
        const mem = g_nursery.allocUninit(alloc_sz) orelse return null;
        const out: *SimpleStr = @ptrCast(mem);
        const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
        @memcpy(dst[0..pos], src[0..pos]);
        @memcpy(dst[pos .. pos + to.len], to);
        @memcpy(dst[pos + to.len .. total], src[pos + from.len ..]);
        out.* = .{ .ptr = dst, .len = total };
        return out;
    }
    var count: usize = 0;
    var scan: usize = 0;
    while (std.mem.indexOfPos(u8, src, scan, from)) |pos| {
        count += 1;
        scan = pos + from.len;
    }
    if (count == 0) return @constCast(s_opt.?);
    const removed_bytes = std.math.mul(usize, count, from.len) catch return null;
    const added_bytes = std.math.mul(usize, count, to.len) catch return null;
    const total = std.math.add(usize, src.len - removed_bytes, added_bytes) catch return null;
    const alloc_sz = std.math.add(usize, @sizeOf(SimpleStr), total) catch return null;
    const mem = g_nursery.allocUninit(alloc_sz) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    var src_off: usize = 0;
    var dst_off: usize = 0;
    while (std.mem.indexOfPos(u8, src, src_off, from)) |pos| {
        const chunk = pos - src_off;
        @memcpy(dst[dst_off .. dst_off + chunk], src[src_off..pos]);
        dst_off += chunk;
        @memcpy(dst[dst_off .. dst_off + to.len], to);
        dst_off += to.len;
        src_off = pos + from.len;
    }
    const tail = src.len - src_off;
    @memcpy(dst[dst_off .. dst_off + tail], src[src_off..]);
    out.* = .{ .ptr = dst, .len = total };
    return out;
}

pub export fn __home_rt_str_split(s_opt: ?*const SimpleStr, sep_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const src = (s_opt orelse return __home_rt_packed_arr_new(8)).slice();
    const sep = if (sep_opt) |sp| sp.slice() else "";
    const out = __home_rt_packed_arr_new(8) orelse return null;
    if (sep.len == 0) {
        var i: usize = 0;
        while (i < src.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(src[i]) catch 1;
            const step = if (i + seq_len <= src.len) seq_len else 1;
            const ch = __home_rt_str_from_lit(src.ptr + i, step) orelse break;
            _ = __home_rt_packed_arr_push(out, @intFromPtr(ch));
            i += step;
        }
        return out;
    }
    var off: usize = 0;
    while (std.mem.indexOfPos(u8, src, off, sep)) |pos| {
        const piece = __home_rt_str_from_lit(src.ptr + off, pos - off) orelse break;
        _ = __home_rt_packed_arr_push(out, @intFromPtr(piece));
        off = pos + sep.len;
    }
    const tail = __home_rt_str_from_lit(src.ptr + off, src.len - off) orelse return out;
    _ = __home_rt_packed_arr_push(out, @intFromPtr(tail));
    return out;
}

pub export fn __home_rt_str_pad(
    s_opt: ?*const SimpleStr,
    target_len_raw: i64,
    pad_opt: ?*const SimpleStr,
    is_start: i64,
) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    if (target_len_raw <= 0) return @constCast(s_opt.?);
    const target_u16: usize = @intCast(target_len_raw);
    const src_u16 = utf16CodeUnitLen(src);
    if (target_u16 <= src_u16) return @constCast(s_opt.?);
    const pad = if (pad_opt) |p| p.slice() else " ";
    const pad_u16 = utf16CodeUnitLen(pad);
    if (pad_u16 == 0) return @constCast(s_opt.?);
    const need_u16 = target_u16 - src_u16;
    const full_reps = need_u16 / pad_u16;
    const rem_u16 = need_u16 % pad_u16;
    const rem_bytes = utf16IndexToByteOffset(pad, rem_u16);
    const full_bytes = std.math.mul(usize, full_reps, pad.len) catch return null;
    const pad_total_bytes = std.math.add(usize, full_bytes, rem_bytes) catch return null;
    const total_bytes = std.math.add(usize, src.len, pad_total_bytes) catch return null;
    const alloc_sz = std.math.add(usize, @sizeOf(SimpleStr), total_bytes) catch return null;
    const mem = g_nursery.allocUninit(alloc_sz) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    if (is_start != 0) {
        var off: usize = 0;
        for (0..full_reps) |_| {
            @memcpy(dst[off .. off + pad.len], pad);
            off += pad.len;
        }
        if (rem_bytes > 0) {
            @memcpy(dst[off .. off + rem_bytes], pad[0..rem_bytes]);
            off += rem_bytes;
        }
        @memcpy(dst[off .. off + src.len], src);
    } else {
        @memcpy(dst[0..src.len], src);
        var off: usize = src.len;
        for (0..full_reps) |_| {
            @memcpy(dst[off .. off + pad.len], pad);
            off += pad.len;
        }
        if (rem_bytes > 0) {
            @memcpy(dst[off .. off + rem_bytes], pad[0..rem_bytes]);
        }
    }
    out.* = .{ .ptr = dst, .len = total_bytes };
    return out;
}

pub export fn __home_rt_str_to_upper(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    if (src.len == 0) return __home_rt_str_from_lit("", 0);
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + src.len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    for (src, 0..) |c, i| dst[i] = std.ascii.toUpper(c);
    out.* = .{ .ptr = dst, .len = src.len };
    return out;
}

pub export fn __home_rt_str_to_lower(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    if (src.len == 0) return __home_rt_str_from_lit("", 0);
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + src.len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    for (src, 0..) |c, i| dst[i] = std.ascii.toLower(c);
    out.* = .{ .ptr = dst, .len = src.len };
    return out;
}

pub export fn __home_rt_str_repeat(s_opt: ?*const SimpleStr, count_raw: i64) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    if (count_raw <= 0 or src.len == 0) return __home_rt_str_from_lit("", 0);
    if (count_raw == 1 and s_opt != null) return @constCast(s_opt.?);
    const count: usize = @intCast(count_raw);
    const total = std.math.mul(usize, src.len, count) catch return null;
    if (total > 64 * 1024 * 1024) return null;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + total) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    // Exponential doubling copy: O(log count) memcpy calls instead of O(count)!
    @memcpy(dst[0..src.len], src);
    var filled: usize = src.len;
    while (filled < total) {
        const chunk = @min(filled, total - filled);
        @memcpy(dst[filled .. filled + chunk], dst[0..chunk]);
        filled += chunk;
    }
    out.* = .{ .ptr = dst, .len = total };
    return out;
}

/// Single-allocation fused SimpleStr concatenation (header + bytes in one bump alloc, zero redundant memset!).
pub export fn __home_rt_str_concat_simple(a: ?*const SimpleStr, b: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const sa = if (a) |p| p.slice() else "undefined";
    const sb = if (b) |p| p.slice() else "undefined";
    if (sa.len == 0 and b != null) return @constCast(b.?);
    if (sb.len == 0 and a != null) return @constCast(a.?);
    const total_len = sa.len + sb.len;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + total_len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    @memcpy(dst[0..sa.len], sa);
    @memcpy(dst[sa.len .. sa.len + sb.len], sb);
    out.* = .{ .ptr = dst, .len = total_len };
    return out;
}

pub export fn __home_rt_i64_to_str(n: i64) callconv(.c) ?*SimpleStr {
    var buf: [32]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return null;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + txt.len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    @memcpy(dst[0..txt.len], txt);
    out.* = .{ .ptr = dst, .len = txt.len };
    return out;
}

pub export fn __home_rt_f64_to_str(v: f64) callconv(.c) ?*SimpleStr {
    var buf: [64]u8 = undefined;
    const txt = formatF64Into(&buf, v, false) orelse return null;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + txt.len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    @memcpy(dst[0..txt.len], txt);
    out.* = .{ .ptr = dst, .len = txt.len };
    return out;
}

const BOOL_STR_TRUE = SimpleStr{ .ptr = "true", .len = 4 };
const BOOL_STR_FALSE = SimpleStr{ .ptr = "false", .len = 5 };

pub export fn __home_rt_bool_to_str(b: i64) callconv(.c) ?*const SimpleStr {
    return if (b != 0) &BOOL_STR_TRUE else &BOOL_STR_FALSE;
}

pub export fn __home_rt_str_to_f64(s_opt: ?*const SimpleStr) callconv(.c) f64 {
    const raw = (s_opt orelse return 0.0).slice();
    const s = std.mem.trim(u8, raw, " \t\n\r\x0B\x0C");
    if (s.len == 0) return 0.0;
    if (std.mem.eql(u8, s, "Infinity") or std.mem.eql(u8, s, "+Infinity")) return std.math.inf(f64);
    if (std.mem.eql(u8, s, "-Infinity")) return -std.math.inf(f64);
    if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        const iv = std.fmt.parseInt(u64, s[2..], 16) catch return std.math.nan(f64);
        return @floatFromInt(iv);
    }
    return parseF64Shared(s) orelse std.math.nan(f64);
}

fn digitVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'z') return c - 'a' + 10;
    if (c >= 'A' and c <= 'Z') return c - 'A' + 10;
    return null;
}

/// ECMAScript `parseInt(str, radix)` (radix 0 auto-detects `0x` hex vs base 10).
pub export fn __home_rt_parse_int(s_opt: ?*const SimpleStr, radix_raw: i64) callconv(.c) f64 {
    const raw = (s_opt orelse return std.math.nan(f64)).slice();
    var s = std.mem.trimStart(u8, raw, " \t\n\r\x0B\x0C");
    if (s.len == 0) return std.math.nan(f64);
    var neg = false;
    if (s[0] == '-') {
        neg = true;
        s = s[1..];
    } else if (s[0] == '+') {
        s = s[1..];
    }
    var radix: u8 = 10;
    var strip_prefix = true;
    if (radix_raw != 0) {
        if (radix_raw < 2 or radix_raw > 36) return std.math.nan(f64);
        radix = @intCast(radix_raw);
        strip_prefix = (radix == 16);
    }
    if (strip_prefix and s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        radix = 16;
        s = s[2..];
    }
    var acc: f64 = 0.0;
    var digits: usize = 0;
    for (s) |c| {
        const d = digitVal(c) orelse break;
        if (d >= radix) break;
        acc = acc * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(d));
        digits += 1;
    }
    if (digits == 0) return std.math.nan(f64);
    if (acc == 0.0) return 0.0; // ECMA-262: parseInt("-0") === +0
    return if (neg) -acc else acc;
}

/// ECMAScript `parseFloat(str)`: parses longest valid floating-point prefix.
pub export fn __home_rt_parse_float(s_opt: ?*const SimpleStr) callconv(.c) f64 {
    const raw = (s_opt orelse return std.math.nan(f64)).slice();
    const s = std.mem.trimStart(u8, raw, " \t\n\r\x0B\x0C");
    if (s.len == 0) return std.math.nan(f64);
    if (std.mem.startsWith(u8, s, "Infinity") or std.mem.startsWith(u8, s, "+Infinity")) return std.math.inf(f64);
    if (std.mem.startsWith(u8, s, "-Infinity")) return -std.math.inf(f64);
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    var saw_digit = false;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) saw_digit = true;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) saw_digit = true;
    }
    if (!saw_digit) return std.math.nan(f64);
    var end = i;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        var exp_digits = false;
        while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) exp_digits = true;
        if (exp_digits) end = j;
    }
    return parseF64Shared(s[0..end]) orelse std.math.nan(f64);
}

const TYPEOF_NUMBER = SimpleStr{ .ptr = "number", .len = 6 };
const TYPEOF_BOOLEAN = SimpleStr{ .ptr = "boolean", .len = 7 };
const TYPEOF_STRING = SimpleStr{ .ptr = "string", .len = 6 };
const TYPEOF_OBJECT = SimpleStr{ .ptr = "object", .len = 6 };
const TYPEOF_FUNCTION = SimpleStr{ .ptr = "function", .len = 8 };
const TYPEOF_UNDEFINED = SimpleStr{ .ptr = "undefined", .len = 9 };

/// Zero-allocation static `typeof` string lookup by compile-time/runtime kind code.
pub export fn __home_rt_typeof_simple(kind: u64) callconv(.c) *const SimpleStr {
    return switch (kind) {
        1 => &TYPEOF_NUMBER,
        2 => &TYPEOF_BOOLEAN,
        3 => &TYPEOF_STRING,
        4 => &TYPEOF_OBJECT,
        5 => &TYPEOF_FUNCTION,
        else => &TYPEOF_UNDEFINED,
    };
}

/// Exact ECMA-262 runtime `typeof` on a NaN-boxed value.
pub export fn __home_rt_typeof_nanbox(val_bits: u64) callconv(.c) *const SimpleStr {
    const v = Value.fromBits(val_bits);
    if (v.isNumber()) return &TYPEOF_NUMBER;
    return switch (v.tag() orelse .undefined) {
        .undefined => &TYPEOF_UNDEFINED,
        .null, .object, .array => &TYPEOF_OBJECT,
        .boolean => &TYPEOF_BOOLEAN,
        .string => &TYPEOF_STRING,
        .closure => &TYPEOF_FUNCTION,
    };
}

/// Exact ECMA-262 runtime `ToBoolean` on a NaN-boxed value (returns 0 or 1).
pub export fn __home_rt_truthy_nanbox(val_bits: u64) callconv(.c) i64 {
    return __home_rt_unbox_bool(val_bits);
}

/// Whether both are strings, which then may be compiled strings.
fn areStrings(a: Value, b: Value) bool {
    return a.tag() == .string and b.tag() == .string;
}

/// Exact ECMA-262 strict equality `===` on two NaN-boxed values (returns 0 or 1).
pub export fn __home_rt_strict_eq_nanbox(a_bits: u64, b_bits: u64) callconv(.c) i64 {
    const a = Value.fromBits(a_bits);
    const b = Value.fromBits(b_bits);
    if (areStrings(a, b)) return __home_rt_str_eq(compiledStr(a), compiledStr(b));
    return @intFromBool(Value.strictEquals(a, b));
}

/// Exact ECMA-262 runtime `ToString` on a NaN-boxed value.
pub export fn __home_rt_nanbox_to_str(val_bits: u64) callconv(.c) ?*const SimpleStr {
    const v = boxedValue(val_bits);
    if (v.isNumber()) return __home_rt_f64_to_str(v.asNumber());
    return switch (v.tag() orelse .undefined) {
        .boolean => __home_rt_bool_to_str(if (v.asBool()) 1 else 0),
        .undefined => __home_rt_str_from_lit("undefined", 9),
        .null => __home_rt_str_from_lit("null", 4),
        .string => compiledStr(v),
        .closure => __home_rt_str_from_lit("[Function]", 10),
        .array => __home_rt_packed_arr_join(v.asPtr(PackedArray), null, v.asPtr(PackedArray).info.elements().code()),
        .object => __home_rt_str_from_lit("[object Object]", 15),
    };
}

/// `+` on two boxed values.
pub export fn __home_rt_add_nanbox(a_bits: u64, b_bits: u64) callconv(.c) u64 {
    const a = boxedValue(a_bits);
    const b = boxedValue(b_bits);
    const is_text = struct {
        fn call(v: Value) bool {
            const t = v.tag() orelse return false;
            return !v.isNumber() and (t == .string or t == .object or t == .array or t == .closure);
        }
    }.call;
    if (!is_text(a) and !is_text(b)) {
        return Value.fromNumber(__home_rt_unbox_f64(a.bits()) + __home_rt_unbox_f64(b.bits())).bits();
    }
    const text = __home_rt_str_concat_simple(__home_rt_nanbox_to_str(a.bits()), __home_rt_nanbox_to_str(b.bits())) orelse
        return Value.undefinedVal().bits();
    return Value.fromStringPtr(text).bits();
}

/// Exact ECMA-262 abstract equality `==` on two NaN-boxed values (returns 0 or 1).
pub export fn __home_rt_loose_eq_nanbox(a_bits: u64, b_bits: u64) callconv(.c) i64 {
    if (areStrings(Value.fromBits(a_bits), Value.fromBits(b_bits))) return __home_rt_strict_eq_nanbox(a_bits, b_bits);
    return if (Value.looseEquals(Value.fromBits(a_bits), Value.fromBits(b_bits))) 1 else 0;
}

/// Unboxed packed 64-bit array (`i64` / `f64`) runtime helpers.
pub export fn __home_rt_packed_arr_new(initial_cap: u64) callconv(.c) ?*PackedArray {
    const cap = @max(initial_cap, 8);
    const cap_u = std.math.cast(usize, cap) orelse return null;
    _ = std.math.mul(usize, cap_u, @sizeOf(u64)) catch return null;
    const hdr_mem = g_nursery.allocUninit(@sizeOf(PackedArray)) orelse return null;
    const arr: *PackedArray = @ptrCast(hdr_mem);
    // Use calloc so large allocations receive OS demand-paged zero pages without eager memset faults.
    const raw = std.c.calloc(cap_u, @sizeOf(u64)) orelse return null;
    arr.* = .{ .data = @ptrCast(@alignCast(raw)), .len = 0, .cap = cap };
    g_nursery.packed_arrays.append(std.heap.c_allocator, arr) catch {
        std.c.free(raw);
        arr.data = null;
        return null;
    };
    return arr;
}

/// Allocate a zero-initialized packed array with explicit initial `len` (for `new Array(n)`).
pub export fn __home_rt_packed_arr_new_sized(initial_len: i64) callconv(.c) ?*PackedArray {
    const len_u: u64 = if (initial_len > 0) @intCast(initial_len) else 0;
    const arr = __home_rt_packed_arr_new(@max(len_u, 8)) orelse return null;
    arr.len = len_u;
    return arr;
}

pub export fn __home_rt_packed_arr_pop(arr_opt: ?*PackedArray) callconv(.c) u64 {
    const arr = arr_opt orelse return 0;
    if (arr.len == 0) return 0;
    arr.len -= 1;
    return arr.data.?[@intCast(arr.len)];
}

pub export fn __home_rt_packed_arr_push(arr_opt: ?*PackedArray, bits: u64) callconv(.c) u64 {
    const arr = arr_opt orelse return 0;
    if (arr.len >= arr.cap) {
        // 2x growth for small arrays, 1.5x growth above 64K elements; checked arithmetic prevents wraparound!
        const new_cap = if (arr.cap >= 65536)
            (std.math.add(u64, arr.cap, arr.cap >> 1) catch return arr.len)
        else
            @max(std.math.mul(u64, arr.cap, 2) catch return arr.len, 16);
        const cap_u = std.math.cast(usize, new_cap) orelse return arr.len;
        const new_bytes = std.math.mul(usize, cap_u, @sizeOf(u64)) catch return arr.len;
        const raw = std.c.realloc(if (arr.data) |p| @ptrCast(p) else null, new_bytes) orelse return arr.len;
        arr.data = @ptrCast(@alignCast(raw));
        arr.cap = new_cap;
    }
    arr.data.?[@intCast(arr.len)] = bits;
    arr.len += 1;
    return arr.len;
}

pub export fn __home_rt_packed_arr_get(arr_opt: ?*const PackedArray, idx: i64) callconv(.c) u64 {
    const arr = arr_opt orelse return 0;
    if (idx < 0 or @as(u64, @intCast(idx)) >= arr.len) return 0;
    return arr.data.?[@intCast(idx)];
}

pub export fn __home_rt_packed_arr_set(arr_opt: ?*PackedArray, idx: i64, bits: u64) callconv(.c) u64 {
    const arr = arr_opt orelse return bits;
    if (idx < 0) return bits;
    const uidx: u64 = @intCast(idx);
    if (arr.info.fixed and uidx >= arr.len) return bits;
    const needed = std.math.add(u64, uidx, 1) catch return bits;
    if (uidx >= arr.cap) {
        const old_cap = arr.cap;
        const grown = if (old_cap >= 65536)
            (std.math.add(u64, old_cap, old_cap >> 1) catch needed)
        else
            @max(std.math.mul(u64, old_cap, 2) catch needed, 16);
        const new_cap = @max(needed, grown);
        const cap_u = std.math.cast(usize, new_cap) orelse return bits;
        const new_bytes = std.math.mul(usize, cap_u, @sizeOf(u64)) catch return bits;
        const raw = std.c.realloc(if (arr.data) |p| @ptrCast(p) else null, new_bytes) orelse return bits;
        const new_ptr: [*]u64 = @ptrCast(@alignCast(raw));
        if (new_cap > old_cap) {
            @memset(new_ptr[@intCast(old_cap)..@intCast(new_cap)], 0);
        }
        arr.data = new_ptr;
        arr.cap = new_cap;
    }
    // Zero any uninitialized gap between old `arr.len` and `uidx` (e.g. after realloc growth or pop).
    if (uidx > arr.len) {
        @memset(arr.data.?[@intCast(arr.len)..@intCast(uidx)], 0);
    }
    arr.data.?[@intCast(uidx)] = bits;
    if (uidx + 1 > arr.len) arr.len = uidx + 1;
    return bits;
}

pub export fn __home_rt_packed_arr_len(arr_opt: ?*const PackedArray) callconv(.c) i64 {
    const arr = arr_opt orelse return 0;
    return @intCast(arr.len);
}

pub export fn __home_rt_packed_arr_fill(arr_opt: ?*PackedArray, bits: u64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    if (arr.data) |d| {
        const len: usize = @intCast(arr.len);
        @memset(d[0..len], bits);
    }
    return arr;
}

pub export fn __home_rt_packed_arr_index_of(arr_opt: ?*const PackedArray, target_bits: u64, elem_kind: i64) callconv(.c) i64 {
    const arr = arr_opt orelse return -1;
    const ptr = arr.data orelse return -1;
    const n: usize = @intCast(arr.len);
    if (elem_kind == 1) {
        const needle: f64 = @bitCast(target_bits);
        if (std.math.isNan(needle)) return -1;
        for (0..n) |i| {
            const elem: f64 = @bitCast(ptr[i]);
            if (elem == needle) return @intCast(i);
        }
        return -1;
    }
    if (elem_kind == comptime (arrays.ElementKind{ .leaf = .boxed }).code()) {
        for (ptr[0..n], 0..) |elem, i| {
            if (__home_rt_strict_eq_nanbox(elem, target_bits) != 0) return @intCast(i);
        }
        return -1;
    }
    if (elem_kind == 2) {
        if (target_bits == 0) return -1;
        const needle: *const SimpleStr = @ptrFromInt(@as(usize, @intCast(target_bits)));
        const ns = needle.slice();
        for (0..n) |i| {
            if (ptr[i] == 0) continue;
            const elem: *const SimpleStr = @ptrFromInt(@as(usize, @intCast(ptr[i])));
            if (std.mem.eql(u8, elem.slice(), ns)) return @intCast(i);
        }
        return -1;
    }
    for (0..n) |i| {
        if (ptr[i] == target_bits) return @intCast(i);
    }
    return -1;
}

pub export fn __home_rt_packed_arr_reverse(arr_opt: ?*PackedArray) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const ptr = arr.data orelse return arr;
    const n: usize = @intCast(arr.len);
    var lo: usize = 0;
    var hi: usize = n;
    while (lo + 1 < hi) {
        hi -= 1;
        std.mem.swap(u64, &ptr[lo], &ptr[hi]);
        lo += 1;
    }
    return arr;
}

pub export fn __home_rt_packed_arr_slice(arr_opt: ?*const PackedArray, start_raw: i64, end_raw: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return __home_rt_packed_arr_new(8);
    const len_i: i64 = @intCast(arr.len);
    const s_clamped: usize = @intCast(std.math.clamp(if (start_raw < 0) len_i + start_raw else start_raw, 0, len_i));
    const e_clamped: usize = @intCast(std.math.clamp(if (end_raw < 0) len_i + end_raw else end_raw, 0, len_i));
    if (e_clamped <= s_clamped) return __home_rt_packed_arr_new(8);
    const out_len = e_clamped - s_clamped;
    const out = __home_rt_packed_arr_new(@max(out_len, 8)) orelse return null;
    if (arr.data) |src| {
        @memcpy(out.data.?[0..out_len], src[s_clamped..e_clamped]);
        out.len = out_len;
    }
    return out;
}

pub export fn __home_rt_packed_arr_join(arr_opt: ?*const PackedArray, sep_opt: ?*const SimpleStr, elem_kind: i64) callconv(.c) ?*SimpleStr {
    const arr = arr_opt orelse return __home_rt_str_from_lit("", 0);
    const n: usize = @intCast(arr.len);
    if (n == 0) return __home_rt_str_from_lit("", 0);
    const ptr = arr.data orelse return __home_rt_str_from_lit("", 0);
    const sep = if (sep_opt) |s| s.slice() else ",";
    const elements: arrays.ElementKind = .fromCode(elem_kind);
    if (!elements.isFlat()) {
        var text: std.ArrayListUnmanaged(u8) = .empty;
        defer text.deinit(std.heap.c_allocator);
        arrays.join(std.heap.c_allocator, &text, arr, elements, sep) catch return null;
        return strCopyNursery(text.items);
    }

    var total: usize = std.math.mul(usize, sep.len, n - 1) catch return null;
    var tmp: [64]u8 = undefined;
    for (0..n) |i| {
        const piece: []const u8 = if (elem_kind == 2)
            (if (arrays.pointer(SimpleStr, ptr[i])) |s| s.slice() else "")
        else if (elem_kind == 1)
            (formatF64Into(&tmp, @as(f64, @bitCast(ptr[i])), false) orelse "")
        else
            (std.fmt.bufPrint(&tmp, "{d}", .{@as(i64, @bitCast(ptr[i]))}) catch "");
        total = std.math.add(usize, total, piece.len) catch return null;
    }
    const alloc_sz = std.math.add(usize, @sizeOf(SimpleStr), total) catch return null;
    const mem = g_nursery.allocUninit(alloc_sz) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    var off: usize = 0;
    for (0..n) |i| {
        if (i > 0 and sep.len > 0) {
            @memcpy(dst[off .. off + sep.len], sep);
            off += sep.len;
        }
        const piece: []const u8 = if (elem_kind == 2)
            (if (arrays.pointer(SimpleStr, ptr[i])) |s| s.slice() else "")
        else if (elem_kind == 1)
            (formatF64Into(&tmp, @as(f64, @bitCast(ptr[i])), false) orelse "")
        else
            (std.fmt.bufPrint(&tmp, "{d}", .{@as(i64, @bitCast(ptr[i]))}) catch "");
        @memcpy(dst[off .. off + piece.len], piece);
        off += piece.len;
    }
    out.* = .{ .ptr = dst, .len = total };
    return out;
}

pub export fn __home_rt_packed_arr_last_index_of_str(arr_opt: ?*const PackedArray, needle_opt: ?*const SimpleStr) callconv(.c) i64 {
    const arr = arr_opt orelse return -1;
    const ptr = arr.data orelse return -1;
    const needle = (needle_opt orelse return -1).slice();
    var i: usize = @intCast(arr.len);
    while (i > 0) {
        i -= 1;
        if (ptr[i] == 0) continue;
        const elem: *const SimpleStr = @ptrFromInt(@as(usize, @intCast(ptr[i])));
        if (std.mem.eql(u8, elem.slice(), needle)) return @intCast(i);
    }
    return -1;
}

/// Single shared ES2019-compliant STABLE O(N log N) bottom-up merge + insertion sort
/// (eliminates 4x duplicate `std.sort.block` monomorphizations, saving ~25 KB in `libhome-aot-rt.a`!).
noinline fn sortU64Stable(slice: []u64, ctx: usize, lessThan: *const fn (usize, u64, u64) bool) void {
    const n = slice.len;
    if (n < 2) return;

    // 1. Sort 16-element runs in-place with stable insertion sort.
    const RUN: usize = 16;
    var start: usize = 0;
    while (start < n) : (start += RUN) {
        const end = @min(start + RUN, n);
        var i: usize = start + 1;
        while (i < end) : (i += 1) {
            const key = slice[i];
            var j: usize = i;
            while (j > start and lessThan(ctx, key, slice[j - 1])) : (j -= 1) {
                slice[j] = slice[j - 1];
            }
            slice[j] = key;
        }
    }
    if (n <= RUN) return;

    // 2. Bottom-up stable merge passes using stack buffer for <= 128 elems, malloc for larger arrays.
    var stack_tmp: [128]u64 = undefined;
    var heap_tmp: ?[]u64 = null;
    defer if (heap_tmp) |h| std.heap.c_allocator.free(h);
    const tmp: []u64 = if (n <= stack_tmp.len)
        stack_tmp[0..n]
    else blk: {
        const buf = std.heap.c_allocator.alloc(u64, n) catch {
            // OOM fallback: stable in-place insertion sort.
            for (1..n) |i| {
                const key = slice[i];
                var j = i;
                while (j > 0 and lessThan(ctx, key, slice[j - 1])) : (j -= 1) slice[j] = slice[j - 1];
                slice[j] = key;
            }
            return;
        };
        heap_tmp = buf;
        break :blk buf;
    };

    var width: usize = RUN;
    var src = slice;
    var dst = tmp;
    while (width < n) : (width *= 2) {
        var left: usize = 0;
        while (left < n) : (left += 2 * width) {
            const mid = @min(left + width, n);
            const right = @min(left + 2 * width, n);
            var a = left;
            var b = mid;
            var out = left;
            while (a < mid and b < right) : (out += 1) {
                // Stable: only take from right when right < left!
                if (lessThan(ctx, src[b], src[a])) {
                    dst[out] = src[b];
                    b += 1;
                } else {
                    dst[out] = src[a];
                    a += 1;
                }
            }
            while (a < mid) : ({
                a += 1;
                out += 1;
            }) dst[out] = src[a];
            while (b < right) : ({
                b += 1;
                out += 1;
            }) dst[out] = src[b];
        }
        const swap = src;
        src = dst;
        dst = swap;
    }
    if (src.ptr != slice.ptr) @memcpy(slice, src);
}

fn ltI64(desc: usize, a_bits: u64, b_bits: u64) bool {
    const a: i64 = @bitCast(a_bits);
    const b: i64 = @bitCast(b_bits);
    return if (desc != 0) a > b else a < b;
}

fn ltF64(desc: usize, a_bits: u64, b_bits: u64) bool {
    const a: f64 = @bitCast(a_bits);
    const b: f64 = @bitCast(b_bits);
    if (std.math.isNan(a)) return false;
    if (std.math.isNan(b)) return true;
    return if (desc != 0) a > b else a < b;
}

fn ltStr(desc: usize, a_bits: u64, b_bits: u64) bool {
    const sa = if (a_bits != 0) @as(*const SimpleStr, @ptrFromInt(@as(usize, @intCast(a_bits)))).slice() else "";
    const sb = if (b_bits != 0) @as(*const SimpleStr, @ptrFromInt(@as(usize, @intCast(b_bits)))).slice() else "";
    const ord = std.mem.order(u8, sa, sb);
    return if (desc != 0) ord == .gt else ord == .lt;
}

pub export fn __home_rt_packed_arr_sort_i64(arr_opt: ?*PackedArray, desc: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const ptr = arr.data orelse return arr;
    sortU64Stable(ptr[0..@intCast(arr.len)], if (desc != 0) 1 else 0, &ltI64);
    return arr;
}

pub export fn __home_rt_packed_arr_sort_f64(arr_opt: ?*PackedArray, desc: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const ptr = arr.data orelse return arr;
    sortU64Stable(ptr[0..@intCast(arr.len)], if (desc != 0) 1 else 0, &ltF64);
    return arr;
}

pub export fn __home_rt_packed_arr_sort_str(arr_opt: ?*PackedArray, desc: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const ptr = arr.data orelse return arr;
    sortU64Stable(ptr[0..@intCast(arr.len)], if (desc != 0) 1 else 0, &ltStr);
    return arr;
}

fn callClosure2I64Naked() callconv(.naked) void {
    const builtin = @import("builtin");
    if (builtin.cpu.arch == .aarch64) {
        asm volatile (
            \\mov x15, x2
            \\br x3
        );
    } else if (builtin.cpu.arch == .x86_64) {
        if (builtin.os.tag == .windows) {
            asm volatile (
                \\mov %%r8, %%r11
                \\jmp *%%r9
            );
        } else {
            asm volatile (
                \\mov %%rdx, %%r11
                \\jmp *%%rcx
            );
        }
    } else {
        @compileError("unsupported arch for closure trampoline");
    }
}

fn callClosure2F64Naked() callconv(.naked) void {
    const builtin = @import("builtin");
    if (builtin.cpu.arch == .aarch64) {
        // d0, d1 already hold (a, b); x0 = env, x1 = fn_addr!
        asm volatile (
            \\mov x15, x0
            \\br x1
        );
    } else if (builtin.cpu.arch == .x86_64) {
        if (builtin.os.tag == .windows) {
            asm volatile (
                \\mov %%r8, %%r11
                \\jmp *%%r9
            );
        } else {
            asm volatile (
                \\mov %%rdi, %%r11
                \\jmp *%%rsi
            );
        }
    } else {
        @compileError("unsupported arch for closure trampoline");
    }
}

fn callClosure2I64(a: i64, b: i64, env: usize, fn_addr: usize) i64 {
    const TrampFn = *const fn (i64, i64, usize, usize) callconv(.c) i64;
    const tramp: TrampFn = @ptrCast(&callClosure2I64Naked);
    return tramp(a, b, env, fn_addr);
}

fn callClosure2F64(a: f64, b: f64, env: usize, fn_addr: usize) f64 {
    const TrampFn = *const fn (f64, f64, usize, usize) callconv(.c) f64;
    const tramp: TrampFn = @ptrCast(&callClosure2F64Naked);
    return tramp(a, b, env, fn_addr);
}

const SortCmpCtx = struct { fn_addr: usize, env_addr: usize };

fn ltCmpI64(ctx_ptr: usize, a_bits: u64, b_bits: u64) bool {
    const c: *const SortCmpCtx = @ptrFromInt(ctx_ptr);
    return callClosure2I64(@bitCast(a_bits), @bitCast(b_bits), c.env_addr, c.fn_addr) < 0;
}

fn ltCmpF64(ctx_ptr: usize, a_bits: u64, b_bits: u64) bool {
    const c: *const SortCmpCtx = @ptrFromInt(ctx_ptr);
    return callClosure2F64(@bitCast(a_bits), @bitCast(b_bits), c.env_addr, c.fn_addr) < 0.0;
}

pub export fn __home_rt_packed_arr_sort_cmp_i64(arr_opt: ?*PackedArray, clo_opt: ?*const SimpleClosure) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const clo = clo_opt orelse return __home_rt_packed_arr_sort_i64(arr, 0);
    const ptr = arr.data orelse return arr;
    const ctx = SortCmpCtx{
        .fn_addr = @intFromPtr(clo.fn_ptr),
        .env_addr = if (clo.env) |e| @intFromPtr(e) else 0,
    };
    sortU64Stable(ptr[0..@intCast(arr.len)], @intFromPtr(&ctx), &ltCmpI64);
    return arr;
}

pub export fn __home_rt_packed_arr_sort_cmp_f64(arr_opt: ?*PackedArray, clo_opt: ?*const SimpleClosure) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const clo = clo_opt orelse return __home_rt_packed_arr_sort_f64(arr, 0);
    const ptr = arr.data orelse return arr;
    const ctx = SortCmpCtx{
        .fn_addr = @intFromPtr(clo.fn_ptr),
        .env_addr = if (clo.env) |e| @intFromPtr(e) else 0,
    };
    sortU64Stable(ptr[0..@intCast(arr.len)], @intFromPtr(&ctx), &ltCmpF64);
    return arr;
}

const BoxedSortCtx = struct { fn_addr: usize, env_addr: usize, ints: bool };

fn ltCmpBoxed(ctx_ptr: usize, a_bits: u64, b_bits: u64) bool {
    const c: *const BoxedSortCtx = @ptrFromInt(ctx_ptr);
    const a: u64 = if (c.ints) @bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(a_bits))))) else a_bits;
    const b: u64 = if (c.ints) @bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(b_bits))))) else b_bits;
    const order: f64 = @bitCast(callClosure2I64(@bitCast(a), @bitCast(b), c.env_addr, c.fn_addr));
    return order < 0;
}

/// Sort with a comparator that takes and returns numbers as boxed doubles. `ints` says that the
/// elements are integers; other elements are passed as they are.
pub export fn __home_rt_packed_arr_sort_cmp_boxed(arr_opt: ?*PackedArray, clo_opt: ?*const SimpleClosure, ints: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const clo = clo_opt orelse return __home_rt_packed_arr_sort_i64(arr, 0);
    const ptr = arr.data orelse return arr;
    const ctx = BoxedSortCtx{
        .fn_addr = @intFromPtr(clo.fn_ptr),
        .env_addr = if (clo.env) |e| @intFromPtr(e) else 0,
        .ints = ints != 0,
    };
    sortU64Stable(ptr[0..@intCast(arr.len)], @intFromPtr(&ctx), &ltCmpBoxed);
    return arr;
}

/// Turn the integer elements of an array into doubles, in place.
pub export fn __home_rt_packed_arr_ints_to_f64(arr_opt: ?*PackedArray) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const data = arr.data orelse return arr;
    for (data[0..@intCast(arr.len)]) |*slot| slot.* = @bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(slot.*)))));
    return arr;
}

/// How to turn the elements of an array into those of a typed array.
pub const TypedConversion = packed struct(u8) {
    to: arrays.TypedKind,
    from: arrays.ElementKind.Leaf,

    fn fromCode(code: i64) TypedConversion {
        return @bitCast(@as(u8, @intCast(code)));
    }

    fn convert(self: TypedConversion, raw: u64) u64 {
        return self.to.slot(switch (self.from) {
            .int, .boolean => @floatFromInt(@as(i64, @bitCast(raw))),
            .float => @bitCast(raw),
            .string => __home_rt_str_to_f64(@ptrFromInt(@as(usize, @intCast(raw)))),
            .boxed => __home_rt_unbox_f64(raw),
            .object => std.math.nan(f64),
        });
    }
};

/// What the number `v` becomes in a typed array of integers.
pub export fn __home_rt_typed_slot(kind: i64, v: f64) callconv(.c) i64 {
    return @bitCast(@as(arrays.TypedKind, @fromBackingInt(@intCast(@as(u4, @intCast(kind))))).slot(v));
}

/// A new typed array with the elements of `src`.
pub export fn __home_rt_typed_arr_from(src_opt: ?*const PackedArray, conversion: i64) callconv(.c) ?*PackedArray {
    const arr = __home_rt_packed_arr_clone(src_opt) orelse return null;
    const data = arr.data orelse return arr;
    const how: TypedConversion = .fromCode(conversion);
    for (data[0..@intCast(arr.len)]) |*slot| slot.* = how.convert(slot.*);
    return arr;
}

/// `TypedArray.prototype.set` with an array. Elements that do not fit are left out.
pub export fn __home_rt_typed_arr_set(dst_opt: ?*PackedArray, src_opt: ?*const PackedArray, offset: i64, conversion: i64) callconv(.c) void {
    const dst = dst_opt orelse return;
    const src = src_opt orelse return;
    if (offset < 0 or offset >= dst.len) return;
    const to = (dst.data orelse return)[@intCast(offset)..@intCast(dst.len)];
    const from = (src.data orelse return)[0..@min(@as(usize, @intCast(src.len)), to.len)];
    const how: TypedConversion = .fromCode(conversion);
    // Backwards, because an array may be copied to a later place in itself.
    var i = from.len;
    while (i > 0) {
        i -= 1;
        to[i] = how.convert(from[i]);
    }
}

/// A copy of an array of doubles with its elements as integers.
pub export fn __home_rt_packed_arr_f64_to_ints(arr_opt: ?*const PackedArray) callconv(.c) ?*PackedArray {
    const arr = __home_rt_packed_arr_clone(arr_opt) orelse return null;
    const data = arr.data orelse return arr;
    for (data[0..@intCast(arr.len)]) |*slot| {
        const v: f64 = @bitCast(slot.*);
        slot.* = @bitCast(if (std.math.isNan(v)) @as(i64, 0) else std.math.lossyCast(i64, v));
    }
    return arr;
}

pub export fn __home_rt_packed_arr_splice(arr_opt: ?*PackedArray, start_raw: i64, delete_raw: i64) callconv(.c) ?*PackedArray {
    return __home_rt_packed_arr_splice_insert(arr_opt, start_raw, delete_raw, null);
}

pub export fn __home_rt_packed_arr_splice_insert(
    arr_opt: ?*PackedArray,
    start_raw: i64,
    delete_raw: i64,
    ins_opt: ?*const PackedArray,
) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return __home_rt_packed_arr_new(8);
    const old_len: usize = @intCast(arr.len);
    const len_i: i64 = @intCast(old_len);
    const s: usize = @intCast(std.math.clamp(if (start_raw < 0) len_i + start_raw else start_raw, 0, len_i));
    const del: usize = if (delete_raw <= 0) 0 else @min(@as(usize, @intCast(delete_raw)), old_len - s);
    const ins_len: usize = if (ins_opt) |ia| @intCast(ia.len) else 0;
    const removed = __home_rt_packed_arr_new(@max(del, 8)) orelse return null;
    if (del > 0 and arr.data != null) {
        @memcpy(removed.data.?[0..del], arr.data.?[s .. s + del]);
        removed.len = del;
    }
    const new_len = std.math.add(usize, old_len - del, ins_len) catch return removed;
    // Snapshot inserted elements if splicing an array into itself so `@memcpy` never aliases shifted data.
    var self_copy: ?[]u64 = null;
    defer if (self_copy) |sc| std.heap.c_allocator.free(sc);
    if (ins_len > 0 and ins_opt != null and @intFromPtr(ins_opt.?) == @intFromPtr(arr)) {
        if (arr.data) |src| {
            const copy = std.heap.c_allocator.alloc(u64, ins_len) catch return removed;
            @memcpy(copy, src[0..ins_len]);
            self_copy = copy;
        }
    }
    if (new_len > arr.cap) {
        const old_cap: usize = @intCast(arr.cap);
        var new_cap = @max(old_cap, 8);
        while (new_cap < new_len) {
            new_cap = std.math.mul(usize, new_cap, 2) catch return removed;
        }
        const new_bytes = std.math.mul(usize, new_cap, @sizeOf(u64)) catch return removed;
        const raw = std.c.realloc(if (arr.data) |p| @ptrCast(p) else null, new_bytes) orelse return removed;
        const new_ptr: [*]u64 = @ptrCast(@alignCast(raw));
        if (new_cap > old_cap) {
            @memset(new_ptr[old_cap..new_cap], 0);
        }
        arr.data = new_ptr;
        arr.cap = new_cap;
    }
    if (arr.data) |ptr| {
        const tail_start = s + del;
        const tail_len = old_len - tail_start;
        const new_tail = s + ins_len;
        if (tail_len > 0 and new_tail != tail_start) {
            if (new_tail < tail_start) {
                for (0..tail_len) |i| ptr[new_tail + i] = ptr[tail_start + i];
            } else {
                var i = tail_len;
                while (i > 0) {
                    i -= 1;
                    ptr[new_tail + i] = ptr[tail_start + i];
                }
            }
        }
        if (ins_len > 0) {
            if (self_copy) |sc| {
                @memcpy(ptr[s .. s + ins_len], sc);
            } else if (ins_opt.?.data) |ins_data| {
                @memcpy(ptr[s .. s + ins_len], ins_data[0..ins_len]);
            }
        }
        arr.len = new_len;
    }
    return removed;
}

fn isUriUnescaped(c: u8, is_component: bool) bool {
    if ((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9')) return true;
    return switch (c) {
        '-', '_', '.', '!', '~', '*', '\'', '(', ')' => true,
        ';', '/', '?', ':', '@', '&', '=', '+', '$', ',', '#' => !is_component,
        else => false,
    };
}

pub export fn __home_rt_uri_encode(s_opt: ?*const SimpleStr, is_comp_i: i64) callconv(.c) ?*SimpleStr {
    const s = if (s_opt) |p| p.slice() else return __home_rt_str_from_lit("", 0);
    const is_comp = (is_comp_i != 0);
    var out_len: usize = 0;
    for (s) |c| out_len += if (isUriUnescaped(c, is_comp)) @as(usize, 1) else 3;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + out_len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    const hex = "0123456789ABCDEF";
    var off: usize = 0;
    for (s) |c| {
        if (isUriUnescaped(c, is_comp)) {
            dst[off] = c;
            off += 1;
        } else {
            dst[off] = '%';
            dst[off + 1] = hex[c >> 4];
            dst[off + 2] = hex[c & 0xF];
            off += 3;
        }
    }
    out.* = .{ .ptr = dst, .len = out_len };
    return out;
}

fn hexNib(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    return null;
}

pub export fn __home_rt_uri_decode(s_opt: ?*const SimpleStr, is_comp_i: i64) callconv(.c) ?*SimpleStr {
    const s = if (s_opt) |p| p.slice() else return __home_rt_str_from_lit("", 0);
    const is_comp = (is_comp_i != 0);
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + s.len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    var i: usize = 0;
    var off: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (hexNib(s[i + 1])) |hi| {
                if (hexNib(s[i + 2])) |lo| {
                    const byte: u8 = (hi << 4) | lo;
                    // `decodeURI` preserves percent-encoded reserved URI characters.
                    const keep_escaped = !is_comp and switch (byte) {
                        ';', '/', '?', ':', '@', '&', '=', '+', '$', ',', '#' => true,
                        else => false,
                    };
                    if (!keep_escaped) {
                        dst[off] = byte;
                        off += 1;
                        i += 3;
                        continue;
                    }
                }
            }
        }
        dst[off] = s[i];
        off += 1;
        i += 1;
    }
    out.* = .{ .ptr = dst, .len = off };
    return out;
}

pub export fn __home_rt_b64_encode(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const s = if (s_opt) |p| p.slice() else return __home_rt_str_from_lit("", 0);
    // WHATWG btoa(): input must be a Latin-1 byte string (every code point <= U+00FF).
    var latin1 = std.ArrayList(u8).empty;
    defer latin1.deinit(std.heap.c_allocator);
    if (isAllAscii(s)) {
        latin1.appendSlice(std.heap.c_allocator, s) catch return null;
    } else {
        var idx: usize = 0;
        while (idx < s.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(s[idx]) catch {
                __home_rt_throw_simple(Value.fromI64(1).bits());
                return null;
            };
            if (idx + seq_len > s.len) {
                __home_rt_throw_simple(Value.fromI64(1).bits());
                return null;
            }
            const cp = std.unicode.utf8Decode(s[idx .. idx + seq_len]) catch {
                __home_rt_throw_simple(Value.fromI64(1).bits());
                return null;
            };
            if (cp > 0xFF) {
                __home_rt_throw_simple(Value.fromI64(1).bits());
                return null;
            }
            latin1.append(std.heap.c_allocator, @intCast(cp)) catch return null;
            idx += seq_len;
        }
    }
    const bytes = latin1.items;
    const blocks = (std.math.add(usize, bytes.len, 2) catch return null) / 3;
    const out_len = std.math.mul(usize, blocks, 4) catch return null;
    const alloc_sz = std.math.add(usize, @sizeOf(SimpleStr), out_len) catch return null;
    const mem = g_nursery.allocUninit(alloc_sz) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    const tbl = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var i: usize = 0;
    var o: usize = 0;
    while (i < bytes.len) : (i += 3) {
        const b0: u32 = bytes[i];
        const b1: u32 = if (i + 1 < bytes.len) bytes[i + 1] else 0;
        const b2: u32 = if (i + 2 < bytes.len) bytes[i + 2] else 0;
        const triple = (b0 << 16) | (b1 << 8) | b2;
        dst[o] = tbl[(triple >> 18) & 0x3F];
        dst[o + 1] = tbl[(triple >> 12) & 0x3F];
        dst[o + 2] = if (i + 1 < bytes.len) tbl[(triple >> 6) & 0x3F] else '=';
        dst[o + 3] = if (i + 2 < bytes.len) tbl[triple & 0x3F] else '=';
        o += 4;
    }
    out.* = .{ .ptr = dst, .len = out_len };
    return out;
}

fn b64Val(c: u8) ?u8 {
    if (c >= 'A' and c <= 'Z') return c - 'A';
    if (c >= 'a' and c <= 'z') return c - 'a' + 26;
    if (c >= '0' and c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return null;
}

pub export fn __home_rt_b64_decode(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const s = if (s_opt) |p| p.slice() else return __home_rt_str_from_lit("", 0);
    // WHATWG forgiving-base64: strip ASCII whitespace, validate length % 4 != 1 and trailing `=` only.
    var clean = std.ArrayList(u8).empty;
    defer clean.deinit(std.heap.c_allocator);
    for (s) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0C') continue;
        clean.append(std.heap.c_allocator, c) catch return null;
    }
    var trimmed = clean.items;
    if (trimmed.len % 4 == 0) {
        if (trimmed.len >= 2 and trimmed[trimmed.len - 1] == '=' and trimmed[trimmed.len - 2] == '=') {
            trimmed = trimmed[0 .. trimmed.len - 2];
        } else if (trimmed.len >= 1 and trimmed[trimmed.len - 1] == '=') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
    }
    if (trimmed.len % 4 == 1) {
        __home_rt_throw_simple(Value.fromI64(1).bits());
        return null;
    }
    var decoded_bytes = std.ArrayList(u8).empty;
    defer decoded_bytes.deinit(std.heap.c_allocator);
    var acc: u32 = 0;
    var bits: u5 = 0;
    for (trimmed) |c| {
        const v = b64Val(c) orelse {
            __home_rt_throw_simple(Value.fromI64(1).bits());
            return null;
        };
        acc = (acc << 6) | v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            decoded_bytes.append(std.heap.c_allocator, @intCast((acc >> bits) & 0xFF)) catch return null;
        }
    }
    // Re-encode decoded Latin-1 bytes as UTF-8 so `SimpleStr` preserves code points 0x00..0xFF.
    var utf8_out = std.ArrayList(u8).empty;
    defer utf8_out.deinit(std.heap.c_allocator);
    for (decoded_bytes.items) |b| {
        if (b < 0x80) {
            utf8_out.append(std.heap.c_allocator, b) catch return null;
        } else {
            utf8_out.append(std.heap.c_allocator, @intCast(0xC0 | (b >> 6))) catch return null;
            utf8_out.append(std.heap.c_allocator, @intCast(0x80 | (b & 0x3F))) catch return null;
        }
    }
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + utf8_out.items.len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    if (utf8_out.items.len > 0) @memcpy(dst[0..utf8_out.items.len], utf8_out.items);
    out.* = .{ .ptr = dst, .len = utf8_out.items.len };
    return out;
}

pub export fn __home_rt_packed_arr_concat(a_opt: ?*const PackedArray, b_opt: ?*const PackedArray) callconv(.c) ?*PackedArray {
    const la: usize = if (a_opt) |a| @intCast(a.len) else 0;
    const lb: usize = if (b_opt) |b| @intCast(b.len) else 0;
    const total = std.math.add(usize, la, lb) catch return null;
    const out = __home_rt_packed_arr_new(@max(total, 8)) orelse return null;
    if (a_opt) |a| {
        if (la > 0) @memcpy(out.data.?[0..la], a.data.?[0..la]);
    }
    if (b_opt) |b| {
        if (lb > 0) @memcpy(out.data.?[la..total], b.data.?[0..lb]);
    }
    out.len = total;
    return out;
}

pub export fn __home_rt_packed_arr_last_index_of_i64(arr_opt: ?*const PackedArray, target: i64) callconv(.c) i64 {
    const arr = arr_opt orelse return -1;
    const ptr = arr.data orelse return -1;
    const bits: u64 = @bitCast(target);
    var i: usize = @intCast(arr.len);
    while (i > 0) {
        i -= 1;
        if (ptr[i] == bits) return @intCast(i);
    }
    return -1;
}

pub export fn __home_rt_packed_arr_last_index_of_boxed(arr_opt: ?*const PackedArray, target_bits: u64) callconv(.c) i64 {
    const arr = arr_opt orelse return -1;
    const ptr = arr.data orelse return -1;
    var i: usize = @intCast(arr.len);
    while (i > 0) {
        i -= 1;
        if (__home_rt_strict_eq_nanbox(ptr[i], target_bits) != 0) return @intCast(i);
    }
    return -1;
}

pub export fn __home_rt_packed_arr_last_index_of_f64(arr_opt: ?*const PackedArray, needle: f64) callconv(.c) i64 {
    if (std.math.isNan(needle)) return -1;
    const arr = arr_opt orelse return -1;
    const ptr = arr.data orelse return -1;
    var i: usize = @intCast(arr.len);
    while (i > 0) {
        i -= 1;
        if (@as(f64, @bitCast(ptr[i])) == needle) return @intCast(i);
    }
    return -1;
}

pub export fn __home_rt_packed_arr_shift_i64(arr_opt: ?*PackedArray) callconv(.c) i64 {
    const arr = arr_opt orelse return 0;
    if (arr.len == 0) return 0;
    const ptr = arr.data orelse return 0;
    const first = ptr[0];
    const n: usize = @intCast(arr.len);
    for (1..n) |i| ptr[i - 1] = ptr[i];
    arr.len -= 1;
    return @bitCast(first);
}

pub export fn __home_rt_packed_arr_shift_f64(arr_opt: ?*PackedArray) callconv(.c) f64 {
    return @bitCast(__home_rt_packed_arr_shift_i64(arr_opt));
}

pub export fn __home_rt_packed_arr_unshift_i64(arr_opt: ?*PackedArray, val: i64) callconv(.c) i64 {
    const arr = arr_opt orelse return 0;
    const old_len = arr.len;
    // Grow capacity via push(0) first; abort without shifting if push failed on OOM!
    if (__home_rt_packed_arr_push(arr, 0) == old_len) return @intCast(old_len);
    const ptr = arr.data orelse return @intCast(arr.len);
    var i: usize = @intCast(arr.len);
    while (i > 1) {
        i -= 1;
        ptr[i] = ptr[i - 1];
    }
    ptr[0] = @bitCast(val);
    return @intCast(arr.len);
}

pub export fn __home_rt_packed_arr_unshift_f64(arr_opt: ?*PackedArray, val: f64) callconv(.c) i64 {
    return __home_rt_packed_arr_unshift_i64(arr_opt, @bitCast(val));
}

/// Thin libm / ECMAScript math wrappers (dead-stripped by linker when unused!).
pub export fn __home_rt_math_pow(base: f64, exp: f64) callconv(.c) f64 {
    if (exp == 0.0) return 1.0;
    if (std.math.isNan(exp)) return std.math.nan(f64);
    if (@abs(base) == 1.0 and std.math.isInf(exp)) return std.math.nan(f64);
    return std.math.pow(f64, base, exp);
}

pub export fn __home_rt_math_sin(x: f64) callconv(.c) f64 {
    return @sin(x);
}

pub export fn __home_rt_math_cos(x: f64) callconv(.c) f64 {
    return @cos(x);
}

pub export fn __home_rt_math_tan(x: f64) callconv(.c) f64 {
    return @tan(x);
}

pub export fn __home_rt_math_exp(x: f64) callconv(.c) f64 {
    return @exp(x);
}

pub export fn __home_rt_math_log(x: f64) callconv(.c) f64 {
    return @log(x);
}

pub export fn __home_rt_math_log2(x: f64) callconv(.c) f64 {
    return @log2(x);
}

pub export fn __home_rt_math_log10(x: f64) callconv(.c) f64 {
    return @log10(x);
}

pub export fn __home_rt_math_cbrt(x: f64) callconv(.c) f64 {
    return std.math.cbrt(x);
}

pub export fn __home_rt_math_expm1(x: f64) callconv(.c) f64 {
    return std.math.expm1(x);
}

pub export fn __home_rt_math_log1p(x: f64) callconv(.c) f64 {
    return std.math.log1p(x);
}

pub export fn __home_rt_math_atan2(y: f64, x: f64) callconv(.c) f64 {
    return std.math.atan2(y, x);
}

pub export fn __home_rt_math_asin(x: f64) callconv(.c) f64 {
    return std.math.asin(x);
}

pub export fn __home_rt_math_acos(x: f64) callconv(.c) f64 {
    return std.math.acos(x);
}

pub export fn __home_rt_math_atan(x: f64) callconv(.c) f64 {
    return std.math.atan(x);
}

pub export fn __home_rt_math_sinh(x: f64) callconv(.c) f64 {
    return std.math.sinh(x);
}

pub export fn __home_rt_math_cosh(x: f64) callconv(.c) f64 {
    return std.math.cosh(x);
}

pub export fn __home_rt_math_tanh(x: f64) callconv(.c) f64 {
    return std.math.tanh(x);
}

pub export fn __home_rt_date_now() callconv(.c) i64 {
    if (comptime is_windows) {
        // 100 ns ticks since 1601, in two 32-bit halves.
        var time: [2]u32 = undefined;
        win32.GetSystemTimePreciseAsFileTime(&time);
        const ticks: i64 = @bitCast((@as(u64, time[1]) << 32) | time[0]);
        return @divFloor(ticks, 10_000) - 11_644_473_600_000;
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

const CivilDate = struct { y: i64, m: i64, d: i64 };

fn civilFromDays(z_in: i64) CivilDate {
    // Howard Hinnant's proleptic Gregorian algorithm (exact for all 64-bit dates).
    const z = z_in + 719468;
    const era: i64 = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe: i64 = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp: i64 = @divFloor(5 * doy + 2, 153);
    const d: i64 = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m: i64 = mp + (if (mp < 10) @as(i64, 3) else @as(i64, -9));
    if (m <= 2) y += 1;
    return .{ .y = y, .m = m - 1, .d = d }; // m is 0..11 matching JS
}

fn daysFromCivil(y_in: i64, m_0_11: i64, d: i64) i64 {
    // Normalize arbitrary month overflow/underflow per ECMAScript MakeDay.
    const y_adj = y_in + @divFloor(m_0_11, 12);
    const m_1_12 = @mod(m_0_11, 12) + 1;
    const y = if (m_1_12 <= 2) y_adj - 1 else y_adj;
    const era: i64 = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const mp: i64 = m_1_12 + (if (m_1_12 > 2) @as(i64, -3) else @as(i64, 9));
    const doy: i64 = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe: i64 = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub export fn __home_rt_date_utc(y_raw: i64, m: i64, d: i64, hr: i64, min: i64, sec: i64, ms: i64) callconv(.c) i64 {
    const y = if (y_raw >= 0 and y_raw <= 99) y_raw + 1900 else y_raw;
    const days = daysFromCivil(y, m, d);
    return days * 86_400_000 + hr * 3_600_000 + min * 60_000 + sec * 1000 + ms;
}

pub export fn __home_rt_date_part(ms: i64, field_id: i64) callconv(.c) i64 {
    const days = @divFloor(ms, 86_400_000);
    const tod = @mod(ms, 86_400_000);
    return switch (field_id) {
        0 => civilFromDays(days).y,
        1 => civilFromDays(days).m,
        2 => civilFromDays(days).d,
        3 => @mod(days + 4, 7), // 1970-01-01 was Thursday (4); 0=Sun..6=Sat
        4 => @divTrunc(tod, 3_600_000),
        5 => @mod(@divTrunc(tod, 60_000), 60),
        6 => @mod(@divTrunc(tod, 1000), 60),
        7 => @mod(tod, 1000),
        else => 0,
    };
}

fn writeDecPad(dst: [*]u8, val: u64, width: usize) void {
    var v = val;
    var i = width;
    while (i > 0) {
        i -= 1;
        dst[i] = @intCast('0' + (v % 10));
        v /= 10;
    }
}

pub export fn __home_rt_date_to_utc_string(ms: i64) callconv(.c) ?*SimpleStr {
    const days = @divFloor(ms, 86_400_000);
    const tod: u64 = @intCast(@mod(ms, 86_400_000));
    const cd = civilFromDays(days);
    const dow: usize = @intCast(@mod(days + 4, 7));
    const hr = tod / 3_600_000;
    const min = (tod / 60_000) % 60;
    const sec = (tod / 1000) % 60;
    const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const mon_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    // Format: "Mon, 01 Jun 2026 08:30:05 GMT" (29 bytes for 4-digit years)
    var tmp: [40]u8 = undefined;
    var w: usize = 0;
    @memcpy(tmp[w .. w + 3], day_names[dow]);
    w += 3;
    tmp[w] = ',';
    tmp[w + 1] = ' ';
    w += 2;
    writeDecPad(tmp[w..].ptr, @intCast(cd.d), 2);
    w += 2;
    tmp[w] = ' ';
    w += 1;
    const mi: usize = @intCast(std.math.clamp(cd.m, 0, 11));
    @memcpy(tmp[w .. w + 3], mon_names[mi]);
    w += 3;
    tmp[w] = ' ';
    w += 1;
    if (cd.y >= 0 and cd.y <= 9999) {
        writeDecPad(tmp[w..].ptr, @intCast(cd.y), 4);
        w += 4;
    } else {
        const y_s = std.fmt.bufPrint(tmp[w..], "{d}", .{cd.y}) catch "";
        w += y_s.len;
    }
    tmp[w] = ' ';
    w += 1;
    writeDecPad(tmp[w..].ptr, hr, 2);
    tmp[w + 2] = ':';
    writeDecPad(tmp[w + 3 ..].ptr, min, 2);
    tmp[w + 5] = ':';
    writeDecPad(tmp[w + 6 ..].ptr, sec, 2);
    w += 8;
    @memcpy(tmp[w .. w + 4], " GMT");
    w += 4;
    return strCopyNursery(tmp[0..w]);
}

pub export fn __home_rt_date_to_iso(ms: i64) callconv(.c) ?*SimpleStr {
    const days = @divFloor(ms, 86_400_000);
    const tod: u64 = @intCast(@mod(ms, 86_400_000));
    const cd = civilFromDays(days);
    const hr = tod / 3_600_000;
    const min = (tod / 60_000) % 60;
    const sec = (tod / 1000) % 60;
    const rem_ms = tod % 1000;
    const total_len: usize = if (cd.y >= 0 and cd.y <= 9999) 24 else 27;
    const raw = g_nursery.allocUninit(total_len) orelse return null;
    const buf: [*]u8 = @ptrCast(raw);
    var off: usize = 0;
    if (cd.y >= 0 and cd.y <= 9999) {
        writeDecPad(buf, @intCast(cd.y), 4);
        off = 4;
    } else {
        buf[0] = if (cd.y < 0) '-' else '+';
        const ay: u64 = @intCast(if (cd.y < 0) -cd.y else cd.y);
        writeDecPad(buf + 1, ay, 6);
        off = 7;
    }
    buf[off] = '-';
    writeDecPad(buf + off + 1, @intCast(cd.m + 1), 2);
    buf[off + 3] = '-';
    writeDecPad(buf + off + 4, @intCast(cd.d), 2);
    buf[off + 6] = 'T';
    writeDecPad(buf + off + 7, hr, 2);
    buf[off + 9] = ':';
    writeDecPad(buf + off + 10, min, 2);
    buf[off + 12] = ':';
    writeDecPad(buf + off + 13, sec, 2);
    buf[off + 15] = '.';
    writeDecPad(buf + off + 16, rem_ms, 3);
    buf[off + 19] = 'Z';
    return __home_rt_str_from_lit(buf, total_len);
}

fn parseDecN(s: []const u8, pos: *usize, n: usize) ?i64 {
    if (pos.* + n > s.len) return null;
    var v: i64 = 0;
    for (0..n) |i| {
        const c = s[pos.* + i];
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    pos.* += n;
    return v;
}

pub export fn __home_rt_date_parse(s_opt: ?*const SimpleStr) callconv(.c) i64 {
    const raw = if (s_opt) |p| p.slice() else return 0;
    const s = std.mem.trim(u8, raw, " \t\n\r");
    var pos: usize = 0;
    const y = parseDecN(s, &pos, 4) orelse return 0;
    var m: i64 = 1;
    var d: i64 = 1;
    var hr: i64 = 0;
    var min: i64 = 0;
    var sec: i64 = 0;
    var ms: i64 = 0;
    var tz_off_ms: i64 = 0;
    if (pos < s.len and s[pos] == '-') {
        pos += 1;
        m = parseDecN(s, &pos, 2) orelse 1;
        if (pos < s.len and s[pos] == '-') {
            pos += 1;
            d = parseDecN(s, &pos, 2) orelse 1;
        }
    }
    if (pos < s.len and (s[pos] == 'T' or s[pos] == ' ')) {
        pos += 1;
        hr = parseDecN(s, &pos, 2) orelse 0;
        if (pos < s.len and s[pos] == ':') {
            pos += 1;
            min = parseDecN(s, &pos, 2) orelse 0;
            if (pos < s.len and s[pos] == ':') {
                pos += 1;
                sec = parseDecN(s, &pos, 2) orelse 0;
                if (pos < s.len and s[pos] == '.') {
                    pos += 1;
                    var mul: i64 = 100;
                    while (pos < s.len and s[pos] >= '0' and s[pos] <= '9') : (pos += 1) {
                        if (mul > 0) {
                            ms += @as(i64, s[pos] - '0') * mul;
                            mul = @divTrunc(mul, 10);
                        }
                    }
                }
            }
        }
        if (pos < s.len and (s[pos] == '+' or s[pos] == '-')) {
            const sign: i64 = if (s[pos] == '-') -1 else 1;
            pos += 1;
            const tzh = parseDecN(s, &pos, 2) orelse 0;
            if (pos < s.len and s[pos] == ':') pos += 1;
            const tzm = parseDecN(s, &pos, 2) orelse 0;
            tz_off_ms = sign * (tzh * 3_600_000 + tzm * 60_000);
        }
    }
    return daysFromCivil(y, m - 1, d) * 86_400_000 + hr * 3_600_000 + min * 60_000 + sec * 1000 + ms - tz_off_ms;
}

/// Mutate a single UTC calendar field on an epoch-ms timestamp (returns updated epoch-ms):
/// field_id: 0=year, 1=month(0..11), 2=date(1..31), 4=hours, 5=minutes, 6=seconds, 7=milliseconds.
pub export fn __home_rt_date_set_utc_part(ms: i64, field_id: i64, val: i64) callconv(.c) i64 {
    const days = @divFloor(ms, 86_400_000);
    const tod = @mod(ms, 86_400_000);
    const cd = civilFromDays(days);
    var y = cd.y;
    var m = cd.m;
    var d = cd.d;
    var hr = @divTrunc(tod, 3_600_000);
    var min = @mod(@divTrunc(tod, 60_000), 60);
    var sec = @mod(@divTrunc(tod, 1000), 60);
    var rms = @mod(tod, 1000);
    switch (field_id) {
        0 => y = val,
        1 => m = val,
        2 => d = val,
        4 => hr = val,
        5 => min = val,
        6 => sec = val,
        7 => rms = val,
        else => return ms,
    }
    return daysFromCivil(y, m, d) * 86_400_000 + hr * 3_600_000 + min * 60_000 + sec * 1000 + rms;
}

/// Native `TextEncoder.prototype.encode(str)` -> packed byte array (`Uint8Array` view).
pub export fn __home_rt_utf8_encode(s_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const src = (s_opt orelse return __home_rt_packed_arr_new(0)).slice();
    const out = __home_rt_packed_arr_new(@max(src.len, 4)) orelse return null;
    for (src) |b| _ = __home_rt_packed_arr_push(out, b);
    return out;
}

/// Native `TextDecoder.prototype.decode(bytes)` -> UTF-8 string.
pub export fn __home_rt_utf8_decode(arr_opt: ?*const PackedArray) callconv(.c) ?*SimpleStr {
    const arr = arr_opt orelse return __home_rt_str_from_lit("", 0);
    const n: usize = @intCast(arr.len);
    if (n == 0) return __home_rt_str_from_lit("", 0);
    const data = arr.data orelse return __home_rt_str_from_lit("", 0);
    const raw = g_nursery.allocUninit(n) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    for (0..n) |i| dst[i] = @truncate(data[i]);
    return __home_rt_str_from_lit(dst, n);
}

/// ES2025 `Math.f16round(x)` — IEEE-754 binary16 round-to-nearest-even.
pub export fn __home_rt_math_f16round(x: f64) callconv(.c) f64 {
    return @as(f64, @floatCast(@as(f16, @floatCast(x))));
}

/// ES2025 `RegExp.escape(str)` — escapes RegExp syntax characters, leading ASCII alphanumerics, and ASCII punctuators.
pub export fn __home_rt_regex_escape(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    if (src.len == 0) return __home_rt_str_from_lit("", 0);
    const max_len = src.len * 4;
    const raw = g_nursery.allocUninit(max_len) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    const hex = "0123456789abcdef";
    var w: usize = 0;
    for (src, 0..) |c, i| {
        if (i == 0 and ((c >= '0' and c <= '9') or (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z'))) {
            dst[w] = '\\';
            dst[w + 1] = 'x';
            dst[w + 2] = hex[c >> 4];
            dst[w + 3] = hex[c & 0xF];
            w += 4;
            continue;
        }
        switch (c) {
            '^', '$', '\\', '.', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '/' => {
                dst[w] = '\\';
                dst[w + 1] = c;
                w += 2;
            },
            '\t' => {
                dst[w] = '\\';
                dst[w + 1] = 't';
                w += 2;
            },
            '\n' => {
                dst[w] = '\\';
                dst[w + 1] = 'n';
                w += 2;
            },
            0x0B => {
                dst[w] = '\\';
                dst[w + 1] = 'v';
                w += 2;
            },
            0x0C => {
                dst[w] = '\\';
                dst[w + 1] = 'f';
                w += 2;
            },
            '\r' => {
                dst[w] = '\\';
                dst[w + 1] = 'r';
                w += 2;
            },
            ' ', ',', '-', '=', '<', '>', '#', '&', '!', '%', ':', ';', '@', '~', '\'', '`', '"' => {
                dst[w] = '\\';
                dst[w + 1] = 'x';
                dst[w + 2] = hex[c >> 4];
                dst[w + 3] = hex[c & 0xF];
                w += 4;
            },
            else => {
                dst[w] = c;
                w += 1;
            },
        }
    }
    return __home_rt_str_from_lit(dst, w);
}

/// ES2024 `String.prototype.isWellFormed()` — validates UTF-8 codepoint structure (no lone surrogates/malformed sequences).
pub export fn __home_rt_str_is_well_formed(s_opt: ?*const SimpleStr) callconv(.c) i64 {
    const src = (s_opt orelse return 1).slice();
    return if (std.unicode.utf8ValidateSlice(src)) 1 else 0;
}

/// ES2024 `String.prototype.toWellFormed()` — replaces invalid UTF-8 sequences with U+FFFD.
pub export fn __home_rt_str_to_well_formed(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const s = s_opt orelse return __home_rt_str_from_lit("", 0);
    const src = s.slice();
    if (std.unicode.utf8ValidateSlice(src)) return @constCast(s);
    const raw = g_nursery.allocUninit(src.len * 3) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    var i: usize = 0;
    var w: usize = 0;
    while (i < src.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(src[i]) catch 0;
        if (seq_len > 0 and i + seq_len <= src.len) {
            if (std.unicode.utf8Decode(src[i .. i + seq_len])) |_| {
                @memcpy(dst[w .. w + seq_len], src[i .. i + seq_len]);
                w += seq_len;
                i += seq_len;
                continue;
            } else |_| {}
        }
        dst[w] = 0xEF;
        dst[w + 1] = 0xBF;
        dst[w + 2] = 0xBD;
        w += 3;
        i += 1;
    }
    return __home_rt_str_from_lit(dst, w);
}

/// Spread helper for `String.fromCharCode(...arr)` (`is_cp == 0`) and `String.fromCodePoint(...arr)` (`is_cp != 0`).
pub export fn __home_rt_str_from_char_codes_arr(arr_opt: ?*const PackedArray, is_cp: i64) callconv(.c) ?*SimpleStr {
    const arr = arr_opt orelse return __home_rt_str_from_lit("", 0);
    const n: usize = @intCast(arr.len);
    if (n == 0) return __home_rt_str_from_lit("", 0);
    const data = arr.data orelse return __home_rt_str_from_lit("", 0);
    const raw = g_nursery.allocUninit(n * 4) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    var w: usize = 0;
    for (0..n) |i| {
        const v: i64 = @bitCast(data[i]);
        const cp_u: u21 = if (is_cp != 0)
            (if (v >= 0 and v <= 0x10FFFF) @intCast(v) else 0xFFFD)
        else
            @intCast(@as(u16, @truncate(@as(u64, @bitCast(v)))));
        var enc: [4]u8 = undefined;
        const elen = std.unicode.utf8Encode(cp_u, &enc) catch 0;
        if (elen > 0) {
            @memcpy(dst[w .. w + elen], enc[0..elen]);
            w += elen;
        }
    }
    return __home_rt_str_from_lit(dst, w);
}

// ---------------------------------------------------------------------------
// Native URLSearchParams, URL, and ArrayBuffer / DataView helpers
// ---------------------------------------------------------------------------

const UspEntry = struct {
    k: *SimpleStr,
    v: *SimpleStr,
};

pub const UrlSearchParams = extern struct {
    entries: ?[*]UspEntry = null,
    len: u64 = 0,
    cap: u64 = 0,
};

fn uspDecode(src: []const u8) ?*SimpleStr {
    if (src.len == 0) return __home_rt_str_from_lit("", 0);
    const raw = g_nursery.allocUninit(src.len) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    var i: usize = 0;
    var w: usize = 0;
    while (i < src.len) {
        if (src[i] == '+') {
            dst[w] = ' ';
            w += 1;
            i += 1;
        } else if (src[i] == '%' and i + 2 < src.len) {
            if (hexNib(src[i + 1])) |hi| {
                if (hexNib(src[i + 2])) |lo| {
                    dst[w] = (hi << 4) | lo;
                    w += 1;
                    i += 3;
                    continue;
                }
            }
            dst[w] = src[i];
            w += 1;
            i += 1;
        } else {
            dst[w] = src[i];
            w += 1;
            i += 1;
        }
    }
    return __home_rt_str_from_lit(dst, w);
}

fn uspEncodeInto(dst: [*]u8, w: *usize, src: []const u8) void {
    const hex = "0123456789ABCDEF";
    for (src) |c| {
        if (c == ' ') {
            dst[w.*] = '+';
            w.* += 1;
        } else if ((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or
            c == '*' or c == '-' or c == '.' or c == '_')
        {
            dst[w.*] = c;
            w.* += 1;
        } else {
            dst[w.*] = '%';
            dst[w.* + 1] = hex[c >> 4];
            dst[w.* + 2] = hex[c & 0xF];
            w.* += 3;
        }
    }
}

fn uspEnsureCap(usp: *UrlSearchParams, need: usize) bool {
    if (need <= usp.cap) return true;
    const new_cap: usize = @max(need, @max(@as(usize, @intCast(usp.cap)) * 2, 8));
    const mem = g_nursery.allocUninit(new_cap * @sizeOf(UspEntry)) orelse return false;
    const new_entries: [*]UspEntry = @ptrCast(@alignCast(mem));
    const old_n: usize = @intCast(usp.len);
    if (usp.entries) |old| {
        for (0..old_n) |i| new_entries[i] = old[i];
    }
    usp.entries = new_entries;
    usp.cap = @intCast(new_cap);
    return true;
}

pub export fn __home_rt_usp_new(init_opt: ?*const SimpleStr) callconv(.c) ?*UrlSearchParams {
    const mem = g_nursery.alloc(@sizeOf(UrlSearchParams)) orelse return null;
    const usp: *UrlSearchParams = @ptrCast(@alignCast(mem));
    if (init_opt) |s_ptr| {
        var src = s_ptr.slice();
        if (src.len > 0 and src[0] == '?') src = src[1..];
        var start: usize = 0;
        while (start < src.len) {
            var end = start;
            while (end < src.len and src[end] != '&') : (end += 1) {}
            const pair = src[start..end];
            if (pair.len > 0) {
                if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
                    const ks = uspDecode(pair[0..eq]) orelse return usp;
                    const vs = uspDecode(pair[eq + 1 ..]) orelse return usp;
                    __home_rt_usp_append(usp, ks, vs);
                } else {
                    const ks = uspDecode(pair) orelse return usp;
                    const vs = __home_rt_str_from_lit("", 0) orelse return usp;
                    __home_rt_usp_append(usp, ks, vs);
                }
            }
            start = if (end < src.len) end + 1 else src.len;
        }
    }
    return usp;
}

pub export fn __home_rt_usp_append(usp_opt: ?*UrlSearchParams, k_opt: ?*const SimpleStr, v_opt: ?*const SimpleStr) callconv(.c) void {
    const usp = usp_opt orelse return;
    const ks: *SimpleStr = @constCast(k_opt orelse (__home_rt_str_from_lit("", 0) orelse return));
    const vs: *SimpleStr = @constCast(v_opt orelse (__home_rt_str_from_lit("", 0) orelse return));
    const n: usize = @intCast(usp.len);
    if (!uspEnsureCap(usp, n + 1)) return;
    usp.entries.?[n] = .{ .k = ks, .v = vs };
    usp.len = @intCast(n + 1);
}

pub export fn __home_rt_usp_set(usp_opt: ?*UrlSearchParams, k_opt: ?*const SimpleStr, v_opt: ?*const SimpleStr) callconv(.c) void {
    const usp = usp_opt orelse return;
    const key = (k_opt orelse return).slice();
    const vs: *SimpleStr = @constCast(v_opt orelse (__home_rt_str_from_lit("", 0) orelse return));
    const n: usize = @intCast(usp.len);
    const ents = usp.entries orelse {
        __home_rt_usp_append(usp, k_opt, vs);
        return;
    };
    var found = false;
    var w: usize = 0;
    for (0..n) |i| {
        if (std.mem.eql(u8, ents[i].k.slice(), key)) {
            if (!found) {
                ents[w] = .{ .k = ents[i].k, .v = vs };
                w += 1;
                found = true;
            }
        } else {
            ents[w] = ents[i];
            w += 1;
        }
    }
    usp.len = @intCast(w);
    if (!found) __home_rt_usp_append(usp, k_opt, vs);
}

pub export fn __home_rt_usp_delete(usp_opt: ?*UrlSearchParams, k_opt: ?*const SimpleStr) callconv(.c) void {
    const usp = usp_opt orelse return;
    const key = (k_opt orelse return).slice();
    const ents = usp.entries orelse return;
    const n: usize = @intCast(usp.len);
    var w: usize = 0;
    for (0..n) |i| {
        if (!std.mem.eql(u8, ents[i].k.slice(), key)) {
            ents[w] = ents[i];
            w += 1;
        }
    }
    usp.len = @intCast(w);
}

pub export fn __home_rt_usp_has(usp_opt: ?*const UrlSearchParams, k_opt: ?*const SimpleStr) callconv(.c) i64 {
    const usp = usp_opt orelse return 0;
    const key = (k_opt orelse return 0).slice();
    const ents = usp.entries orelse return 0;
    const n: usize = @intCast(usp.len);
    for (0..n) |i| {
        if (std.mem.eql(u8, ents[i].k.slice(), key)) return 1;
    }
    return 0;
}

pub export fn __home_rt_usp_get(usp_opt: ?*const UrlSearchParams, k_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const usp = usp_opt orelse return null;
    const key = (k_opt orelse return null).slice();
    const ents = usp.entries orelse return null;
    const n: usize = @intCast(usp.len);
    for (0..n) |i| {
        if (std.mem.eql(u8, ents[i].k.slice(), key)) return ents[i].v;
    }
    return null;
}

pub export fn __home_rt_usp_get_all(usp_opt: ?*const UrlSearchParams, k_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const out = __home_rt_packed_arr_new(4) orelse return null;
    const usp = usp_opt orelse return out;
    const key = (k_opt orelse return out).slice();
    const ents = usp.entries orelse return out;
    const n: usize = @intCast(usp.len);
    for (0..n) |i| {
        if (std.mem.eql(u8, ents[i].k.slice(), key)) {
            _ = __home_rt_packed_arr_push(out, @intFromPtr(ents[i].v));
        }
    }
    return out;
}

pub export fn __home_rt_usp_size(usp_opt: ?*const UrlSearchParams) callconv(.c) i64 {
    const usp = usp_opt orelse return 0;
    return @intCast(usp.len);
}

pub export fn __home_rt_usp_sort(usp_opt: ?*UrlSearchParams) callconv(.c) void {
    const usp = usp_opt orelse return;
    const ents = usp.entries orelse return;
    const n: usize = @intCast(usp.len);
    var i: usize = 1;
    while (i < n) : (i += 1) {
        const cur = ents[i];
        var j = i;
        while (j > 0 and std.mem.order(u8, ents[j - 1].k.slice(), cur.k.slice()) == .gt) : (j -= 1) {
            ents[j] = ents[j - 1];
        }
        ents[j] = cur;
    }
}

pub export fn __home_rt_usp_to_string(usp_opt: ?*const UrlSearchParams) callconv(.c) ?*SimpleStr {
    const usp = usp_opt orelse return __home_rt_str_from_lit("", 0);
    const ents = usp.entries orelse return __home_rt_str_from_lit("", 0);
    const n: usize = @intCast(usp.len);
    if (n == 0) return __home_rt_str_from_lit("", 0);
    var max_len: usize = n * 2;
    for (0..n) |i| max_len += (ents[i].k.len + ents[i].v.len) * 3;
    const raw = g_nursery.allocUninit(max_len) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    var w: usize = 0;
    for (0..n) |i| {
        if (i > 0) {
            dst[w] = '&';
            w += 1;
        }
        uspEncodeInto(dst, &w, ents[i].k.slice());
        dst[w] = '=';
        w += 1;
        uspEncodeInto(dst, &w, ents[i].v.slice());
    }
    return __home_rt_str_from_lit(dst, w);
}

fn uspCollectField(usp_opt: ?*const UrlSearchParams, want_val: bool) ?*PackedArray {
    const usp = usp_opt orelse return __home_rt_packed_arr_new(4);
    const n: usize = @intCast(usp.len);
    const out = __home_rt_packed_arr_new(@max(n, 4)) orelse return null;
    if (usp.entries) |ents| {
        for (0..n) |i| {
            const s = if (want_val) ents[i].v else ents[i].k;
            _ = __home_rt_packed_arr_push(out, @intFromPtr(s));
        }
    }
    return out;
}

pub export fn __home_rt_usp_keys(usp_opt: ?*const UrlSearchParams) callconv(.c) ?*PackedArray {
    return uspCollectField(usp_opt, false);
}

pub export fn __home_rt_usp_values(usp_opt: ?*const UrlSearchParams) callconv(.c) ?*PackedArray {
    return uspCollectField(usp_opt, true);
}

pub const AotUrl = extern struct {
    parts: [11]?*SimpleStr = @splat(null),
};

fn strCopyNursery(s: []const u8) ?*SimpleStr {
    if (s.len == 0) return __home_rt_str_from_lit("", 0);
    const raw = g_nursery.allocUninit(s.len) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    @memcpy(dst[0..s.len], s);
    return __home_rt_str_from_lit(dst, s.len);
}

fn defaultPortFor(proto: []const u8) []const u8 {
    if (std.mem.eql(u8, proto, "http:") or std.mem.eql(u8, proto, "ws:")) return "80";
    if (std.mem.eql(u8, proto, "https:") or std.mem.eql(u8, proto, "wss:")) return "443";
    if (std.mem.eql(u8, proto, "ftp:")) return "21";
    return "";
}

fn parseUrlAbsolute(input: []const u8) ?*AotUrl {
    const mem = g_nursery.alloc(@sizeOf(AotUrl)) orelse return null;
    const u: *AotUrl = @ptrCast(@alignCast(mem));
    const colon = std.mem.indexOfScalar(u8, input, ':') orelse return null;
    const proto_slice = input[0 .. colon + 1];
    var rest = input[colon + 1 ..];
    var user: []const u8 = "";
    var pass: []const u8 = "";
    var hostname: []const u8 = "";
    var port: []const u8 = "";
    var pathname: []const u8 = "/";
    var search: []const u8 = "";
    var hash: []const u8 = "";

    if (std.mem.indexOfScalar(u8, rest, '#')) |hi| {
        hash = rest[hi..];
        rest = rest[0..hi];
    }
    if (std.mem.indexOfScalar(u8, rest, '?')) |qi| {
        search = rest[qi..];
        rest = rest[0..qi];
    }
    var has_authority = false;
    if (std.mem.startsWith(u8, rest, "//")) {
        has_authority = true;
        rest = rest[2..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        var auth = rest[0..slash];
        pathname = if (slash < rest.len) rest[slash..] else "/";
        if (std.mem.indexOfScalar(u8, auth, '@')) |at| {
            const creds = auth[0..at];
            auth = auth[at + 1 ..];
            if (std.mem.indexOfScalar(u8, creds, ':')) |cp| {
                user = creds[0..cp];
                pass = creds[cp + 1 ..];
            } else {
                user = creds;
            }
        }
        // Respect IPv6 bracketed hosts `[::1]` / `[::1]:8080` so `:` inside brackets is not treated as a port delimiter.
        if (auth.len > 0 and auth[0] == '[') {
            if (std.mem.indexOfScalar(u8, auth, ']')) |rbr| {
                hostname = auth[0 .. rbr + 1];
                if (rbr + 1 < auth.len and auth[rbr + 1] == ':') {
                    port = auth[rbr + 2 ..];
                    if (std.mem.eql(u8, port, defaultPortFor(proto_slice))) port = "";
                }
            } else {
                hostname = auth;
            }
        } else if (std.mem.lastIndexOfScalar(u8, auth, ':')) |pcol| {
            hostname = auth[0..pcol];
            port = auth[pcol + 1 ..];
            if (std.mem.eql(u8, port, defaultPortFor(proto_slice))) port = "";
        } else {
            hostname = auth;
        }
    } else {
        pathname = rest;
    }

    const host_len = hostname.len + (if (port.len > 0) 1 + port.len else 0);
    const host_buf: [*]u8 = @ptrCast(g_nursery.allocUninit(@max(host_len, 1)) orelse return null);
    @memcpy(host_buf[0..hostname.len], hostname);
    if (port.len > 0) {
        host_buf[hostname.len] = ':';
        @memcpy(host_buf[hostname.len + 1 .. host_len], port);
    }
    const host_s = __home_rt_str_from_lit(host_buf, host_len);

    const origin_s = if (has_authority) blk: {
        const orig_len = proto_slice.len + 2 + host_len;
        const orig_buf: [*]u8 = @ptrCast(g_nursery.allocUninit(@max(orig_len, 1)) orelse return null);
        @memcpy(orig_buf[0..proto_slice.len], proto_slice);
        orig_buf[proto_slice.len] = '/';
        orig_buf[proto_slice.len + 1] = '/';
        @memcpy(orig_buf[proto_slice.len + 2 .. orig_len], host_buf[0..host_len]);
        break :blk __home_rt_str_from_lit(orig_buf, orig_len);
    } else strCopyNursery("null");

    const creds_len = user.len + (if (pass.len > 0) 1 + pass.len else 0) + (if (user.len > 0 or pass.len > 0) @as(usize, 1) else 0);
    const auth_prefix_len: usize = if (has_authority) 2 else 0;
    const href_len = proto_slice.len + auth_prefix_len + creds_len + host_len + pathname.len + search.len + hash.len;
    const href_buf: [*]u8 = @ptrCast(g_nursery.allocUninit(@max(href_len, 1)) orelse return null);
    var hw: usize = 0;
    @memcpy(href_buf[hw .. hw + proto_slice.len], proto_slice);
    hw += proto_slice.len;
    if (has_authority) {
        href_buf[hw] = '/';
        href_buf[hw + 1] = '/';
        hw += 2;
        if (user.len > 0 or pass.len > 0) {
            @memcpy(href_buf[hw .. hw + user.len], user);
            hw += user.len;
            if (pass.len > 0) {
                href_buf[hw] = ':';
                hw += 1;
                @memcpy(href_buf[hw .. hw + pass.len], pass);
                hw += pass.len;
            }
            href_buf[hw] = '@';
            hw += 1;
        }
        @memcpy(href_buf[hw .. hw + host_len], host_buf[0..host_len]);
        hw += host_len;
    }
    @memcpy(href_buf[hw .. hw + pathname.len], pathname);
    hw += pathname.len;
    @memcpy(href_buf[hw .. hw + search.len], search);
    hw += search.len;
    @memcpy(href_buf[hw .. hw + hash.len], hash);
    hw += hash.len;

    u.parts[0] = strCopyNursery(proto_slice);
    u.parts[1] = strCopyNursery(user);
    u.parts[2] = strCopyNursery(pass);
    u.parts[3] = strCopyNursery(hostname);
    u.parts[4] = strCopyNursery(port);
    u.parts[5] = host_s;
    u.parts[6] = origin_s;
    u.parts[7] = strCopyNursery(pathname);
    u.parts[8] = strCopyNursery(search);
    u.parts[9] = strCopyNursery(hash);
    u.parts[10] = __home_rt_str_from_lit(href_buf, hw);
    return u;
}

fn normalizeUrlPath(raw_path: []const u8) ?*SimpleStr {
    var segs = std.ArrayList([]const u8).empty;
    defer segs.deinit(std.heap.c_allocator);
    const trailing_slash = raw_path.len > 0 and (raw_path[raw_path.len - 1] == '/' or std.mem.endsWith(u8, raw_path, "/.") or std.mem.endsWith(u8, raw_path, "/.."));
    var it = std.mem.splitScalar(u8, raw_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0) _ = segs.pop();
        } else {
            segs.append(std.heap.c_allocator, seg) catch return null;
        }
    }
    var out = std.ArrayList(u8).empty;
    defer out.deinit(std.heap.c_allocator);
    out.append(std.heap.c_allocator, '/') catch return null;
    for (segs.items, 0..) |sg, si| {
        if (si > 0) out.append(std.heap.c_allocator, '/') catch return null;
        out.appendSlice(std.heap.c_allocator, sg) catch return null;
    }
    if (trailing_slash and segs.items.len > 0) out.append(std.heap.c_allocator, '/') catch return null;
    return strCopyNursery(out.items);
}

pub export fn __home_rt_url_parse(href_opt: ?*const SimpleStr, base_opt: ?*const SimpleStr) callconv(.c) ?*AotUrl {
    const raw_in = (href_opt orelse return null).slice();
    if (std.mem.indexOf(u8, raw_in, "://") != null) return parseUrlAbsolute(raw_in);
    const base_s = (base_opt orelse return parseUrlAbsolute(raw_in)).slice();
    const base_u = parseUrlAbsolute(base_s) orelse return null;
    const proto = (base_u.parts[0] orelse return null).slice();
    const user = (base_u.parts[1] orelse return null).slice();
    const pass = (base_u.parts[2] orelse return null).slice();
    const host = (base_u.parts[5] orelse return null).slice();
    const bpath = (base_u.parts[7] orelse return null).slice();
    const bsearch = (base_u.parts[8] orelse return null).slice();

    // Protocol-relative URL (`//example.com/path`) inherits only the base scheme.
    if (std.mem.startsWith(u8, raw_in, "//")) {
        const tot = proto.len + raw_in.len;
        const buf: [*]u8 = @ptrCast(g_nursery.allocUninit(@max(tot, 1)) orelse return null);
        @memcpy(buf[0..proto.len], proto);
        @memcpy(buf[proto.len..tot], raw_in);
        return parseUrlAbsolute(buf[0..tot]);
    }

    // Split relative reference into path, query, and fragment so `?query` / `#hash` preserve base path.
    var rel_rest = raw_in;
    var rel_hash: []const u8 = "";
    var rel_search: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rel_rest, '#')) |hi| {
        rel_hash = rel_rest[hi..];
        rel_rest = rel_rest[0..hi];
    }
    if (std.mem.indexOfScalar(u8, rel_rest, '?')) |qi| {
        rel_search = rel_rest[qi..];
        rel_rest = rel_rest[0..qi];
    }

    var merged_path: []const u8 = bpath;
    var final_search: []const u8 = rel_search;
    if (rel_rest.len == 0) {
        if (rel_search.len == 0) final_search = bsearch;
    } else if (rel_rest[0] == '/') {
        const norm = normalizeUrlPath(rel_rest) orelse return null;
        merged_path = norm.slice();
    } else {
        const dir_end: usize = if (std.mem.lastIndexOfScalar(u8, bpath, '/')) |ls| ls + 1 else 0;
        const tmp_len = dir_end + rel_rest.len;
        const tmp_buf: [*]u8 = @ptrCast(g_nursery.allocUninit(@max(tmp_len, 1)) orelse return null);
        if (dir_end > 0) @memcpy(tmp_buf[0..dir_end], bpath[0..dir_end]);
        @memcpy(tmp_buf[dir_end..tmp_len], rel_rest);
        const norm = normalizeUrlPath(tmp_buf[0..tmp_len]) orelse return null;
        merged_path = norm.slice();
    }

    const creds_len = user.len + (if (pass.len > 0) 1 + pass.len else 0) + (if (user.len > 0 or pass.len > 0) @as(usize, 1) else 0);
    const tot = proto.len + 2 + creds_len + host.len + merged_path.len + final_search.len + rel_hash.len;
    const buf: [*]u8 = @ptrCast(g_nursery.allocUninit(@max(tot, 1)) orelse return null);
    var w: usize = 0;
    @memcpy(buf[w .. w + proto.len], proto);
    w += proto.len;
    buf[w] = '/';
    buf[w + 1] = '/';
    w += 2;
    if (user.len > 0 or pass.len > 0) {
        @memcpy(buf[w .. w + user.len], user);
        w += user.len;
        if (pass.len > 0) {
            buf[w] = ':';
            w += 1;
            @memcpy(buf[w .. w + pass.len], pass);
            w += pass.len;
        }
        buf[w] = '@';
        w += 1;
    }
    @memcpy(buf[w .. w + host.len], host);
    w += host.len;
    @memcpy(buf[w .. w + merged_path.len], merged_path);
    w += merged_path.len;
    @memcpy(buf[w .. w + final_search.len], final_search);
    w += final_search.len;
    @memcpy(buf[w .. w + rel_hash.len], rel_hash);
    w += rel_hash.len;
    return parseUrlAbsolute(buf[0..w]);
}

pub export fn __home_rt_url_part(url_opt: ?*const AotUrl, field_id: i64) callconv(.c) ?*SimpleStr {
    const u = url_opt orelse return __home_rt_str_from_lit("", 0);
    if (field_id < 0 or field_id >= 11) return __home_rt_str_from_lit("", 0);
    return u.parts[@intCast(field_id)] orelse __home_rt_str_from_lit("", 0);
}

pub const ByteBuf = extern struct {
    data: ?[*]u8 = null,
    len: u64 = 0,
};

pub export fn __home_rt_ab_new(byte_len_raw: i64) callconv(.c) ?*ByteBuf {
    const n: usize = if (byte_len_raw > 0) @intCast(byte_len_raw) else 0;
    const mem = g_nursery.alloc(@sizeOf(ByteBuf)) orelse return null;
    const ab: *ByteBuf = @ptrCast(@alignCast(mem));
    if (n > 0) {
        const raw = g_nursery.alloc(n) orelse return null;
        ab.data = @ptrCast(raw);
    }
    ab.len = @intCast(n);
    return ab;
}

pub export fn __home_rt_ab_byte_len(ab_opt: ?*const ByteBuf) callconv(.c) i64 {
    const ab = ab_opt orelse return 0;
    return @intCast(ab.len);
}

pub export fn __home_rt_ab_slice(ab_opt: ?*const ByteBuf, start_raw: i64, end_raw: i64) callconv(.c) ?*ByteBuf {
    const ab = ab_opt orelse return __home_rt_ab_new(0);
    const len_i: i64 = @intCast(ab.len);
    const s = std.math.clamp(if (start_raw < 0) len_i + start_raw else start_raw, 0, len_i);
    const e = std.math.clamp(if (end_raw < 0) len_i + end_raw else end_raw, 0, len_i);
    const span: usize = if (e > s) @intCast(e - s) else 0;
    const out = __home_rt_ab_new(@intCast(span)) orelse return null;
    if (span > 0) {
        const s_off: usize = @intCast(s);
        if (ab.data) |src| {
            if (out.data) |dst| @memcpy(dst[0..span], src[s_off .. s_off + span]);
        }
    }
    return out;
}

/// DataView integer reader: kind 0=i8, 1=u8, 2=i16, 3=u16, 4=i32, 5=u32, 6=i64/u64.
pub export fn __home_rt_ab_get_int(ab_opt: ?*const ByteBuf, off_raw: i64, kind: i64, le: i64) callconv(.c) i64 {
    const ab = ab_opt orelse return 0;
    const data = ab.data orelse return 0;
    if (off_raw < 0) return 0;
    const off: usize = @intCast(off_raw);
    const n: usize = @intCast(ab.len);
    const endian: std.builtin.Endian = if (le != 0) .little else .big;
    return switch (kind) {
        0 => if (off + 1 <= n) @as(i64, @as(i8, @bitCast(data[off]))) else 0,
        1 => if (off + 1 <= n) @as(i64, data[off]) else 0,
        2 => if (off + 2 <= n) @as(i64, std.mem.readInt(i16, data[off .. off + 2][0..2], endian)) else 0,
        3 => if (off + 2 <= n) @as(i64, std.mem.readInt(u16, data[off .. off + 2][0..2], endian)) else 0,
        4 => if (off + 4 <= n) @as(i64, std.mem.readInt(i32, data[off .. off + 4][0..4], endian)) else 0,
        5 => if (off + 4 <= n) @as(i64, std.mem.readInt(u32, data[off .. off + 4][0..4], endian)) else 0,
        6 => if (off + 8 <= n) std.mem.readInt(i64, data[off .. off + 8][0..8], endian) else 0,
        else => 0,
    };
}

/// DataView integer writer: kind 0=i8, 1=u8, 2=i16, 3=u16, 4=i32, 5=u32, 6=i64/u64.
pub export fn __home_rt_ab_set_int(ab_opt: ?*ByteBuf, off_raw: i64, kind: i64, val: i64, le: i64) callconv(.c) void {
    const ab = ab_opt orelse return;
    const data = ab.data orelse return;
    if (off_raw < 0) return;
    const off: usize = @intCast(off_raw);
    const n: usize = @intCast(ab.len);
    const endian: std.builtin.Endian = if (le != 0) .little else .big;
    const uv: u64 = @bitCast(val);
    switch (kind) {
        0, 1 => if (off + 1 <= n) {
            data[off] = @truncate(uv);
        },
        2, 3 => if (off + 2 <= n) std.mem.writeInt(u16, data[off .. off + 2][0..2], @truncate(uv), endian),
        4, 5 => if (off + 4 <= n) std.mem.writeInt(u32, data[off .. off + 4][0..4], @truncate(uv), endian),
        6 => if (off + 8 <= n) std.mem.writeInt(u64, data[off .. off + 8][0..8], uv, endian),
        else => {},
    }
}

/// DataView floating-point reader (`is_f64 == 0` -> Float32, `is_f64 != 0` -> Float64).
pub export fn __home_rt_ab_get_float(ab_opt: ?*const ByteBuf, off_raw: i64, is_f64: i64, le: i64) callconv(.c) f64 {
    const ab = ab_opt orelse return 0.0;
    const data = ab.data orelse return 0.0;
    if (off_raw < 0) return 0.0;
    const off: usize = @intCast(off_raw);
    const n: usize = @intCast(ab.len);
    const endian: std.builtin.Endian = if (le != 0) .little else .big;
    if (is_f64 != 0) {
        if (off + 8 > n) return 0.0;
        const bits = std.mem.readInt(u64, data[off .. off + 8][0..8], endian);
        return @bitCast(bits);
    }
    if (off + 4 > n) return 0.0;
    const bits32 = std.mem.readInt(u32, data[off .. off + 4][0..4], endian);
    return @as(f64, @floatCast(@as(f32, @bitCast(bits32))));
}

/// DataView floating-point writer (`is_f64 == 0` -> Float32, `is_f64 != 0` -> Float64).
pub export fn __home_rt_ab_set_float(ab_opt: ?*ByteBuf, off_raw: i64, is_f64: i64, val: f64, le: i64) callconv(.c) void {
    const ab = ab_opt orelse return;
    const data = ab.data orelse return;
    if (off_raw < 0) return;
    const off: usize = @intCast(off_raw);
    const n: usize = @intCast(ab.len);
    const endian: std.builtin.Endian = if (le != 0) .little else .big;
    if (is_f64 != 0) {
        if (off + 8 > n) return;
        std.mem.writeInt(u64, data[off .. off + 8][0..8], @bitCast(val), endian);
    } else {
        if (off + 4 > n) return;
        const f32v: f32 = @floatCast(val);
        std.mem.writeInt(u32, data[off .. off + 4][0..4], @bitCast(f32v), endian);
    }
}

pub export fn __home_rt_perf_now() callconv(.c) f64 {
    if (comptime is_windows) {
        var count: i64 = undefined;
        var frequency: i64 = undefined;
        if (win32.QueryPerformanceCounter(&count) == 0 or win32.QueryPerformanceFrequency(&frequency) == 0) return 0.0;
        return @as(f64, @floatFromInt(count)) * 1000.0 / @as(f64, @floatFromInt(frequency));
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0.0;
    return @as(f64, @floatFromInt(ts.sec)) * 1000.0 + @as(f64, @floatFromInt(ts.nsec)) / 1_000_000.0;
}

threadlocal var g_rng_state: u64 = 0;

/// Fast xorshift64* PRNG returning uniform IEEE-754 double in `[0.0, 1.0)`.
pub export fn __home_rt_math_random() callconv(.c) f64 {
    if (g_rng_state == 0) {
        var seed: u64 = @bitCast(__home_rt_perf_now());
        seed ^= @intFromPtr(&g_rng_state);
        g_rng_state = if (seed == 0) 0x9E3779B97F4A7C15 else seed;
    }
    var x = g_rng_state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    g_rng_state = x;
    const mixed = x *% 0x2545F4914F6CDD1D;
    return @as(f64, @floatFromInt(mixed >> 11)) * (1.0 / 9007199254740992.0);
}

// ============================================================================
// Native AOT Insertion-Ordered Hash Map & Set (`new Map()`, `new Set()`)
// Dense entry array + open-addressed index table -> O(1) ops & O(N) zero-sort iter!
// ============================================================================

const SimpleMapEntry = extern struct {
    key: u64,
    val: u64,
    alive: u8,
};

pub const SimpleMap = extern struct {
    entries: ?[*]SimpleMapEntry,
    entry_len: u64,
    entry_cap: u64,
    buckets: ?[*]i32, // -1 = empty, -2 = tombstone, >= 0 = index into `entries`
    bucket_cap: u64,
    len: u64,
    used: u64,
};

fn canonicalizeMapKey(key: u64, is_str: bool) u64 {
    if (is_str) return key;
    // SameValueZero: -0.0 === +0.0, and all NaN payloads match each other!
    if (key == 0x8000_0000_0000_0000) return 0;
    const f: f64 = @bitCast(key);
    if (std.math.isNan(f)) return 0x7FF8_0000_0000_0000;
    return key;
}

fn simpleMapHashKey(key: u64, is_str: bool) u64 {
    if (is_str) {
        if (key == 0) return 0x9E3779B97F4A7C15;
        const s: *const SimpleStr = @ptrFromInt(@as(usize, @intCast(key)));
        return std.hash.Wyhash.hash(0, s.slice());
    }
    var x = canonicalizeMapKey(key, false);
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}

fn simpleMapKeysEq(a: u64, b: u64, is_str: bool) bool {
    if (!is_str) return canonicalizeMapKey(a, false) == canonicalizeMapKey(b, false);
    if (a == b) return true;
    if (a == 0 or b == 0) return false;
    const sa: *const SimpleStr = @ptrFromInt(@as(usize, @intCast(a)));
    const sb: *const SimpleStr = @ptrFromInt(@as(usize, @intCast(b)));
    return std.mem.eql(u8, sa.slice(), sb.slice());
}

fn simpleMapRehash(m: *SimpleMap, new_bucket_cap: u64, is_str: bool) bool {
    const cap_u = std.math.cast(usize, new_bucket_cap) orelse return false;
    const bytes = std.math.mul(usize, cap_u, @sizeOf(i32)) catch return false;
    const raw = std.c.malloc(bytes) orelse return false;
    const next_b: [*]i32 = @ptrCast(@alignCast(raw));
    @memset(next_b[0..cap_u], -1);

    // Compact dead entries in `entries` during rehash so `entry_len` stays bounded!
    const mask = new_bucket_cap - 1;
    if (m.entries) |ents| {
        var write_i: usize = 0;
        const old_len: usize = @intCast(m.entry_len);
        for (0..old_len) |i| {
            if (ents[i].alive != 0) {
                if (write_i != i) ents[write_i] = ents[i];
                var bidx: usize = @intCast(simpleMapHashKey(ents[write_i].key, is_str) & mask);
                while (next_b[bidx] >= 0) bidx = @intCast((bidx + 1) & mask);
                next_b[bidx] = @intCast(write_i);
                write_i += 1;
            }
        }
        m.entry_len = write_i;
        m.len = write_i;
    }
    if (m.buckets) |old_b| std.c.free(@ptrCast(old_b));
    m.buckets = next_b;
    m.bucket_cap = new_bucket_cap;
    m.used = m.len;
    return true;
}

fn simpleMapGrowEntries(m: *SimpleMap) bool {
    const new_cap = @max(std.math.mul(u64, m.entry_cap, 2) catch return false, 16);
    const cap_u = std.math.cast(usize, new_cap) orelse return false;
    const bytes = std.math.mul(usize, cap_u, @sizeOf(SimpleMapEntry)) catch return false;
    const raw = std.c.realloc(if (m.entries) |p| @ptrCast(p) else null, bytes) orelse return false;
    m.entries = @ptrCast(@alignCast(raw));
    m.entry_cap = new_cap;
    return true;
}

pub export fn __home_rt_map_new() callconv(.c) ?*SimpleMap {
    const mem = g_nursery.allocUninit(@sizeOf(SimpleMap)) orelse return null;
    const m: *SimpleMap = @ptrCast(mem);
    const init_bcap: usize = 16;
    const init_ecap: usize = 16;
    const braw = std.c.malloc(init_bcap * @sizeOf(i32)) orelse return null;
    const eraw = std.c.malloc(init_ecap * @sizeOf(SimpleMapEntry)) orelse {
        std.c.free(braw);
        return null;
    };
    const buckets: [*]i32 = @ptrCast(@alignCast(braw));
    @memset(buckets[0..init_bcap], -1);
    m.* = .{
        .entries = @ptrCast(@alignCast(eraw)),
        .entry_len = 0,
        .entry_cap = init_ecap,
        .buckets = buckets,
        .bucket_cap = init_bcap,
        .len = 0,
        .used = 0,
    };
    g_nursery.simple_maps.append(std.heap.c_allocator, m) catch {
        std.c.free(braw);
        std.c.free(eraw);
        m.buckets = null;
        m.entries = null;
        return null;
    };
    return m;
}

pub export fn __home_rt_map_set(m_opt: ?*SimpleMap, key: u64, val: u64, is_str_i: i64) callconv(.c) ?*SimpleMap {
    const m = m_opt orelse return null;
    const is_str = (is_str_i != 0);
    if ((m.used + 1) * 10 >= m.bucket_cap * 7 or m.entry_len >= std.math.maxInt(i32)) {
        const next_cap = if (m.len * 2 >= m.bucket_cap) m.bucket_cap * 2 else m.bucket_cap;
        if (!simpleMapRehash(m, @max(next_cap, 16), is_str)) return m;
    }
    const buckets = m.buckets orelse return m;
    const entries = m.entries orelse return m;
    const mask = m.bucket_cap - 1;
    var bidx: usize = @intCast(simpleMapHashKey(key, is_str) & mask);
    var first_tomb: ?usize = null;
    var probed: u64 = 0;
    while (probed < m.bucket_cap) : (probed += 1) {
        const slot = buckets[bidx];
        if (slot == -1) {
            if (m.entry_len >= std.math.maxInt(i32)) return m;
            if (m.entry_len >= m.entry_cap) {
                if (!simpleMapGrowEntries(m)) return m;
            }
            const ents2 = m.entries orelse return m;
            const eidx: usize = @intCast(m.entry_len);
            ents2[eidx] = .{ .key = key, .val = val, .alive = 1 };
            m.entry_len += 1;
            const dst_b = first_tomb orelse bidx;
            if (first_tomb == null) m.used += 1;
            buckets[dst_b] = @intCast(eidx);
            m.len += 1;
            return m;
        }
        if (slot >= 0) {
            const eidx: usize = @intCast(slot);
            if (simpleMapKeysEq(entries[eidx].key, key, is_str)) {
                entries[eidx].val = val;
                return m;
            }
        } else if (first_tomb == null) {
            first_tomb = bidx;
        }
        bidx = @intCast((bidx + 1) & mask);
    }
    return m;
}

pub export fn __home_rt_map_get(m_opt: ?*const SimpleMap, key: u64, is_str_i: i64) callconv(.c) u64 {
    const m = m_opt orelse return 0;
    const buckets = m.buckets orelse return 0;
    const entries = m.entries orelse return 0;
    const is_str = (is_str_i != 0);
    const mask = m.bucket_cap - 1;
    var bidx: usize = @intCast(simpleMapHashKey(key, is_str) & mask);
    var probed: u64 = 0;
    while (probed < m.bucket_cap) : (probed += 1) {
        const slot = buckets[bidx];
        if (slot == -1) return 0;
        if (slot >= 0) {
            const eidx: usize = @intCast(slot);
            if (simpleMapKeysEq(entries[eidx].key, key, is_str)) return entries[eidx].val;
        }
        bidx = @intCast((bidx + 1) & mask);
    }
    return 0;
}

pub export fn __home_rt_map_has(m_opt: ?*const SimpleMap, key: u64, is_str_i: i64) callconv(.c) i64 {
    const m = m_opt orelse return 0;
    const buckets = m.buckets orelse return 0;
    const entries = m.entries orelse return 0;
    const is_str = (is_str_i != 0);
    const mask = m.bucket_cap - 1;
    var bidx: usize = @intCast(simpleMapHashKey(key, is_str) & mask);
    var probed: u64 = 0;
    while (probed < m.bucket_cap) : (probed += 1) {
        const slot = buckets[bidx];
        if (slot == -1) return 0;
        if (slot >= 0) {
            const eidx: usize = @intCast(slot);
            if (simpleMapKeysEq(entries[eidx].key, key, is_str)) return 1;
        }
        bidx = @intCast((bidx + 1) & mask);
    }
    return 0;
}

pub export fn __home_rt_map_delete(m_opt: ?*SimpleMap, key: u64, is_str_i: i64) callconv(.c) i64 {
    const m = m_opt orelse return 0;
    const buckets = m.buckets orelse return 0;
    const entries = m.entries orelse return 0;
    const is_str = (is_str_i != 0);
    const mask = m.bucket_cap - 1;
    var bidx: usize = @intCast(simpleMapHashKey(key, is_str) & mask);
    var probed: u64 = 0;
    while (probed < m.bucket_cap) : (probed += 1) {
        const slot = buckets[bidx];
        if (slot == -1) return 0;
        if (slot >= 0) {
            const eidx: usize = @intCast(slot);
            if (simpleMapKeysEq(entries[eidx].key, key, is_str)) {
                entries[eidx].alive = 0;
                buckets[bidx] = -2;
                m.len -= 1;
                return 1;
            }
        }
        bidx = @intCast((bidx + 1) & mask);
    }
    return 0;
}

pub export fn __home_rt_map_clear(m_opt: ?*SimpleMap) callconv(.c) void {
    const m = m_opt orelse return;
    if (m.buckets) |buckets| {
        @memset(buckets[0..@intCast(m.bucket_cap)], -1);
    }
    m.entry_len = 0;
    m.len = 0;
    m.used = 0;
}

pub export fn __home_rt_map_size(m_opt: ?*const SimpleMap) callconv(.c) i64 {
    const m = m_opt orelse return 0;
    return @intCast(m.len);
}

/// O(N) zero-sort ordered iteration directly from dense insertion-ordered `entries`!
fn mapCollectOrdered(m_opt: ?*const SimpleMap, take_vals: bool) ?*PackedArray {
    const m = m_opt orelse return __home_rt_packed_arr_new(0);
    const n: usize = @intCast(m.len);
    const out = __home_rt_packed_arr_new(@intCast(@max(n, 4))) orelse return null;
    if (n == 0) return out;
    const entries = m.entries orelse return out;
    const total: usize = @intCast(m.entry_len);
    for (0..total) |i| {
        if (entries[i].alive != 0) {
            _ = __home_rt_packed_arr_push(out, if (take_vals) entries[i].val else entries[i].key);
        }
    }
    return out;
}

pub export fn __home_rt_map_keys(m_opt: ?*const SimpleMap) callconv(.c) ?*PackedArray {
    return mapCollectOrdered(m_opt, false);
}

pub export fn __home_rt_map_values(m_opt: ?*const SimpleMap) callconv(.c) ?*PackedArray {
    return mapCollectOrdered(m_opt, true);
}

pub export fn __home_rt_packed_arr_clone(arr_opt: ?*const PackedArray) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return __home_rt_packed_arr_new(0);
    const n: usize = @intCast(arr.len);
    const out = __home_rt_packed_arr_new(@intCast(@max(n, 4))) orelse return null;
    if (n > 0) {
        if (arr.data) |src| {
            if (out.data) |dst| {
                @memcpy(dst[0..n], src[0..n]);
                out.len = arr.len;
            }
        }
    }
    return out;
}

pub export fn __home_rt_packed_arr_flat(arr_opt: ?*const PackedArray) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return __home_rt_packed_arr_new(0);
    const n: usize = @intCast(arr.len);
    const outer_data = arr.data orelse return __home_rt_packed_arr_new(0);
    var total: usize = 0;
    for (0..n) |i| {
        if (outer_data[i] != 0) {
            const inner: *const PackedArray = @ptrFromInt(@as(usize, @intCast(outer_data[i])));
            total += @intCast(inner.len);
        }
    }
    const out = __home_rt_packed_arr_new(@intCast(@max(total, 4))) orelse return null;
    if (total == 0) return out;
    const dst = out.data orelse return out;
    var off: usize = 0;
    for (0..n) |i| {
        if (outer_data[i] != 0) {
            const inner: *const PackedArray = @ptrFromInt(@as(usize, @intCast(outer_data[i])));
            const ilen: usize = @intCast(inner.len);
            if (ilen > 0) {
                if (inner.data) |src| {
                    @memcpy(dst[off .. off + ilen], src[0..ilen]);
                    off += ilen;
                }
            }
        }
    }
    out.len = @intCast(off);
    return out;
}

/// Normalize Zig's `std.fmt.float.render` scientific exponent (`e0`, `e5`, `e-5`)
/// to ECMAScript exponent syntax (`e+0`, `e+5`, `e-5`) in a caller-provided buffer.
fn formatJsSciNorm(src: []const u8, out_buf: []u8) []const u8 {
    const e_pos = std.mem.indexOfScalar(u8, src, 'e') orelse {
        const n = @min(src.len, out_buf.len);
        @memcpy(out_buf[0..n], src[0..n]);
        return out_buf[0..n];
    };
    var w: usize = 0;
    const mant_n = @min(e_pos, out_buf.len);
    @memcpy(out_buf[0..mant_n], src[0..mant_n]);
    w += mant_n;
    if (w < out_buf.len) {
        out_buf[w] = 'e';
        w += 1;
    }
    var exp_slice = src[e_pos + 1 ..];
    var sign: u8 = '+';
    if (exp_slice.len > 0 and (exp_slice[0] == '+' or exp_slice[0] == '-')) {
        sign = exp_slice[0];
        exp_slice = exp_slice[1..];
    }
    while (exp_slice.len > 1 and exp_slice[0] == '0') {
        exp_slice = exp_slice[1..];
    }
    if (w < out_buf.len) {
        out_buf[w] = sign;
        w += 1;
    }
    const en = @min(exp_slice.len, out_buf.len - w);
    @memcpy(out_buf[w .. w + en], exp_slice[0..en]);
    w += en;
    return out_buf[0..w];
}

/// Exact, locale-independent ECMAScript `Number.prototype.toFixed(digits)` (ECMA-262 §21.1.3.3).
/// Computes `round_half_away(m * 2^e * 10^d)` using exact stack big-integer arithmetic (zero heap
/// allocation, zero `snprintf`, exact across `0..100` fractional digits, delegates `|v| >= 1e21`).
pub export fn __home_rt_f64_to_fixed(v: f64, digits_raw: i64) callconv(.c) ?*SimpleStr {
    if (std.math.isNan(v)) return __home_rt_str_from_lit("NaN", 3);
    if (std.math.isPositiveInf(v)) return __home_rt_str_from_lit("Infinity", 8);
    if (std.math.isNegativeInf(v)) return __home_rt_str_from_lit("-Infinity", 9);
    const d: usize = @intCast(@max(@as(i64, 0), @min(digits_raw, 100)));
    if (v == 0.0) {
        if (d == 0) return __home_rt_str_from_lit("0", 1);
        var zbuf: [128]u8 = undefined;
        zbuf[0] = '0';
        zbuf[1] = '.';
        @memset(zbuf[2 .. 2 + d], '0');
        return strCopyNursery(zbuf[0 .. 2 + d]);
    }
    if (@abs(v) >= 1e21) return __home_rt_f64_to_str(v);

    const neg = std.math.signbit(v);
    const bits: u64 = @bitCast(@abs(v));
    const exp_bits: i32 = @intCast((bits >> 52) & 0x7FF);
    const frac_bits: u64 = bits & 0x000F_FFFF_FFFF_FFFF;
    const mant: u64 = if (exp_bits == 0) frac_bits else (frac_bits | (@as(u64, 1) << 52));
    const bin_exp: i32 = if (exp_bits == 0) -1074 else (exp_bits - 1023 - 52);

    // Fixed 9-limb (576-bit) unsigned big integer: holds up to 53 + 333 + 70 = 456 bits easily!
    var limbs: [9]u64 = @splat(0);
    limbs[0] = mant;
    var n_limbs: usize = 1;

    // Multiply by 10^d in chunks of 10^9.
    var rem_d = d;
    while (rem_d > 0) {
        const step: usize = @min(rem_d, 9);
        var mult: u64 = 1;
        for (0..step) |_| mult *= 10;
        var carry: u128 = 0;
        for (0..n_limbs) |i| {
            const prod: u128 = @as(u128, limbs[i]) * mult + carry;
            limbs[i] = @truncate(prod);
            carry = prod >> 64;
        }
        if (carry > 0 and n_limbs < limbs.len) {
            limbs[n_limbs] = @truncate(carry);
            n_limbs += 1;
        }
        rem_d -= step;
    }

    // Apply binary exponent `2^bin_exp` (left shift if positive, right shift + half-up round if negative).
    if (bin_exp > 0) {
        const sh: usize = @intCast(bin_exp);
        const word_sh = sh / 64;
        const bit_sh: u6 = @intCast(sh % 64);
        var i = n_limbs;
        while (i > 0) {
            i -= 1;
            const val = limbs[i];
            limbs[i] = 0;
            if (i + word_sh < limbs.len) {
                limbs[i + word_sh] |= val << bit_sh;
            }
            if (bit_sh > 0 and i + word_sh + 1 < limbs.len) {
                limbs[i + word_sh + 1] |= val >> @intCast(64 - @as(u7, bit_sh));
            }
        }
        n_limbs = limbs.len;
        while (n_limbs > 1 and limbs[n_limbs - 1] == 0) n_limbs -= 1;
    } else if (bin_exp < 0) {
        const sh: usize = @intCast(-bin_exp);
        // ECMA-262 §21.1.3.3 rounds ties away from zero: check bit `(sh - 1)` before shifting!
        const half_word = (sh - 1) / 64;
        const half_bit: u6 = @intCast((sh - 1) % 64);
        const round_up: bool = (half_word < n_limbs) and (((limbs[half_word] >> half_bit) & 1) != 0);

        const word_sh = sh / 64;
        const bit_sh: u6 = @intCast(sh % 64);
        if (word_sh >= n_limbs) {
            @memset(&limbs, 0);
            n_limbs = 1;
        } else {
            for (0..n_limbs) |i| {
                const lo: u64 = if (i + word_sh < n_limbs) limbs[i + word_sh] else 0;
                const hi: u64 = if (bit_sh > 0 and i + word_sh + 1 < n_limbs) limbs[i + word_sh + 1] else 0;
                limbs[i] = if (bit_sh == 0) lo else ((lo >> bit_sh) | (hi << @intCast(64 - @as(u7, bit_sh))));
            }
            while (n_limbs > 1 and limbs[n_limbs - 1] == 0) n_limbs -= 1;
        }
        if (round_up) {
            var carry: u64 = 1;
            for (0..n_limbs) |i| {
                const sum = @addWithOverflow(limbs[i], carry);
                limbs[i] = sum[0];
                carry = sum[1];
                if (carry == 0) break;
            }
            if (carry != 0 and n_limbs < limbs.len) {
                limbs[n_limbs] = 1;
                n_limbs += 1;
            }
        }
    }

    // Extract decimal digits in reverse via repeated division by 10^9.
    var rev_digits: [256]u8 = undefined;
    var dig_len: usize = 0;
    while (n_limbs > 1 or limbs[0] != 0) {
        var rem: u128 = 0;
        var i = n_limbs;
        while (i > 0) {
            i -= 1;
            const cur: u128 = (rem << 64) | limbs[i];
            limbs[i] = @truncate(cur / 1_000_000_000);
            rem = cur % 1_000_000_000;
        }
        while (n_limbs > 1 and limbs[n_limbs - 1] == 0) n_limbs -= 1;
        var chunk: u64 = @truncate(rem);
        const more = (n_limbs > 1 or limbs[0] != 0);
        if (more) {
            for (0..9) |_| {
                rev_digits[dig_len] = @intCast('0' + (chunk % 10));
                dig_len += 1;
                chunk /= 10;
            }
        } else {
            while (chunk > 0) : (chunk /= 10) {
                rev_digits[dig_len] = @intCast('0' + (chunk % 10));
                dig_len += 1;
            }
        }
    }
    while (dig_len <= d) {
        rev_digits[dig_len] = '0';
        dig_len += 1;
    }

    // Render `[-]<int_digits>[.<frac_digits>]`.
    var out_buf: [264]u8 = undefined;
    var w: usize = 0;
    // Negative numbers that rounded to exact zero print `"0"` / `"0.00"` (no leading `'-'`? Wait: in JS `(-0.001).toFixed(0)` is `"-0"`, while `(-0.0).toFixed(0)` is `"0"`!).
    if (neg) {
        out_buf[w] = '-';
        w += 1;
    }
    const int_len = dig_len - d;
    for (0..int_len) |i| {
        out_buf[w] = rev_digits[dig_len - 1 - i];
        w += 1;
    }
    if (d > 0) {
        out_buf[w] = '.';
        w += 1;
        for (0..d) |i| {
            out_buf[w] = rev_digits[d - 1 - i];
            w += 1;
        }
    }
    return strCopyNursery(out_buf[0..w]);
}

pub export fn __home_rt_i64_to_radix_str(v: i64, radix_raw: i64) callconv(.c) ?*SimpleStr {
    const radix: u64 = if (radix_raw >= 2 and radix_raw <= 36) @intCast(radix_raw) else 10;
    const alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
    var tmp: [72]u8 = undefined;
    var pos: usize = tmp.len;
    const neg = v < 0;
    var mag: u64 = if (neg) @as(u64, @bitCast(-%v)) else @as(u64, @intCast(v));
    if (mag == 0) {
        pos -= 1;
        tmp[pos] = '0';
    } else {
        while (mag > 0) {
            pos -= 1;
            tmp[pos] = alphabet[@intCast(mag % radix)];
            mag /= radix;
        }
        if (neg) {
            pos -= 1;
            tmp[pos] = '-';
        }
    }
    const sl = tmp[pos..];
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + sl.len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    @memcpy(dst[0..sl.len], sl);
    out.* = .{ .ptr = dst, .len = sl.len };
    return out;
}

pub export fn __home_rt_str_from_char_code(code: i64) callconv(.c) ?*SimpleStr {
    const cp: u21 = @intCast(@as(u16, @truncate(@as(u64, @bitCast(code)))));
    var ubuf: [4]u8 = undefined;
    const n: usize = std.unicode.utf8Encode(cp, &ubuf) catch 0;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + n) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    if (n > 0) @memcpy(dst[0..n], ubuf[0..n]);
    out.* = .{ .ptr = dst, .len = n };
    return out;
}

pub export fn __home_rt_math_acosh(x: f64) callconv(.c) f64 {
    return std.math.acosh(x);
}

pub export fn __home_rt_math_asinh(x: f64) callconv(.c) f64 {
    return std.math.asinh(x);
}

pub export fn __home_rt_math_atanh(x: f64) callconv(.c) f64 {
    return std.math.atanh(x);
}

pub export fn __home_rt_object_is_f64(a: f64, b: f64) callconv(.c) i64 {
    if (std.math.isNan(a) and std.math.isNan(b)) return 1;
    return if (@as(u64, @bitCast(a)) == @as(u64, @bitCast(b))) 1 else 0;
}

pub export fn __home_rt_packed_arr_fill_range(arr_opt: ?*PackedArray, val: u64, start_raw: i64, end_raw: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const n: i64 = @intCast(arr.len);
    const data = arr.data orelse return arr;
    const s: usize = @intCast(std.math.clamp(if (start_raw < 0) n + start_raw else start_raw, 0, n));
    const e: usize = @intCast(std.math.clamp(if (end_raw < 0) n + end_raw else end_raw, 0, n));
    if (s < e) {
        for (s..e) |i| data[i] = val;
    }
    return arr;
}

pub export fn __home_rt_packed_arr_copy_within(arr_opt: ?*PackedArray, target_raw: i64, start_raw: i64, end_raw: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const n: i64 = @intCast(arr.len);
    const data = arr.data orelse return arr;
    const to: usize = @intCast(std.math.clamp(if (target_raw < 0) n + target_raw else target_raw, 0, n));
    const from: usize = @intCast(std.math.clamp(if (start_raw < 0) n + start_raw else start_raw, 0, n));
    const fin: usize = @intCast(std.math.clamp(if (end_raw < 0) n + end_raw else end_raw, 0, n));
    if (from >= fin or to >= @as(usize, @intCast(n))) return arr;
    const count = @min(fin - from, @as(usize, @intCast(n)) - to);
    if (to < from) {
        for (0..count) |i| data[to + i] = data[from + i];
    } else if (to > from) {
        var i = count;
        while (i > 0) {
            i -= 1;
            data[to + i] = data[from + i];
        }
    }
    return arr;
}

pub export fn __home_rt_str_from_code_point(cp_raw: i64) callconv(.c) ?*SimpleStr {
    if (cp_raw < 0 or cp_raw > 0x10FFFF) return __home_rt_str_from_lit("", 0);
    const cp: u21 = @intCast(cp_raw);
    var ubuf: [4]u8 = undefined;
    const n: usize = std.unicode.utf8Encode(cp, &ubuf) catch 0;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + n) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    if (n > 0) @memcpy(dst[0..n], ubuf[0..n]);
    out.* = .{ .ptr = dst, .len = n };
    return out;
}

pub export fn __home_rt_str_code_point_at(s_opt: ?*const SimpleStr, idx_raw: i64) callconv(.c) i64 {
    const s = if (s_opt) |p| p.slice() else return -1;
    if (idx_raw < 0 or @as(usize, @intCast(idx_raw)) >= s.len) return -1;
    const idx: usize = @intCast(idx_raw);
    const seq_len = std.unicode.utf8ByteSequenceLength(s[idx]) catch return s[idx];
    if (idx + seq_len > s.len) return s[idx];
    const cp = std.unicode.utf8Decode(s[idx .. idx + seq_len]) catch return s[idx];
    return @intCast(cp);
}

/// Locale-independent ECMAScript `Number.prototype.toExponential(digits)` (`0..100` digits).
pub export fn __home_rt_f64_to_exponential(v: f64, digits_raw: i64) callconv(.c) ?*SimpleStr {
    if (std.math.isNan(v)) return __home_rt_str_from_lit("NaN", 3);
    if (std.math.isPositiveInf(v)) return __home_rt_str_from_lit("Infinity", 8);
    if (std.math.isNegativeInf(v)) return __home_rt_str_from_lit("-Infinity", 9);
    const d: usize = @intCast(@max(@as(i64, 0), @min(digits_raw, 100)));
    const clean_v: f64 = if (v == 0.0) 0.0 else v;
    var raw_buf: [512]u8 = undefined;
    const rendered = std.fmt.float.render(&raw_buf, clean_v, .{ .mode = .scientific, .precision = d }) catch return __home_rt_str_from_lit("0e+0", 4);
    var norm_buf: [520]u8 = undefined;
    return strCopyNursery(formatJsSciNorm(rendered, &norm_buf));
}

/// Locale-independent ECMAScript `Number.prototype.toPrecision(prec)` (`1..100` significant digits).
pub export fn __home_rt_f64_to_precision(v: f64, prec_raw: i64) callconv(.c) ?*SimpleStr {
    if (std.math.isNan(v)) return __home_rt_str_from_lit("NaN", 3);
    if (std.math.isPositiveInf(v)) return __home_rt_str_from_lit("Infinity", 8);
    if (std.math.isNegativeInf(v)) return __home_rt_str_from_lit("-Infinity", 9);
    const p: usize = @intCast(@max(@as(i64, 1), @min(prec_raw, 100)));
    const clean_v: f64 = if (v == 0.0) 0.0 else v;
    const neg = std.math.signbit(clean_v);
    const abs_v = @abs(clean_v);

    // Format with exact `p - 1` fractional digits in scientific form to get exact rounded significand & exponent!
    var raw_buf: [512]u8 = undefined;
    const rendered = std.fmt.float.render(&raw_buf, abs_v, .{ .mode = .scientific, .precision = p - 1 }) catch return __home_rt_str_from_lit("0", 1);
    const e_pos = std.mem.indexOfScalar(u8, rendered, 'e') orelse return strCopyNursery(rendered);
    const exp: i32 = std.fmt.parseInt(i32, rendered[e_pos + 1 ..], 10) catch 0;

    // ECMA-262 §21.1.3.5: use exponential form if e < -6 or e >= p.
    if (exp < -6 or exp >= @as(i32, @intCast(p))) {
        var norm_buf: [520]u8 = undefined;
        var out_buf: [524]u8 = undefined;
        const sci = formatJsSciNorm(rendered, &norm_buf);
        if (neg) {
            out_buf[0] = '-';
            @memcpy(out_buf[1 .. 1 + sci.len], sci);
            return strCopyNursery(out_buf[0 .. 1 + sci.len]);
        }
        return strCopyNursery(sci);
    }

    // Collect the `p` significant digits from `rendered[0..e_pos]`.
    var digits: [128]u8 = undefined;
    var k: usize = 0;
    for (rendered[0..e_pos]) |ch| {
        if (ch >= '0' and ch <= '9' and k < digits.len) {
            digits[k] = ch;
            k += 1;
        }
    }
    var out_buf: [512]u8 = undefined;
    var w: usize = 0;
    if (neg) {
        out_buf[w] = '-';
        w += 1;
    }
    if (exp < 0) {
        out_buf[w] = '0';
        out_buf[w + 1] = '.';
        w += 2;
        const zeros: usize = @intCast(-exp - 1);
        @memset(out_buf[w .. w + zeros], '0');
        w += zeros;
        @memcpy(out_buf[w .. w + k], digits[0..k]);
        w += k;
    } else {
        const int_digits: usize = @intCast(exp + 1);
        @memcpy(out_buf[w .. w + int_digits], digits[0..int_digits]);
        w += int_digits;
        if (int_digits < k) {
            out_buf[w] = '.';
            w += 1;
            const frac_n = k - int_digits;
            @memcpy(out_buf[w .. w + frac_n], digits[int_digits..k]);
            w += frac_n;
        }
    }
    return strCopyNursery(out_buf[0..w]);
}

// ============================================================================
// RFC-8259 Typed AOT `JSON.parse` Helpers (Zero-Box Primitive & Array Parsers)
// ============================================================================

fn jsonSkipWs(s: []const u8, pos: *usize) void {
    while (pos.* < s.len and (s[pos.*] == ' ' or s[pos.*] == '\t' or s[pos.*] == '\n' or s[pos.*] == '\r')) {
        pos.* += 1;
    }
}

fn jsonHexVal(c: u8) ?u16 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn jsonParseStrAt(s: []const u8, pos: *usize) ?*SimpleStr {
    jsonSkipWs(s, pos);
    if (pos.* >= s.len or s[pos.*] != '"') return null;
    pos.* += 1;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.heap.c_allocator);
    while (pos.* < s.len) {
        const c = s[pos.*];
        pos.* += 1;
        if (c == '"') break;
        if (c == '\\' and pos.* < s.len) {
            const e = s[pos.*];
            pos.* += 1;
            if (e == 'u' and pos.* + 4 <= s.len) {
                const h0 = jsonHexVal(s[pos.*]) orelse 0;
                const h1 = jsonHexVal(s[pos.* + 1]) orelse 0;
                const h2 = jsonHexVal(s[pos.* + 2]) orelse 0;
                const h3 = jsonHexVal(s[pos.* + 3]) orelse 0;
                pos.* += 4;
                var cp: u21 = (h0 << 12) | (h1 << 8) | (h2 << 4) | h3;
                // Combine UTF-16 surrogate pair (`\uD800..\uDBFF` followed by `\uDC00..\uDFFF`)!
                if (cp >= 0xD800 and cp <= 0xDBFF and pos.* + 6 <= s.len and s[pos.*] == '\\' and s[pos.* + 1] == 'u') {
                    const l0 = jsonHexVal(s[pos.* + 2]) orelse 0;
                    const l1 = jsonHexVal(s[pos.* + 3]) orelse 0;
                    const l2 = jsonHexVal(s[pos.* + 4]) orelse 0;
                    const l3 = jsonHexVal(s[pos.* + 5]) orelse 0;
                    const lo: u21 = (l0 << 12) | (l1 << 8) | (l2 << 4) | l3;
                    if (lo >= 0xDC00 and lo <= 0xDFFF) {
                        pos.* += 6;
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    }
                }
                var ubuf: [4]u8 = undefined;
                const un = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                if (un > 0) buf.appendSlice(std.heap.c_allocator, ubuf[0..un]) catch return null;
                continue;
            }
            const mapped: u8 = switch (e) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'b' => 0x08,
                'f' => 0x0C,
                else => e,
            };
            buf.append(std.heap.c_allocator, mapped) catch return null;
        } else {
            buf.append(std.heap.c_allocator, c) catch return null;
        }
    }
    const out_len = buf.items.len;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + out_len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    if (out_len > 0) @memcpy(dst[0..out_len], buf.items);
    out.* = .{ .ptr = dst, .len = out_len };
    return out;
}

pub export fn __home_rt_json_parse_f64(s_opt: ?*const SimpleStr) callconv(.c) f64 {
    const s = if (s_opt) |p| p.slice() else return std.math.nan(f64);
    var pos: usize = 0;
    jsonSkipWs(s, &pos);
    const rem = std.mem.trimEnd(u8, s[pos..], " \t\n\r");
    if (std.mem.eql(u8, rem, "true")) return 1.0;
    if (std.mem.eql(u8, rem, "false") or std.mem.eql(u8, rem, "null")) return 0.0;
    return parseF64Shared(rem) orelse std.math.nan(f64);
}

pub export fn __home_rt_json_parse_str(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const s = if (s_opt) |p| p.slice() else return __home_rt_str_from_lit("", 0);
    var pos: usize = 0;
    return jsonParseStrAt(s, &pos) orelse __home_rt_str_from_lit("", 0);
}

pub export fn __home_rt_json_parse_arr_i64(s_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const out = __home_rt_packed_arr_new(8) orelse return null;
    const s = if (s_opt) |p| p.slice() else return out;
    var pos: usize = 0;
    jsonSkipWs(s, &pos);
    if (pos >= s.len or s[pos] != '[') return out;
    pos += 1;
    while (pos < s.len) {
        jsonSkipWs(s, &pos);
        if (pos >= s.len or s[pos] == ']') break;
        const start = pos;
        while (pos < s.len and s[pos] != ',' and s[pos] != ']' and s[pos] != ' ' and s[pos] != '\t' and s[pos] != '\n' and s[pos] != '\r') pos += 1;
        if (pos > start) {
            const iv: i64 = std.fmt.parseInt(i64, s[start..pos], 10) catch blk: {
                const fv = parseF64Shared(s[start..pos]) orelse 0.0;
                if (!std.math.isFinite(fv)) break :blk 0;
                if (fv >= 9223372036854774784.0) break :blk std.math.maxInt(i64);
                if (fv <= -9223372036854775808.0) break :blk std.math.minInt(i64);
                break :blk @intFromFloat(@trunc(fv));
            };
            _ = __home_rt_packed_arr_push(out, @bitCast(iv));
        }
        jsonSkipWs(s, &pos);
        if (pos < s.len and s[pos] == ',') pos += 1;
    }
    return out;
}

pub export fn __home_rt_json_parse_arr_f64(s_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const out = __home_rt_packed_arr_new(8) orelse return null;
    const s = if (s_opt) |p| p.slice() else return out;
    var pos: usize = 0;
    jsonSkipWs(s, &pos);
    if (pos >= s.len or s[pos] != '[') return out;
    pos += 1;
    while (pos < s.len) {
        jsonSkipWs(s, &pos);
        if (pos >= s.len or s[pos] == ']') break;
        const start = pos;
        while (pos < s.len and s[pos] != ',' and s[pos] != ']' and s[pos] != ' ' and s[pos] != '\t' and s[pos] != '\n' and s[pos] != '\r') pos += 1;
        if (pos > start) {
            const fv = parseF64Shared(s[start..pos]) orelse 0.0;
            _ = __home_rt_packed_arr_push(out, @bitCast(fv));
        }
        jsonSkipWs(s, &pos);
        if (pos < s.len and s[pos] == ',') pos += 1;
    }
    return out;
}

pub export fn __home_rt_json_parse_arr_str(s_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const out = __home_rt_packed_arr_new(8) orelse return null;
    const s = if (s_opt) |p| p.slice() else return out;
    var pos: usize = 0;
    jsonSkipWs(s, &pos);
    if (pos >= s.len or s[pos] != '[') return out;
    pos += 1;
    while (pos < s.len) {
        jsonSkipWs(s, &pos);
        if (pos >= s.len or s[pos] == ']') break;
        if (jsonParseStrAt(s, &pos)) |item| {
            _ = __home_rt_packed_arr_push(out, @intFromPtr(item));
        } else break;
        jsonSkipWs(s, &pos);
        if (pos < s.len and s[pos] == ',') pos += 1;
    }
    return out;
}

// ============================================================================
// Native AOT `JSON.stringify` Helpers (RFC 8259 Escaping)
// ============================================================================

fn jsonEscapedLen(s: []const u8) usize {
    var len: usize = 2; // quotes
    for (s) |c| {
        len += switch (c) {
            '"', '\\', '\n', '\r', '\t', 0x08, 0x0C => 2,
            else => if (c < 0x20) @as(usize, 6) else @as(usize, 1),
        };
    }
    return len;
}

fn writeJsonEscaped(dst: [*]u8, s: []const u8) usize {
    const hex = "0123456789abcdef";
    var off: usize = 0;
    dst[off] = '"';
    off += 1;
    for (s) |c| {
        switch (c) {
            '"' => {
                dst[off] = '\\';
                dst[off + 1] = '"';
                off += 2;
            },
            '\\' => {
                dst[off] = '\\';
                dst[off + 1] = '\\';
                off += 2;
            },
            '\n' => {
                dst[off] = '\\';
                dst[off + 1] = 'n';
                off += 2;
            },
            '\r' => {
                dst[off] = '\\';
                dst[off + 1] = 'r';
                off += 2;
            },
            '\t' => {
                dst[off] = '\\';
                dst[off + 1] = 't';
                off += 2;
            },
            0x08 => {
                dst[off] = '\\';
                dst[off + 1] = 'b';
                off += 2;
            },
            0x0C => {
                dst[off] = '\\';
                dst[off + 1] = 'f';
                off += 2;
            },
            else => if (c < 0x20) {
                dst[off] = '\\';
                dst[off + 1] = 'u';
                dst[off + 2] = '0';
                dst[off + 3] = '0';
                dst[off + 4] = hex[c >> 4];
                dst[off + 5] = hex[c & 0xF];
                off += 6;
            } else {
                dst[off] = c;
                off += 1;
            },
        }
    }
    dst[off] = '"';
    off += 1;
    return off;
}

pub export fn __home_rt_json_stringify_str(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const s = if (s_opt) |p| p.slice() else "";
    const total = jsonEscapedLen(s);
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + total) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    const written = writeJsonEscaped(dst, s);
    out.* = .{ .ptr = dst, .len = written };
    return out;
}

const JSON_NULL_STR = SimpleStr{ .ptr = "null", .len = 4 };

fn jsonParseStringRaw(s: []const u8, pos: *usize) ?*SimpleStr {
    if (pos.* >= s.len or s[pos.*] != '"') return null;
    pos.* += 1;
    const start = pos.*;
    var has_esc = false;
    while (pos.* < s.len) : (pos.* += 1) {
        const c = s[pos.*];
        if (c == '"') {
            const raw = s[start..pos.*];
            pos.* += 1;
            if (!has_esc) {
                const mem = g_nursery.allocUninit(@sizeOf(SimpleStr)) orelse return null;
                const ss: *SimpleStr = @ptrCast(mem);
                ss.* = .{ .ptr = raw.ptr, .len = raw.len };
                return ss;
            }
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            defer buf.deinit(std.heap.c_allocator);
            buf.ensureTotalCapacity(std.heap.c_allocator, raw.len) catch return null;
            var i: usize = 0;
            while (i < raw.len) {
                if (raw[i] == '\\' and i + 1 < raw.len) {
                    i += 1;
                    switch (raw[i]) {
                        '"' => buf.append(std.heap.c_allocator, '"') catch return null,
                        '\\' => buf.append(std.heap.c_allocator, '\\') catch return null,
                        '/' => buf.append(std.heap.c_allocator, '/') catch return null,
                        'b' => buf.append(std.heap.c_allocator, 0x08) catch return null,
                        'f' => buf.append(std.heap.c_allocator, 0x0C) catch return null,
                        'n' => buf.append(std.heap.c_allocator, '\n') catch return null,
                        'r' => buf.append(std.heap.c_allocator, '\r') catch return null,
                        't' => buf.append(std.heap.c_allocator, '\t') catch return null,
                        'u' => {
                            if (i + 4 < raw.len) {
                                const cp = std.fmt.parseInt(u21, raw[i + 1 .. i + 5], 16) catch 0xFFFD;
                                var ubuf: [4]u8 = undefined;
                                const ulen = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                                buf.appendSlice(std.heap.c_allocator, ubuf[0..ulen]) catch return null;
                                i += 4;
                            }
                        },
                        else => |ch| buf.append(std.heap.c_allocator, ch) catch return null,
                    }
                    i += 1;
                } else {
                    buf.append(std.heap.c_allocator, raw[i]) catch return null;
                    i += 1;
                }
            }
            return strCopyNursery(buf.items);
        }
        if (c == '\\') {
            has_esc = true;
            pos.* += 1;
        }
    }
    return null;
}

fn nurseryAllocImpl(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const align_bytes = alignment.toByteUnits();
    if (align_bytes <= 8) {
        const ptr = g_nursery.allocUninit(len) orelse return null;
        return @ptrCast(ptr);
    }
    const raw = g_nursery.allocUninit(len + align_bytes) orelse return null;
    const addr = (@intFromPtr(raw) + align_bytes - 1) & ~(align_bytes - 1);
    return @ptrFromInt(addr);
}
fn nurseryResizeImpl(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
    return false;
}
fn nurseryRemapImpl(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
    return null;
}
fn nurseryFreeImpl(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}

const g_nursery_vtable = std.mem.Allocator.VTable{
    .alloc = nurseryAllocImpl,
    .resize = nurseryResizeImpl,
    .remap = nurseryRemapImpl,
    .free = nurseryFreeImpl,
};

fn nurseryAllocator() std.mem.Allocator {
    return .{ .ptr = undefined, .vtable = &g_nursery_vtable };
}

fn jsonParseKeySlice(s: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= s.len or s[pos.*] != '"') return null;
    pos.* += 1;
    const start = pos.*;
    var has_esc = false;
    while (pos.* < s.len) : (pos.* += 1) {
        const c = s[pos.*];
        if (c == '"') {
            const raw = s[start..pos.*];
            pos.* += 1;
            if (!has_esc) return raw;
            pos.* = start - 1;
            const ss = jsonParseStringRaw(s, pos) orelse return null;
            return ss.slice();
        }
        if (c == '\\') {
            has_esc = true;
            pos.* += 1;
        }
    }
    return null;
}

fn jsonParseValue(s: []const u8, pos: *usize, depth: usize) u64 {
    if (depth >= 64) return Value.undefinedVal().bits();
    jsonSkipWs(s, pos);
    if (pos.* >= s.len) return Value.undefinedVal().bits();
    switch (s[pos.*]) {
        '"' => {
            const ss = jsonParseStringRaw(s, pos) orelse return Value.undefinedVal().bits();
            return Value.fromStringPtr(ss).bits();
        },
        '{' => {
            pos.* += 1;
            const raw_ptr = __home_rt_obj_alloc_simple(0) orelse return Value.undefinedVal().bits();
            const obj: *cs.AotObjectHeader = @ptrCast(@alignCast(raw_ptr));
            const nalloc = nurseryAllocator();
            const ov = cs.OverflowMap.create(nalloc) catch return Value.undefinedVal().bits();
            ov.entries.ensureTotalCapacity(nalloc, 8) catch {};
            obj.overflow = ov;
            obj.flags |= cs.ObjectFlags.has_overflow;
            jsonSkipWs(s, pos);
            if (pos.* < s.len and s[pos.*] == '}') {
                pos.* += 1;
                return Value.fromObjectPtr(obj).bits();
            }
            while (pos.* < s.len) {
                jsonSkipWs(s, pos);
                const kslice = jsonParseKeySlice(s, pos) orelse break;
                jsonSkipWs(s, pos);
                if (pos.* >= s.len or s[pos.*] != ':') break;
                pos.* += 1;
                const vbits = jsonParseValue(s, pos, depth + 1);
                var updated = false;
                if (ov.entries.items.len <= 8) {
                    for (ov.entries.items) |*e| {
                        if (std.mem.eql(u8, e.key, kslice)) {
                            e.value = Value.fromBits(vbits);
                            updated = true;
                            break;
                        }
                    }
                    if (!updated) {
                        ov.entries.append(nalloc, .{ .key = @constCast(kslice), .value = Value.fromBits(vbits) }) catch {};
                    }
                } else {
                    ov.put(kslice, Value.fromBits(vbits)) catch {};
                }
                jsonSkipWs(s, pos);
                if (pos.* < s.len and s[pos.*] == ',') {
                    pos.* += 1;
                    continue;
                }
                if (pos.* < s.len and s[pos.*] == '}') {
                    pos.* += 1;
                    break;
                }
                break;
            }
            return Value.fromObjectPtr(obj).bits();
        },
        '[' => {
            pos.* += 1;
            const arr = __home_rt_packed_arr_new(4) orelse return Value.undefinedVal().bits();
            jsonSkipWs(s, pos);
            if (pos.* < s.len and s[pos.*] == ']') {
                pos.* += 1;
                return Value.fromArrayPtr(arr).bits();
            }
            while (pos.* < s.len) {
                const vbits = jsonParseValue(s, pos, depth + 1);
                _ = __home_rt_packed_arr_push(arr, @bitCast(vbits));
                jsonSkipWs(s, pos);
                if (pos.* < s.len and s[pos.*] == ',') {
                    pos.* += 1;
                    continue;
                }
                if (pos.* < s.len and s[pos.*] == ']') {
                    pos.* += 1;
                    break;
                }
                break;
            }
            return Value.fromArrayPtr(arr).bits();
        },
        't' => {
            if (pos.* + 4 <= s.len and std.mem.eql(u8, s[pos.* .. pos.* + 4], "true")) {
                pos.* += 4;
                return Value.fromBool(true).bits();
            }
            return Value.undefinedVal().bits();
        },
        'f' => {
            if (pos.* + 5 <= s.len and std.mem.eql(u8, s[pos.* .. pos.* + 5], "false")) {
                pos.* += 5;
                return Value.fromBool(false).bits();
            }
            return Value.undefinedVal().bits();
        },
        'n' => {
            if (pos.* + 4 <= s.len and std.mem.eql(u8, s[pos.* .. pos.* + 4], "null")) {
                pos.* += 4;
                return Value.nullVal().bits();
            }
            return Value.undefinedVal().bits();
        },
        '-', '0'...'9' => {
            const start = pos.*;
            const neg = s[pos.*] == '-';
            if (neg) pos.* += 1;
            var ival: u64 = 0;
            var digits: usize = 0;
            while (pos.* < s.len and s[pos.*] >= '0' and s[pos.*] <= '9') : (pos.* += 1) {
                ival = ival *% 10 +% (s[pos.*] - '0');
                digits += 1;
            }
            if (digits > 0 and digits <= 15 and (pos.* >= s.len or (s[pos.*] != '.' and s[pos.*] != 'e' and s[pos.*] != 'E'))) {
                const fv: f64 = if (neg) -@as(f64, @floatFromInt(ival)) else @as(f64, @floatFromInt(ival));
                return Value.fromNumber(fv).bits();
            }
            while (pos.* < s.len and (std.ascii.isDigit(s[pos.*]) or s[pos.*] == '.' or s[pos.*] == 'e' or s[pos.*] == 'E' or s[pos.*] == '+' or s[pos.*] == '-')) : (pos.* += 1) {
                if ((s[pos.*] == '+' or s[pos.*] == '-') and pos.* > start and s[pos.* - 1] != 'e' and s[pos.* - 1] != 'E') break;
            }
            const fv = std.fmt.parseFloat(f64, s[start..pos.*]) catch std.math.nan(f64);
            return Value.fromNumber(fv).bits();
        },
        else => return Value.undefinedVal().bits(),
    }
}

pub export fn __home_rt_json_parse_any(s_opt: ?*const SimpleStr) callconv(.c) u64 {
    const s = if (s_opt) |p| p.slice() else return Value.undefinedVal().bits();
    var pos: usize = 0;
    return jsonParseValue(s, &pos, 0);
}

pub fn appendJsonEscaped(out: *std.ArrayListUnmanaged(u8), s: []const u8) void {
    out.ensureUnusedCapacity(std.heap.c_allocator, s.len + 2) catch return;
    out.appendAssumeCapacity('"');
    var chunk_start: usize = 0;
    for (s, 0..) |c, i| {
        if (c == '"' or c == '\\' or c < 0x20) {
            if (i > chunk_start) {
                out.appendSlice(std.heap.c_allocator, s[chunk_start..i]) catch return;
            }
            switch (c) {
                '"' => out.appendSlice(std.heap.c_allocator, "\\\"") catch return,
                '\\' => out.appendSlice(std.heap.c_allocator, "\\\\") catch return,
                '\n' => out.appendSlice(std.heap.c_allocator, "\\n") catch return,
                '\r' => out.appendSlice(std.heap.c_allocator, "\\r") catch return,
                '\t' => out.appendSlice(std.heap.c_allocator, "\\t") catch return,
                0x08 => out.appendSlice(std.heap.c_allocator, "\\b") catch return,
                0x0C => out.appendSlice(std.heap.c_allocator, "\\f") catch return,
                else => {
                    const hex = "0123456789abcdef";
                    out.appendSlice(std.heap.c_allocator, &[_]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xF] }) catch return;
                },
            }
            chunk_start = i + 1;
        }
    }
    if (chunk_start < s.len) {
        out.appendSlice(std.heap.c_allocator, s[chunk_start..]) catch return;
    }
    out.append(std.heap.c_allocator, '"') catch return;
}

pub fn appendJsonAotObj(out: *std.ArrayListUnmanaged(u8), obj: *const cs.AotObjectHeader, depth: usize) void {
    if (depth >= 32) {
        out.appendSlice(std.heap.c_allocator, "null") catch {};
        return;
    }
    out.append(std.heap.c_allocator, '{') catch {};
    var first = true;
    const sid: usize = @intCast(obj.gc.word >> 32);
    if (sid != 0 and sid < g_shape_fields.items.len) {
        for (g_shape_fields.items[sid].items) |f| {
            const val = readShapeField(obj, f);
            if (val.tag() == .undefined or val.tag() == .closure) continue;
            if (!first) out.append(std.heap.c_allocator, ',') catch {};
            first = false;
            appendJsonEscaped(out, f.name);
            out.append(std.heap.c_allocator, ':') catch {};
            if (f.kind == .js_array and val.tag() == .array) {
                arrays.json(std.heap.c_allocator, out, val.asPtr(PackedArray), f.elements, depth + 1) catch {};
            } else {
                appendJsonBoxed(out, val.bits(), depth + 1);
            }
        }
    } else if (obj.shape) |sh| {
        for (sh.fieldSlice()) |fd| {
            const val = obj.getProperty(fd.name.slice());
            if (val.tag() == .undefined or val.tag() == .closure) continue;
            if (!first) out.append(std.heap.c_allocator, ',') catch {};
            first = false;
            appendJsonEscaped(out, fd.name.slice());
            out.append(std.heap.c_allocator, ':') catch {};
            appendJsonBoxed(out, val.bits(), depth + 1);
        }
    }
    if (obj.overflow) |ov| {
        for (ov.entries.items) |entry| {
            if (entry.value.tag() == .undefined or entry.value.tag() == .closure) continue;
            if (!first) out.append(std.heap.c_allocator, ',') catch {};
            first = false;
            appendJsonEscaped(out, entry.key);
            out.append(std.heap.c_allocator, ':') catch {};
            appendJsonBoxed(out, entry.value.bits(), depth + 1);
        }
    }
    out.append(std.heap.c_allocator, '}') catch {};
}

pub fn appendJsonBoxed(out: *std.ArrayListUnmanaged(u8), bits: u64, depth: usize) void {
    if (depth >= 32) {
        out.appendSlice(std.heap.c_allocator, "null") catch {};
        return;
    }
    const v = boxedValue(bits);
    if (v.isNumber()) {
        const fv = v.asNumber();
        if (!std.math.isFinite(fv)) {
            out.appendSlice(std.heap.c_allocator, "null") catch {};
            return;
        }
        if (@trunc(fv) == fv and fv >= -9007199254740992.0 and fv <= 9007199254740992.0) {
            const iv: i64 = @intFromFloat(fv);
            var tmp: [24]u8 = undefined;
            var n: u64 = if (iv < 0) @intCast(-iv) else @intCast(iv);
            var p: usize = tmp.len;
            if (n == 0) {
                p -= 1;
                tmp[p] = '0';
            } else {
                while (n > 0) {
                    p -= 1;
                    tmp[p] = @intCast('0' + (n % 10));
                    n /= 10;
                }
                if (iv < 0) {
                    p -= 1;
                    tmp[p] = '-';
                }
            }
            out.appendSlice(std.heap.c_allocator, tmp[p..]) catch {};
            return;
        }
        var tmp: [64]u8 = undefined;
        const piece = formatF64Into(&tmp, fv, false) orelse "0";
        out.appendSlice(std.heap.c_allocator, piece) catch {};
        return;
    }
    switch (v.tag() orelse .null) {
        .string => appendJsonEscaped(out, if (compiledStr(v)) |ss| ss.slice() else ""),
        .boolean => out.appendSlice(std.heap.c_allocator, if (v.asBool()) "true" else "false") catch {},
        .object => appendJsonAotObj(out, v.asPtr(cs.AotObjectHeader), depth + 1),
        .array => {
            const arr: *const PackedArray = v.asPtr(PackedArray);
            arrays.json(std.heap.c_allocator, out, arr, arr.info.elements(), depth + 1) catch {};
        },
        else => out.appendSlice(std.heap.c_allocator, "null") catch {},
    }
}

var g_json_out_buf: std.ArrayListUnmanaged(u8) = .empty;

/// JSON of a NaN-boxed number, string, boolean, object, array, `null` or `undefined`.
pub export fn __home_rt_json_stringify_boxed(raw: u64) callconv(.c) ?*const SimpleStr {
    const v = boxedValue(raw);
    const bits = v.bits();
    if (v.isNumber()) return __home_rt_json_stringify_f64(v.asNumber());
    return switch (v.tag() orelse .null) {
        .string => __home_rt_json_stringify_str(compiledStr(v)),
        .boolean => __home_rt_nanbox_to_str(bits),
        .object, .array => blk_oa: {
            g_json_out_buf.items.len = 0;
            appendJsonBoxed(&g_json_out_buf, bits, 0);
            break :blk_oa strCopyNursery(g_json_out_buf.items);
        },
        else => &JSON_NULL_STR,
    };
}

pub export fn __home_rt_json_stringify_f64(v: f64) callconv(.c) ?*const SimpleStr {
    if (!std.math.isFinite(v)) return &JSON_NULL_STR;
    return __home_rt_f64_to_str(v);
}

pub export fn __home_rt_json_stringify_arr(arr_opt: ?*const PackedArray, elem_kind: i64) callconv(.c) ?*SimpleStr {
    const arr = arr_opt orelse return __home_rt_str_from_lit("[]", 2);
    const elements: arrays.ElementKind = .fromCode(elem_kind);
    if (!elements.isFlat()) {
        var text: std.ArrayListUnmanaged(u8) = .empty;
        defer text.deinit(std.heap.c_allocator);
        arrays.json(std.heap.c_allocator, &text, arr, elements, 0) catch return null;
        return strCopyNursery(text.items);
    }
    const n: usize = @intCast(arr.len);
    if (n == 0) return __home_rt_str_from_lit("[]", 2);
    const ptr = arr.data orelse return __home_rt_str_from_lit("[]", 2);

    var total: usize = 2 + (n - 1); // '[' + ']' + commas
    var tmp: [64]u8 = undefined;
    for (0..n) |i| {
        if (elem_kind == 2) {
            total += if (arrays.pointer(SimpleStr, ptr[i])) |s| jsonEscapedLen(s.slice()) else "null".len;
        } else if (elem_kind == 1) {
            const fv: f64 = @bitCast(ptr[i]);
            if (!std.math.isFinite(fv)) {
                total += 4;
            } else {
                const piece: []const u8 = formatF64Into(&tmp, fv, false) orelse "0";
                total += piece.len;
            }
        } else {
            const piece: []const u8 = std.fmt.bufPrint(&tmp, "{d}", .{@as(i64, @bitCast(ptr[i]))}) catch "0";
            total += piece.len;
        }
    }
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + total) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    var off: usize = 0;
    dst[off] = '[';
    off += 1;
    for (0..n) |i| {
        if (i > 0) {
            dst[off] = ',';
            off += 1;
        }
        if (elem_kind == 2) {
            if (arrays.pointer(SimpleStr, ptr[i])) |s| {
                off += writeJsonEscaped(dst + off, s.slice());
            } else {
                @memcpy(dst[off..][0..4], "null");
                off += 4;
            }
        } else if (elem_kind == 1) {
            const fv: f64 = @bitCast(ptr[i]);
            const piece: []const u8 = if (!std.math.isFinite(fv)) "null" else (formatF64Into(&tmp, fv, false) orelse "0");
            @memcpy(dst[off .. off + piece.len], piece);
            off += piece.len;
        } else {
            const piece = std.fmt.bufPrint(&tmp, "{d}", .{@as(i64, @bitCast(ptr[i]))}) catch "0";
            @memcpy(dst[off .. off + piece.len], piece);
            off += piece.len;
        }
    }
    dst[off] = ']';
    off += 1;
    out.* = .{ .ptr = dst, .len = off };
    return out;
}

/// ECMAScript `Math.round(x)`: ties round toward +Infinity (`floor(x + 0.5)` for non-edge floats).
pub export fn __home_rt_math_round(x: f64) callconv(.c) f64 {
    if (!std.math.isFinite(x) or x == 0.0) return x;
    if (x >= -0.5 and x < 0.0) return -0.0;
    if (x == 0.49999999999999994) return 0.0; // largest f64 < 0.5 avoids +0.5 rounding up to 1.0
    if (@abs(x) >= 4503599627370496.0) return x; // already exact integer (2^52)
    return @floor(x + 0.5);
}

// ============================================================================
// Linear-Time Thompson NFA RegExp Runtime (`__home_rt_regex_test`)
// Executes `.rodata` bytecode precompiled by `const_pool.zig` with zero heap
// allocation and guaranteed O(N * M) time (immune to ReDoS backtracking).
// ============================================================================

const RxOp = struct {
    const LIT: u8 = 0x01;
    const ANY: u8 = 0x02;
    const DIGIT: u8 = 0x03;
    const WORD: u8 = 0x04;
    const SPACE: u8 = 0x05;
    const CLASS: u8 = 0x06;
    const BOL: u8 = 0x07;
    const EOL: u8 = 0x08;
    const WBOUND: u8 = 0x09;
    const JMP: u8 = 0x0A;
    const SPLIT: u8 = 0x0B;
    const NDIGIT: u8 = 0x13;
    const NWORD: u8 = 0x14;
    const NSPACE: u8 = 0x15;
    const NWBOUND: u8 = 0x19;
    const MATCH: u8 = 0xFF;
};

fn rxCharEq(a: u8, b: u8, icase: bool) bool {
    if (!icase) return a == b;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

fn rxIsWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn rxIsSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C;
}

fn rxClassMatches(bc: []const u8, pc: usize, ch: u8, icase: bool) struct { matched: bool, next_pc: usize } {
    if (pc + 2 >= bc.len) return .{ .matched = false, .next_pc = bc.len };
    const negated = bc[pc + 1] != 0;
    const cnt: usize = bc[pc + 2];
    const end_pc = @min(pc + 3 + cnt * 2, bc.len);
    const ch_lo = if (icase) std.ascii.toLower(ch) else ch;
    const ch_hi = if (icase) std.ascii.toUpper(ch) else ch;
    var hit = false;
    var off = pc + 3;
    while (off + 1 < end_pc) : (off += 2) {
        const lo = bc[off];
        const hi = bc[off + 1];
        if ((ch >= lo and ch <= hi) or (icase and ((ch_lo >= lo and ch_lo <= hi) or (ch_hi >= lo and ch_hi <= hi)))) {
            hit = true;
            break;
        }
    }
    return .{ .matched = if (negated) !hit else hit, .next_pc = end_pc };
}

fn rxAddState(
    bc: []const u8,
    input: []const u8,
    pos: usize,
    multiline: bool,
    list: []u16,
    len: *usize,
    gen: []u16,
    cur_gen: u16,
    start_pc: usize,
) bool {
    var stack: [256]usize = undefined;
    var sp: usize = 0;
    var matched_any = false;
    stack[0] = start_pc;
    sp = 1;

    while (sp > 0) {
        sp -= 1;
        const pc = stack[sp];
        if (pc >= bc.len or pc >= gen.len) continue;
        if (gen[pc] == cur_gen) continue;
        gen[pc] = cur_gen;

        const op = bc[pc];
        switch (op) {
            // Do NOT return early on MATCH: keep draining the epsilon closure so
            // greedy quantifiers and alternations (e.g. `/a|ab/`, `/a+/`) retain all
            // continuing states and find the longest match.
            RxOp.MATCH => matched_any = true,
            RxOp.JMP => {
                if (pc + 3 <= bc.len) {
                    const rel = std.mem.readInt(i16, bc[pc + 1 ..][0..2], .little);
                    const tgt: isize = @as(isize, @intCast(pc + 3)) + rel;
                    if (tgt >= 0 and sp < stack.len) {
                        stack[sp] = @intCast(tgt);
                        sp += 1;
                    }
                }
            },
            RxOp.SPLIT => {
                if (pc + 3 <= bc.len) {
                    const rel = std.mem.readInt(i16, bc[pc + 1 ..][0..2], .little);
                    const alt: isize = @as(isize, @intCast(pc + 3)) + rel;
                    if (alt >= 0 and sp < stack.len) {
                        stack[sp] = @intCast(alt);
                        sp += 1;
                    }
                    if (sp < stack.len) {
                        stack[sp] = pc + 3;
                        sp += 1;
                    }
                }
            },
            RxOp.BOL => {
                const ok = (pos == 0) or (multiline and pos > 0 and input[pos - 1] == '\n');
                if (ok and sp < stack.len) {
                    stack[sp] = pc + 1;
                    sp += 1;
                }
            },
            RxOp.EOL => {
                const ok = (pos == input.len) or (multiline and pos < input.len and input[pos] == '\n');
                if (ok and sp < stack.len) {
                    stack[sp] = pc + 1;
                    sp += 1;
                }
            },
            RxOp.WBOUND, RxOp.NWBOUND => {
                const prev_w = pos > 0 and rxIsWord(input[pos - 1]);
                const cur_w = pos < input.len and rxIsWord(input[pos]);
                const is_b = prev_w != cur_w;
                if ((if (op == RxOp.WBOUND) is_b else !is_b) and sp < stack.len) {
                    stack[sp] = pc + 1;
                    sp += 1;
                }
            },
            else => {
                if (len.* < list.len) {
                    list[len.*] = @intCast(pc);
                    len.* += 1;
                }
            },
        }
    }
    return matched_any;
}

/// `flags_bits`: bit 0 = ignoreCase, bit 1 = multiline, bit 2 = dotAll.
pub export fn __home_rt_regex_test(bc_opt: ?*const SimpleStr, flags_bits: i64, anchored_zero: i64, input_opt: ?*const SimpleStr) callconv(.c) i64 {
    const bc = (bc_opt orelse return 0).slice();
    const MAX_STATES = 1024;
    if (bc.len == 0 or bc.len > MAX_STATES) return 0;

    const input = if (input_opt) |p| p.slice() else "";
    const icase = (flags_bits & 1) != 0;
    const multiline = (flags_bits & 2) != 0;
    const dot_all = (flags_bits & 4) != 0;
    const anchored = anchored_zero != 0;

    var cur_list: [MAX_STATES]u16 = undefined;
    var nxt_list: [MAX_STATES]u16 = undefined;
    var gen: [MAX_STATES]u16 = @splat(0);
    var cur_gen: u16 = 1;
    var cur_len: usize = 0;

    if (rxAddState(bc, input, 0, multiline, &cur_list, &cur_len, gen[0..bc.len], cur_gen, 0)) return 1;

    for (0..input.len) |pos| {
        const ch = input[pos];
        cur_gen +%= 1;
        if (cur_gen == 0) {
            @memset(gen[0..bc.len], 0);
            cur_gen = 1;
        }
        var nxt_len: usize = 0;

        for (cur_list[0..cur_len]) |pc_u16| {
            const pc: usize = pc_u16;
            const op = bc[pc];
            var matched = false;
            var next_pc: usize = pc + 1;
            switch (op) {
                RxOp.LIT => {
                    if (pc + 1 < bc.len) {
                        matched = rxCharEq(ch, bc[pc + 1], icase);
                        next_pc = pc + 2;
                    }
                },
                RxOp.ANY => matched = dot_all or (ch != '\n' and ch != '\r'),
                RxOp.DIGIT => matched = std.ascii.isDigit(ch),
                RxOp.NDIGIT => matched = !std.ascii.isDigit(ch),
                RxOp.WORD => matched = rxIsWord(ch),
                RxOp.NWORD => matched = !rxIsWord(ch),
                RxOp.SPACE => matched = rxIsSpace(ch),
                RxOp.NSPACE => matched = !rxIsSpace(ch),
                RxOp.CLASS => {
                    const r = rxClassMatches(bc, pc, ch, icase);
                    matched = r.matched;
                    next_pc = r.next_pc;
                },
                else => {},
            }
            if (matched) {
                if (rxAddState(bc, input, pos + 1, multiline, &nxt_list, &nxt_len, gen[0..bc.len], cur_gen, next_pc)) {
                    return 1;
                }
            }
        }
        if (!anchored) {
            if (rxAddState(bc, input, pos + 1, multiline, &nxt_list, &nxt_len, gen[0..bc.len], cur_gen, 0)) {
                return 1;
            }
        }
        @memcpy(cur_list[0..nxt_len], nxt_list[0..nxt_len]);
        cur_len = nxt_len;
        if (cur_len == 0 and anchored) return 0;
    }
    return 0;
}

var g_rx_gen: [1024]u16 = @splat(0);
var g_rx_cur_gen: u16 = 0;

/// Anchored Thompson NFA match starting at `start_pos`: returns greedy longest match end offset or `null`.
/// Reuses a thread-local generation counter so repeated scans avoid zero-memset per starting byte!
fn rxMatchAt(bc: []const u8, input: []const u8, start_pos: usize, icase: bool, multiline: bool, dot_all: bool) ?usize {
    const MAX_STATES = 1024;
    if (bc.len == 0 or bc.len > MAX_STATES) return null;

    var cur_list: [MAX_STATES]u16 = undefined;
    var nxt_list: [MAX_STATES]u16 = undefined;
    const gen = g_rx_gen[0..bc.len];
    g_rx_cur_gen +%= 1;
    if (g_rx_cur_gen == 0) {
        @memset(&g_rx_gen, 0);
        g_rx_cur_gen = 1;
    }
    var cur_gen: u16 = g_rx_cur_gen;
    var cur_len: usize = 0;
    var best_end: ?usize = null;

    if (rxAddState(bc, input, start_pos, multiline, &cur_list, &cur_len, gen, cur_gen, 0)) {
        best_end = start_pos;
    }

    var pos = start_pos;
    while (pos < input.len and cur_len > 0) : (pos += 1) {
        const ch = input[pos];
        cur_gen +%= 1;
        if (cur_gen == 0) {
            @memset(&g_rx_gen, 0);
            cur_gen = 1;
        }
        g_rx_cur_gen = cur_gen;
        var nxt_len: usize = 0;
        var hit = false;
        for (cur_list[0..cur_len]) |pc_u16| {
            const pc: usize = pc_u16;
            const op = bc[pc];
            var matched = false;
            var next_pc: usize = pc + 1;
            switch (op) {
                RxOp.LIT => {
                    if (pc + 1 < bc.len) {
                        matched = rxCharEq(ch, bc[pc + 1], icase);
                        next_pc = pc + 2;
                    }
                },
                RxOp.ANY => matched = dot_all or (ch != '\n' and ch != '\r'),
                RxOp.DIGIT => matched = std.ascii.isDigit(ch),
                RxOp.NDIGIT => matched = !std.ascii.isDigit(ch),
                RxOp.WORD => matched = rxIsWord(ch),
                RxOp.NWORD => matched = !rxIsWord(ch),
                RxOp.SPACE => matched = rxIsSpace(ch),
                RxOp.NSPACE => matched = !rxIsSpace(ch),
                RxOp.CLASS => {
                    const r = rxClassMatches(bc, pc, ch, icase);
                    matched = r.matched;
                    next_pc = r.next_pc;
                },
                else => {},
            }
            if (matched) {
                if (rxAddState(bc, input, pos + 1, multiline, &nxt_list, &nxt_len, gen[0..bc.len], cur_gen, next_pc)) {
                    hit = true;
                }
            }
        }
        if (hit) best_end = pos + 1;
        @memcpy(cur_list[0..nxt_len], nxt_list[0..nxt_len]);
        cur_len = nxt_len;
    }
    return best_end;
}

/// Compute a conservative 256-bit mask of bytes that can begin a match of `bc`.
/// Returns `null` if the regex can match empty or begins with a zero-width assertion.
fn rxStartMask(bc: []const u8, icase: bool, dot_all: bool) ?[4]u64 {
    if (bc.len == 0 or bc.len > 1024) return null;
    var mask: [4]u64 = @splat(0);
    var visited: [1024]bool = @splat(false);
    var stack: [256]usize = undefined;
    var sp: usize = 0;
    stack[0] = 0;
    sp = 1;
    while (sp > 0) {
        sp -= 1;
        const pc = stack[sp];
        if (pc >= bc.len or visited[pc]) continue;
        visited[pc] = true;
        switch (bc[pc]) {
            RxOp.JMP => {
                if (pc + 2 >= bc.len) return null;
                const off = std.mem.readInt(i16, bc[pc + 1 ..][0..2], .little);
                const tgt: isize = @as(isize, @intCast(pc + 3)) + off;
                if (tgt < 0 or @as(usize, @intCast(tgt)) >= bc.len or sp >= stack.len) return null;
                stack[sp] = @intCast(tgt);
                sp += 1;
            },
            RxOp.SPLIT => {
                if (pc + 2 >= bc.len) return null;
                const off = std.mem.readInt(i16, bc[pc + 1 ..][0..2], .little);
                const tgt: isize = @as(isize, @intCast(pc + 3)) + off;
                if (tgt < 0 or @as(usize, @intCast(tgt)) >= bc.len or sp + 2 > stack.len) return null;
                stack[sp] = pc + 3;
                sp += 1;
                stack[sp] = @intCast(tgt);
                sp += 1;
            },
            RxOp.LIT => {
                if (pc + 1 >= bc.len) return null;
                const b = bc[pc + 1];
                mask[b >> 6] |= @as(u64, 1) << @intCast(b & 63);
                if (icase) {
                    const lo = std.ascii.toLower(b);
                    const up = std.ascii.toUpper(b);
                    mask[lo >> 6] |= @as(u64, 1) << @intCast(lo & 63);
                    mask[up >> 6] |= @as(u64, 1) << @intCast(up & 63);
                }
            },
            RxOp.CLASS => {
                if (pc + 2 >= bc.len) return null;
                const neg = bc[pc + 1] != 0;
                const cnt: usize = bc[pc + 2];
                if (pc + 3 + cnt * 2 > bc.len) return null;
                var cm: [4]u64 = @splat(0);
                var i: usize = 0;
                while (i < cnt) : (i += 1) {
                    const lo = bc[pc + 3 + i * 2];
                    const hi = bc[pc + 3 + i * 2 + 1];
                    var c: u16 = lo;
                    while (c <= hi) : (c += 1) {
                        const b: u8 = @intCast(c);
                        cm[b >> 6] |= @as(u64, 1) << @intCast(b & 63);
                        if (icase) {
                            const lb = std.ascii.toLower(b);
                            const ub = std.ascii.toUpper(b);
                            cm[lb >> 6] |= @as(u64, 1) << @intCast(lb & 63);
                            cm[ub >> 6] |= @as(u64, 1) << @intCast(ub & 63);
                        }
                    }
                }
                if (neg) {
                    for (0..4) |w| mask[w] |= ~cm[w];
                } else {
                    for (0..4) |w| mask[w] |= cm[w];
                }
            },
            RxOp.ANY => {
                if (dot_all) return null;
                for (0..4) |w| mask[w] = ~@as(u64, 0);
                mask['\n' >> 6] &= ~(@as(u64, 1) << @intCast('\n' & 63));
                mask['\r' >> 6] &= ~(@as(u64, 1) << @intCast('\r' & 63));
            },
            RxOp.DIGIT => {
                var c: u8 = '0';
                while (c <= '9') : (c += 1) mask[c >> 6] |= @as(u64, 1) << @intCast(c & 63);
            },
            else => return null,
        }
    }
    if ((mask[0] & mask[1] & mask[2] & mask[3]) == ~@as(u64, 0)) return null;
    return mask;
}

inline fn rxMaskHas(mask: [4]u64, b: u8) bool {
    return (mask[b >> 6] & (@as(u64, 1) << @intCast(b & 63))) != 0;
}

pub export fn __home_rt_regex_search(bc_opt: ?*const SimpleStr, flags_bits: i64, anchored_zero: i64, input_opt: ?*const SimpleStr) callconv(.c) i64 {
    const bc = (bc_opt orelse return -1).slice();
    const input = if (input_opt) |p| p.slice() else "";
    const icase = (flags_bits & 1) != 0;
    const multiline = (flags_bits & 2) != 0;
    const dot_all = (flags_bits & 4) != 0;
    const limit: usize = if (anchored_zero != 0) 0 else input.len;
    const start_mask = if (anchored_zero == 0) rxStartMask(bc, icase, dot_all) else null;
    var s: usize = 0;
    while (s <= limit) : (s += 1) {
        if (start_mask) |s_mask| {
            if (s == input.len or !rxMaskHas(s_mask, input[s])) continue;
        }
        if (rxMatchAt(bc, input, s, icase, multiline, dot_all) != null) return @intCast(s);
    }
    return -1;
}

const RxLinBranch = struct {
    ops: [32]u16 = undefined,
    len: u8 = 0,
    m0: [4]u64 = @splat(0),
    m1: [4]u64 = @splat(0),
};

const RxLinPlan = struct {
    branches: [16]RxLinBranch = undefined,
    count: u8 = 0,
    min_len: usize = 0,
    all_m0: [4]u64 = @splat(0),
    all_m1: [4]u64 = @splat(0),
    has_m1: bool = false,
};

fn rxOpMask(bc: []const u8, pc: usize, icase: bool) ?[4]u64 {
    var m: [4]u64 = @splat(0);
    switch (bc[pc]) {
        RxOp.LIT => {
            if (pc + 1 >= bc.len) return null;
            const b = bc[pc + 1];
            m[b >> 6] |= @as(u64, 1) << @intCast(b & 63);
            if (icase) {
                const lo = std.ascii.toLower(b);
                const up = std.ascii.toUpper(b);
                m[lo >> 6] |= @as(u64, 1) << @intCast(lo & 63);
                m[up >> 6] |= @as(u64, 1) << @intCast(up & 63);
            }
            return m;
        },
        RxOp.CLASS => {
            if (pc + 2 >= bc.len) return null;
            const neg = bc[pc + 1] != 0;
            const cnt: usize = bc[pc + 2];
            if (pc + 3 + cnt * 2 > bc.len) return null;
            var i: usize = 0;
            while (i < cnt) : (i += 1) {
                const lo = bc[pc + 3 + i * 2];
                const hi = bc[pc + 3 + i * 2 + 1];
                var c: u16 = lo;
                while (c <= hi) : (c += 1) {
                    const b: u8 = @intCast(c);
                    m[b >> 6] |= @as(u64, 1) << @intCast(b & 63);
                    if (icase) {
                        const lb = std.ascii.toLower(b);
                        const ub = std.ascii.toUpper(b);
                        m[lb >> 6] |= @as(u64, 1) << @intCast(lb & 63);
                        m[ub >> 6] |= @as(u64, 1) << @intCast(ub & 63);
                    }
                }
            }
            if (neg) {
                for (0..4) |w| m[w] = ~m[w];
            }
            return m;
        },
        else => return null,
    }
}

fn rxTryLinearPlan(bc: []const u8, icase: bool) ?RxLinPlan {
    if (bc.len == 0 or bc.len > 1024) return null;
    var plan = RxLinPlan{};
    var starts: [16]usize = undefined;
    var start_cnt: usize = 0;
    var work: [32]usize = undefined;
    var wp: usize = 0;
    work[0] = 0;
    wp = 1;
    while (wp > 0) {
        wp -= 1;
        const pc = work[wp];
        if (pc >= bc.len) return null;
        if (bc[pc] == RxOp.SPLIT) {
            if (pc + 2 >= bc.len) return null;
            const off = std.mem.readInt(i16, bc[pc + 1 ..][0..2], .little);
            if (off < 0) return null;
            const tgt: usize = @intCast(@as(isize, @intCast(pc + 3)) + off);
            if (tgt >= bc.len or wp + 2 > work.len) return null;
            work[wp] = tgt;
            wp += 1;
            work[wp] = pc + 3;
            wp += 1;
        } else {
            if (start_cnt >= starts.len) return null;
            starts[start_cnt] = pc;
            start_cnt += 1;
        }
    }
    if (start_cnt == 0) return null;
    plan.min_len = 64;
    plan.has_m1 = true;
    for (starts[0..start_cnt]) |st| {
        var br = RxLinBranch{};
        var pc = st;
        var steps: usize = 0;
        while (true) {
            if (pc >= bc.len or steps > 64) return null;
            steps += 1;
            switch (bc[pc]) {
                RxOp.MATCH => break,
                RxOp.JMP => {
                    if (pc + 2 >= bc.len) return null;
                    const off = std.mem.readInt(i16, bc[pc + 1 ..][0..2], .little);
                    if (off < 0) return null;
                    pc = @intCast(@as(isize, @intCast(pc + 3)) + off);
                },
                RxOp.LIT => {
                    if (pc + 1 >= bc.len or br.len >= 32) return null;
                    br.ops[br.len] = @intCast(pc);
                    br.len += 1;
                    pc += 2;
                },
                RxOp.CLASS => {
                    if (pc + 2 >= bc.len or br.len >= 32) return null;
                    const cnt: usize = bc[pc + 2];
                    if (pc + 3 + cnt * 2 > bc.len) return null;
                    br.ops[br.len] = @intCast(pc);
                    br.len += 1;
                    pc += 3 + cnt * 2;
                },
                else => return null,
            }
        }
        if (br.len == 0) return null;
        br.m0 = rxOpMask(bc, br.ops[0], icase) orelse return null;
        for (0..4) |w| plan.all_m0[w] |= br.m0[w];
        if (br.len >= 2) {
            br.m1 = rxOpMask(bc, br.ops[1], icase) orelse return null;
            for (0..4) |w| plan.all_m1[w] |= br.m1[w];
        } else {
            plan.has_m1 = false;
        }
        if (br.len < plan.min_len) plan.min_len = br.len;
        plan.branches[plan.count] = br;
        plan.count += 1;
    }
    return plan;
}

inline fn rxMatchLinearAt(bc: []const u8, plan: *const RxLinPlan, input: []const u8, pos: usize, icase: bool) ?usize {
    const b0 = input[pos];
    for (plan.branches[0..plan.count]) |*br| {
        const blen: usize = br.len;
        if (pos + blen > input.len) continue;
        if (!rxMaskHas(br.m0, b0)) continue;
        if (blen >= 2 and !rxMaskHas(br.m1, input[pos + 1])) continue;
        var ok = true;
        var k: usize = 2;
        while (k < blen) : (k += 1) {
            const pc: usize = br.ops[k];
            const ch = input[pos + k];
            if (bc[pc] == RxOp.LIT) {
                if (!rxCharEq(ch, bc[pc + 1], icase)) {
                    ok = false;
                    break;
                }
            } else {
                if (!rxClassMatches(bc, pc, ch, icase).matched) {
                    ok = false;
                    break;
                }
            }
        }
        if (ok) return pos + blen;
    }
    return null;
}

pub export fn __home_rt_regex_replace(
    bc_opt: ?*const SimpleStr,
    flags_bits: i64,
    anchored_zero: i64,
    input_opt: ?*const SimpleStr,
    rep_opt: ?*const SimpleStr,
    replace_all: i64,
) callconv(.c) ?*SimpleStr {
    const bc = (bc_opt orelse return @constCast(input_opt)).slice();
    const input = if (input_opt) |p| p.slice() else "";
    const rep = if (rep_opt) |p| p.slice() else "";
    const icase = (flags_bits & 1) != 0;
    const multiline = (flags_bits & 2) != 0;
    const dot_all = (flags_bits & 4) != 0;
    const do_all = (replace_all != 0);

    // Dynamic match-span collection (no 128-match truncation limit!).
    const Span = struct { s: usize, e: usize };
    var spans: std.ArrayListUnmanaged(Span) = .empty;
    defer spans.deinit(std.heap.c_allocator);
    const limit: usize = if (anchored_zero != 0) 0 else input.len;
    if (anchored_zero == 0) {
        if (rxTryLinearPlan(bc, icase)) |lin| {
            var pos: usize = 0;
            const end_lim = if (input.len >= lin.min_len) input.len - lin.min_len + 1 else 0;
            if (lin.has_m1) {
                while (pos < end_lim) {
                    if (!rxMaskHas(lin.all_m0, input[pos]) or !rxMaskHas(lin.all_m1, input[pos + 1])) {
                        pos += 1;
                        continue;
                    }
                    if (rxMatchLinearAt(bc, &lin, input, pos, icase)) |end_p| {
                        spans.append(std.heap.c_allocator, .{ .s = pos, .e = end_p }) catch break;
                        if (!do_all) break;
                        pos = end_p;
                    } else {
                        pos += 1;
                    }
                }
            } else {
                while (pos < end_lim) {
                    if (!rxMaskHas(lin.all_m0, input[pos])) {
                        pos += 1;
                        continue;
                    }
                    if (rxMatchLinearAt(bc, &lin, input, pos, icase)) |end_p| {
                        spans.append(std.heap.c_allocator, .{ .s = pos, .e = end_p }) catch break;
                        if (!do_all) break;
                        pos = end_p;
                    } else {
                        pos += 1;
                    }
                }
            }
            if (spans.items.len == 0) {
                if (input_opt) |p| return @constCast(p);
                return __home_rt_str_from_lit("", 0);
            }
            var total_l: usize = 0;
            var prev_l: usize = 0;
            for (spans.items) |sp| {
                total_l = std.math.add(usize, total_l, (sp.s - prev_l) + rep.len) catch return null;
                prev_l = sp.e;
            }
            total_l = std.math.add(usize, total_l, input.len - prev_l) catch return null;
            const mem_l = g_nursery.allocUninit(@sizeOf(SimpleStr) + total_l) orelse return null;
            const out_l: *SimpleStr = @ptrCast(mem_l);
            const dst_l: [*]u8 = @as([*]u8, @ptrCast(mem_l)) + @sizeOf(SimpleStr);
            var off_l: usize = 0;
            prev_l = 0;
            for (spans.items) |sp| {
                const pre_len = sp.s - prev_l;
                if (pre_len > 0) {
                    @memcpy(dst_l[off_l .. off_l + pre_len], input[prev_l..sp.s]);
                    off_l += pre_len;
                }
                if (rep.len > 0) {
                    @memcpy(dst_l[off_l .. off_l + rep.len], rep);
                    off_l += rep.len;
                }
                prev_l = sp.e;
            }
            const tail_l = input.len - prev_l;
            if (tail_l > 0) @memcpy(dst_l[off_l .. off_l + tail_l], input[prev_l..]);
            out_l.* = .{ .ptr = dst_l, .len = total_l };
            return out_l;
        }
    }
    const start_mask = if (anchored_zero == 0) rxStartMask(bc, icase, dot_all) else null;
    var pos: usize = 0;
    while (pos <= limit) {
        if (start_mask) |s_mask| {
            while (pos < input.len and !rxMaskHas(s_mask, input[pos])) : (pos += 1) {}
            if (pos >= input.len) break;
        }
        if (rxMatchAt(bc, input, pos, icase, multiline, dot_all)) |end_p| {
            spans.append(std.heap.c_allocator, .{ .s = pos, .e = end_p }) catch break;
            if (!do_all) break;
            pos = if (end_p > pos) end_p else pos + 1;
        } else {
            pos += 1;
        }
    }
    if (spans.items.len == 0) {
        if (input_opt) |p| return @constCast(p);
        return __home_rt_str_from_lit("", 0);
    }
    var total: usize = 0;
    var prev: usize = 0;
    for (spans.items) |sp| {
        total = std.math.add(usize, total, (sp.s - prev) + rep.len) catch return null;
        prev = sp.e;
    }
    total = std.math.add(usize, total, input.len - prev) catch return null;

    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + total) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    var off: usize = 0;
    prev = 0;
    for (spans.items) |sp| {
        const pre_len = sp.s - prev;
        if (pre_len > 0) {
            @memcpy(dst[off .. off + pre_len], input[prev..sp.s]);
            off += pre_len;
        }
        if (rep.len > 0) {
            @memcpy(dst[off .. off + rep.len], rep);
            off += rep.len;
        }
        prev = sp.e;
    }
    const tail = input.len - prev;
    if (tail > 0) {
        @memcpy(dst[off .. off + tail], input[prev..]);
        off += tail;
    }
    out.* = .{ .ptr = dst, .len = off };
    return out;
}

var g_regex_last_index_inline: [1024]i64 = @splat(0);
var g_regex_last_index_extra: ?std.AutoHashMapUnmanaged(i64, i64) = null;

pub export fn __home_rt_regex_get_last_index(rx_id: i64) callconv(.c) i64 {
    if (rx_id >= 0 and rx_id < @as(i64, g_regex_last_index_inline.len)) {
        return g_regex_last_index_inline[@intCast(rx_id)];
    }
    if (g_regex_last_index_extra) |*m| return m.get(rx_id) orelse 0;
    return 0;
}

pub export fn __home_rt_regex_set_last_index(rx_id: i64, val: i64) callconv(.c) void {
    const clamped: i64 = if (val < 0) 0 else val;
    if (rx_id >= 0 and rx_id < @as(i64, g_regex_last_index_inline.len)) {
        g_regex_last_index_inline[@intCast(rx_id)] = clamped;
        return;
    }
    if (g_regex_last_index_extra == null) g_regex_last_index_extra = .empty;
    g_regex_last_index_extra.?.put(std.heap.c_allocator, rx_id, clamped) catch {};
}

pub export fn __home_rt_regex_exec(
    rx_id: i64,
    bc_opt: ?*const SimpleStr,
    flags_bits: i64,
    anchored_zero: i64,
    input_opt: ?*const SimpleStr,
) callconv(.c) u64 {
    const bc = (bc_opt orelse {
        if ((flags_bits & (8 | 16)) != 0) __home_rt_regex_set_last_index(rx_id, 0);
        return Value.nullVal().bits();
    }).slice();
    const input = if (input_opt) |p| p.slice() else "";
    const icase = (flags_bits & 1) != 0;
    const multiline = (flags_bits & 2) != 0;
    const dot_all = (flags_bits & 4) != 0;
    const is_global = (flags_bits & 8) != 0;
    const is_sticky = (flags_bits & 16) != 0;
    const stateful = is_global or is_sticky;

    var pos: usize = 0;
    if (stateful) {
        const li = __home_rt_regex_get_last_index(rx_id);
        if (li < 0 or @as(usize, @intCast(li)) > input.len) {
            __home_rt_regex_set_last_index(rx_id, 0);
            return Value.nullVal().bits();
        }
        pos = @intCast(li);
    }

    const limit: usize = if (is_sticky)
        pos
    else if (anchored_zero != 0)
        0
    else
        input.len;

    while (pos <= limit) {
        if (rxMatchAt(bc, input, pos, icase, multiline, dot_all)) |end_p| {
            if (stateful) __home_rt_regex_set_last_index(rx_id, @intCast(end_p));
            const out = __home_rt_packed_arr_new(2) orelse return Value.nullVal().bits();
            const slice = input[pos..end_p];
            if (g_nursery.allocUninit(@sizeOf(SimpleStr) + slice.len)) |mem| {
                const s: *SimpleStr = @ptrCast(mem);
                const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
                if (slice.len > 0) @memcpy(dst[0..slice.len], slice);
                s.* = .{ .ptr = dst, .len = slice.len };
                _ = __home_rt_packed_arr_push(out, @intFromPtr(s));
            }
            return Value.fromArrayPtr(out).bits();
        }
        if (is_sticky) break;
        pos += 1;
    }

    if (stateful) __home_rt_regex_set_last_index(rx_id, 0);
    return Value.nullVal().bits();
}

pub export fn __home_rt_regex_match(
    bc_opt: ?*const SimpleStr,
    flags_bits: i64,
    anchored_zero: i64,
    input_opt: ?*const SimpleStr,
    global_flag: i64,
) callconv(.c) ?*PackedArray {
    const out = __home_rt_packed_arr_new(4) orelse return null;
    const bc = (bc_opt orelse return out).slice();
    const input = if (input_opt) |p| p.slice() else "";
    const icase = (flags_bits & 1) != 0;
    const multiline = (flags_bits & 2) != 0;
    const dot_all = (flags_bits & 4) != 0;
    const do_all = (global_flag != 0);
    const limit: usize = if (anchored_zero != 0) 0 else input.len;
    if (anchored_zero == 0) {
        if (rxTryLinearPlan(bc, icase)) |lin| {
            var pos: usize = 0;
            const end_lim = if (input.len >= lin.min_len) input.len - lin.min_len + 1 else 0;
            if (lin.has_m1) {
                while (pos < end_lim) {
                    if (!rxMaskHas(lin.all_m0, input[pos]) or !rxMaskHas(lin.all_m1, input[pos + 1])) {
                        pos += 1;
                        continue;
                    }
                    if (rxMatchLinearAt(bc, &lin, input, pos, icase)) |end_p| {
                        const slice = input[pos..end_p];
                        if (g_nursery.allocUninit(@sizeOf(SimpleStr) + slice.len)) |mem| {
                            const s: *SimpleStr = @ptrCast(mem);
                            const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
                            if (slice.len > 0) @memcpy(dst[0..slice.len], slice);
                            s.* = .{ .ptr = dst, .len = slice.len };
                            _ = __home_rt_packed_arr_push(out, @intFromPtr(s));
                        }
                        if (!do_all) break;
                        pos = end_p;
                    } else {
                        pos += 1;
                    }
                }
            } else {
                while (pos < end_lim) {
                    if (!rxMaskHas(lin.all_m0, input[pos])) {
                        pos += 1;
                        continue;
                    }
                    if (rxMatchLinearAt(bc, &lin, input, pos, icase)) |end_p| {
                        const slice = input[pos..end_p];
                        if (g_nursery.allocUninit(@sizeOf(SimpleStr) + slice.len)) |mem| {
                            const s: *SimpleStr = @ptrCast(mem);
                            const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
                            if (slice.len > 0) @memcpy(dst[0..slice.len], slice);
                            s.* = .{ .ptr = dst, .len = slice.len };
                            _ = __home_rt_packed_arr_push(out, @intFromPtr(s));
                        }
                        if (!do_all) break;
                        pos = end_p;
                    } else {
                        pos += 1;
                    }
                }
            }
            return out;
        }
    }
    const start_mask = if (anchored_zero == 0) rxStartMask(bc, icase, dot_all) else null;
    var pos: usize = 0;
    while (pos <= limit) {
        if (start_mask) |s_mask| {
            while (pos < input.len and !rxMaskHas(s_mask, input[pos])) : (pos += 1) {}
            if (pos >= input.len) break;
        }
        if (rxMatchAt(bc, input, pos, icase, multiline, dot_all)) |end_p| {
            const slice = input[pos..end_p];
            if (g_nursery.allocUninit(@sizeOf(SimpleStr) + slice.len)) |mem| {
                const s: *SimpleStr = @ptrCast(mem);
                const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
                if (slice.len > 0) @memcpy(dst[0..slice.len], slice);
                s.* = .{ .ptr = dst, .len = slice.len };
                _ = __home_rt_packed_arr_push(out, @intFromPtr(s));
            }
            if (!do_all) break;
            pos = if (end_p > pos) end_p else pos + 1;
        } else {
            pos += 1;
        }
    }
    return out;
}

pub const SimpleRegex = extern struct {
    bc: ?*const SimpleStr,
    flags_bits: i64,
    anchored_zero: i64,
    global_flag: i64,
};

pub export fn __home_rt_regex_new(
    bc: ?*const SimpleStr,
    flags_bits: i64,
    anchored_zero: i64,
    global_flag: i64,
) callconv(.c) ?*SimpleRegex {
    const mem = g_nursery.allocUninit(@sizeOf(SimpleRegex)) orelse return null;
    const rx: *SimpleRegex = @ptrCast(mem);
    rx.* = .{ .bc = bc, .flags_bits = flags_bits, .anchored_zero = anchored_zero, .global_flag = global_flag };
    return rx;
}

pub export fn __home_rt_regex_match_dyn(rx_opt: ?*const SimpleRegex, input_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const rx = rx_opt orelse return __home_rt_packed_arr_new(0);
    return __home_rt_regex_match(rx.bc, rx.flags_bits, rx.anchored_zero, input_opt, rx.global_flag);
}

pub export fn __home_rt_regex_replace_dyn(
    rx_opt: ?*const SimpleRegex,
    input_opt: ?*const SimpleStr,
    rep_opt: ?*const SimpleStr,
    force_all: i64,
) callconv(.c) ?*SimpleStr {
    const rx = rx_opt orelse return @constCast(input_opt);
    return __home_rt_regex_replace(rx.bc, rx.flags_bits, rx.anchored_zero, input_opt, rep_opt, if (force_all != 0) 1 else rx.global_flag);
}

pub export fn __home_rt_regex_search_dyn(rx_opt: ?*const SimpleRegex, input_opt: ?*const SimpleStr) callconv(.c) i64 {
    const rx = rx_opt orelse return -1;
    return __home_rt_regex_search(rx.bc, rx.flags_bits, rx.anchored_zero, input_opt);
}

pub export fn __home_rt_regex_test_dyn(rx_opt: ?*const SimpleRegex, input_opt: ?*const SimpleStr) callconv(.c) i64 {
    const rx = rx_opt orelse return 0;
    return __home_rt_regex_test(rx.bc, rx.flags_bits, rx.anchored_zero, input_opt);
}

pub export fn __home_rt_regex_split(
    bc_opt: ?*const SimpleStr,
    flags_bits: i64,
    input_opt: ?*const SimpleStr,
    max_items: i64,
) callconv(.c) ?*PackedArray {
    const out = __home_rt_packed_arr_new(4) orelse return null;
    const bc = (bc_opt orelse return out).slice();
    const input = if (input_opt) |p| p.slice() else "";
    if (max_items == 0) return out;
    const icase = (flags_bits & 1) != 0;
    const multiline = (flags_bits & 2) != 0;
    const dot_all = (flags_bits & 4) != 0;
    const lim: usize = if (max_items > 0) @intCast(max_items) else std.math.maxInt(usize);
    var prev: usize = 0;
    var pos: usize = 0;
    while (pos <= input.len and out.len < lim) {
        if (rxMatchAt(bc, input, pos, icase, multiline, dot_all)) |end_p| {
            if (end_p == pos and (pos == prev or pos == input.len)) {
                pos += 1;
                continue;
            }
            const seg = input[prev..pos];
            if (__home_rt_str_from_lit(if (seg.len > 0) seg.ptr else "".ptr, seg.len)) |sp| {
                _ = __home_rt_packed_arr_push(out, @intFromPtr(sp));
            }
            prev = end_p;
            pos = if (end_p > pos) end_p else pos + 1;
        } else {
            pos += 1;
        }
    }
    if (out.len < lim) {
        const tail = input[prev..];
        if (__home_rt_str_from_lit(if (tail.len > 0) tail.ptr else "".ptr, tail.len)) |sp| {
            _ = __home_rt_packed_arr_push(out, @intFromPtr(sp));
        }
    }
    return out;
}

/// Runtime-free module-level mutable global slots (fast inline [1024]u64 + dynamic overflow past 1024).
var g_module_globals: [1024]u64 = @splat(0);
var g_module_globals_ext: ?[*]u64 = null;
var g_module_globals_ext_cap: usize = 0;

fn moduleGlobalSlotPtr(slot: i64, create: bool) ?*u64 {
    if (slot < 0) return null;
    const idx: usize = @intCast(slot);
    if (idx < g_module_globals.len) return &g_module_globals[idx];
    const ext_idx = idx - g_module_globals.len;
    if (ext_idx >= g_module_globals_ext_cap) {
        if (!create) return null;
        const needed = ext_idx + 1;
        const new_cap = @max(needed, @max(g_module_globals_ext_cap * 2, 1024));
        const bytes = std.math.mul(usize, new_cap, @sizeOf(u64)) catch return null;
        const raw = std.c.realloc(if (g_module_globals_ext) |p| @ptrCast(p) else null, bytes) orelse return null;
        const ptr: [*]u64 = @ptrCast(@alignCast(raw));
        @memset(ptr[g_module_globals_ext_cap..new_cap], 0);
        g_module_globals_ext = ptr;
        g_module_globals_ext_cap = new_cap;
    }
    return &(g_module_globals_ext.?[ext_idx]);
}

pub export fn __home_rt_global_get(slot: i64) callconv(.c) u64 {
    const p = moduleGlobalSlotPtr(slot, false) orelse return 0;
    return p.*;
}

pub export fn __home_rt_global_set(slot: i64, val: u64) callconv(.c) void {
    const p = moduleGlobalSlotPtr(slot, true) orelse return;
    p.* = val;
}

pub export fn __home_rt_global_get_f64(slot: i64) callconv(.c) f64 {
    const p = moduleGlobalSlotPtr(slot, false) orelse return 0.0;
    return @bitCast(p.*);
}

pub export fn __home_rt_global_set_f64(slot: i64, val: f64) callconv(.c) void {
    const p = moduleGlobalSlotPtr(slot, true) orelse return;
    p.* = @bitCast(val);
}

/// Runtime-free thread-local exceptions, closures, and mutable capture cells.
pub export fn __home_rt_throw_simple(val_bits: u64) callconv(.c) void {
    g_simple_exc_active = true;
    g_simple_exc_bits = val_bits;
}

pub export fn __home_rt_has_exc_simple() callconv(.c) u64 {
    return if (g_simple_exc_active) 1 else 0;
}

pub export fn __home_rt_take_exc_simple() callconv(.c) u64 {
    const bits = g_simple_exc_bits;
    g_simple_exc_active = false;
    g_simple_exc_bits = Value.undefinedVal().bits();
    return bits;
}

pub export fn __home_rt_cell_new_simple(init_bits: u64) callconv(.c) ?*u64 {
    const mem = g_nursery.allocUninit(@sizeOf(u64)) orelse return null;
    const cell: *u64 = @ptrCast(mem);
    cell.* = init_bits;
    return cell;
}

pub export fn __home_rt_math_floor(x: f64) callconv(.c) f64 {
    return @floor(x);
}

pub export fn __home_rt_math_ceil(x: f64) callconv(.c) f64 {
    return @ceil(x);
}

pub export fn __home_rt_math_trunc(x: f64) callconv(.c) f64 {
    return @trunc(x);
}

pub export fn __home_rt_box_i64(v: i64) callconv(.c) u64 {
    return Value.fromI64(v).bits();
}

pub export fn __home_rt_box_f64(v: f64) callconv(.c) u64 {
    return Value.fromNumber(v).bits();
}

pub export fn __home_rt_box_bool(v: u64) callconv(.c) u64 {
    return Value.fromBool(v != 0).bits();
}

pub export fn __home_rt_unbox_i64(bits: u64) callconv(.c) i64 {
    const v = Value.fromBits(bits);
    const num = v.toNumber();
    if (!std.math.isFinite(num)) return 0;
    const clamped = std.math.clamp(num, @as(f64, @floatFromInt(std.math.minInt(i64))), @as(f64, @floatFromInt(std.math.maxInt(i64))));
    return @intFromFloat(clamped);
}

pub export fn __home_rt_unbox_f64(bits: u64) callconv(.c) f64 {
    return Value.fromBits(bits).toNumber();
}

pub export fn __home_rt_unbox_bool(bits: u64) callconv(.c) i64 {
    const v = Value.fromBits(bits);
    if (v.tag() == .string) return @intFromBool((compiledStr(v) orelse return 0).len > 0);
    return @intFromBool(Value.fromBits(bits).toBoolean());
}

pub export fn __home_rt_shape_guard(obj_bits: u64, expected_shape_id: u32) callconv(.c) u64 {
    if (resolveAotObjectPtr(obj_bits)) |hdr| {
        const actual_shape: u32 = @truncate(hdr.gc.word >> 32);
        if (actual_shape == expected_shape_id) return obj_bits;
    }
    __home_rt_throw_simple(Value.undefinedVal().bits());
    return obj_bits;
}

pub export fn __home_rt_gc_safepoint() callconv(.c) void {
    // Poll hook for safepoint stackmaps; triggers collection once AotHeap is active.
}

pub const GeneratorCell = struct {
    state_ptr: *anyopaque,
    resume_fn: *const fn (*AotRuntime, *anyopaque, u64, bool) callconv(.c) void,
    done: bool = false,
};

pub export fn __home_rt_gen_new(
    state_ptr: *anyopaque,
    resume_fn: *const fn (*AotRuntime, *anyopaque, u64, bool) callconv(.c) void,
) callconv(.c) ?*GeneratorCell {
    const mem = g_nursery.alloc(@sizeOf(GeneratorCell)) orelse return null;
    const gen: *GeneratorCell = @ptrCast(mem);
    gen.* = .{ .state_ptr = state_ptr, .resume_fn = resume_fn, .done = false };
    return gen;
}

pub export fn __home_rt_gen_next(gen_opt: ?*GeneratorCell, arg_bits: u64) callconv(.c) u64 {
    const gen = gen_opt orelse return Value.undefinedVal().bits();
    if (gen.done) return Value.undefinedVal().bits();
    const rt = getDefaultRuntime() orelse return Value.undefinedVal().bits();
    gen.resume_fn(rt, gen.state_ptr, arg_bits, false);
    return Value.undefinedVal().bits();
}

pub export fn __home_rt_closure_new_simple(fn_ptr: *const anyopaque, env_ptr: ?*const anyopaque) callconv(.c) ?*SimpleClosure {
    const mem = g_nursery.allocUninit(@sizeOf(SimpleClosure)) orelse return null;
    const clo: *SimpleClosure = @ptrCast(mem);
    clo.* = .{ .fn_ptr = fn_ptr, .env = env_ptr };
    return clo;
}

pub export fn __home_rt_feature_removed(rt: *AotRuntime, feature_id: u32) callconv(.c) u64 {
    const feat: fm.Feature = @enumFromInt(@as(u5, @truncate(feature_id)));
    const msg = fm.RuntimeFeatureMask.formatRemovedError(rt.allocator, feat) catch "ERR_FEATURE_REMOVED";
    defer if (!std.mem.eql(u8, msg, "ERR_FEATURE_REMOVED")) rt.allocator.free(msg);
    const err_val = __home_rt_str_new(rt, msg.ptr, @intCast(msg.len));
    __home_rt_throw(rt, err_val);
    return Value.undefinedVal().bits();
}

pub fn formatValueAlloc(allocator: std.mem.Allocator, v: Value) ![]u8 {
    var ancestors: std.ArrayListUnmanaged(usize) = .empty;
    defer ancestors.deinit(allocator);
    return formatValueAllocDepth(allocator, v, &ancestors);
}

fn formatValueAllocDepth(allocator: std.mem.Allocator, v: Value, ancestors: *std.ArrayListUnmanaged(usize)) ![]u8 {
    if (v.isNumber()) {
        var buf: [64]u8 = undefined;
        const txt = cs.formatJsF64Into(&buf, v.asNumber(), false) orelse "0";
        return allocator.dupe(u8, txt);
    }
    return switch (v.tag() orelse .undefined) {
        .undefined => allocator.dupe(u8, "undefined"),
        .null => allocator.dupe(u8, "null"),
        .boolean => allocator.dupe(u8, if (v.asBool()) "true" else "false"),
        .string => allocator.dupe(u8, (compiledStr(v) orelse return allocator.dupe(u8, "")).slice()),
        .object => v.asPtr(AotObjectHeader).stringifyJson(allocator) catch |err| switch (err) {
            error.CircularReference => allocator.dupe(u8, "[Circular]"),
            else => return err,
        },
        .closure => allocator.dupe(u8, "[Function]"),
        .array => blk: {
            const arr = v.asPtr(sm.ArrayCell);
            const addr = @intFromPtr(arr);
            for (ancestors.items) |a| {
                if (a == addr) break :blk allocator.dupe(u8, "[Circular]");
            }
            try ancestors.append(allocator, addr);
            defer _ = ancestors.pop();
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.append(allocator, '[');
            for (0..arr.len) |i| {
                if (i > 0) try out.appendSlice(allocator, ", ");
                const elem = try formatValueAllocDepth(allocator, arr.data.?[i], ancestors);
                defer allocator.free(elem);
                try out.appendSlice(allocator, elem);
            }
            try out.append(allocator, ']');
            break :blk out.toOwnedSlice(allocator);
        },
    };
}

test "libhome-aot-rt ABI: objects, IC, arrays, strings, operators, exceptions, promises, and feature stubs (#1077)" {
    const testing = std.testing;
    var rt = try AotRuntime.create(testing.allocator, fm.RuntimeFeatureMask.minimal());
    defer rt.destroy();

    var stdout_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    rt.test_stdout = &stdout_buf;

    // 1. Numeric + string concatenation via __home_rt_add
    const sum = __home_rt_add(rt, Value.fromI64(19).bits(), Value.fromI64(23).bits());
    try testing.expectEqual(@as(f64, 42.0), Value.fromBits(sum).asNumber());

    const s_hi = __home_rt_str_new(rt, "hi-", 3);
    const s_cat = __home_rt_add(rt, s_hi, sum);
    try testing.expectEqualStrings("hi-42", Value.fromBits(s_cat).asPtr(StrCell).slice());

    // 2. AotObject + monomorphic PropIcSlot
    const fields = [_]cs.FieldDesc{
        .{ .name = cs.StaticAtom.fromLit("count"), .slot_index = 0, .kind = .i64_val },
    };
    const shape = CompiledShape{
        .shape_id = 1,
        .flags = 1,
        .slot_count = 1,
        .unboxed_bitmap = 1,
        .fields = &fields,
    };
    const obj = __home_rt_alloc_aot_obj(rt, &shape);
    var ic = PropIcSlot{};
    _ = __home_rt_set_prop_ic(rt, obj, "count", 5, Value.fromI64(99).bits(), &ic);
    const got = __home_rt_get_prop_ic(rt, obj, "count", 5, &ic);
    try testing.expectEqual(@as(f64, 99.0), Value.fromBits(got).asNumber());
    try testing.expectEqual(&shape, ic.cached_shape.?);

    // 3. Array push/get + print
    const arr = __home_rt_alloc_array(rt, 2);
    _ = __home_rt_array_push(rt, arr, Value.fromI64(10).bits());
    _ = __home_rt_array_push(rt, arr, Value.fromI64(20).bits());
    try testing.expectEqual(@as(f64, 20.0), Value.fromBits(__home_rt_get_elem(arr, 1)).asNumber());
    __home_rt_print_val(rt, arr);
    try testing.expectEqualStrings("[10, 20]\n", stdout_buf.items);

    // 4. Promise + stackless coroutine resume
    const State = struct { resumed_val: f64 = 0, threw: bool = false };
    var st = State{};
    const resumeFn = struct {
        fn call(_: *AotRuntime, ptr: *anyopaque, val_bits: u64, is_throw: bool) callconv(.c) void {
            const s: *State = @ptrCast(@alignCast(ptr));
            s.resumed_val = Value.fromBits(val_bits).toNumber();
            s.threw = is_throw;
        }
    }.call;
    const p = __home_rt_promise_new(rt).?;
    __home_rt_await_attach(rt, p, resumeFn, &st);
    __home_rt_promise_resolve(rt, p, Value.fromI64(777).bits());
    __home_rt_run_microtasks(rt);
    try testing.expectEqual(@as(f64, 777.0), st.resumed_val);
    try testing.expect(!st.threw);

    // 5. Trimmed feature stub throws ERR_FEATURE_REMOVED
    _ = __home_rt_feature_removed(rt, @intFromEnum(fm.Feature.sqlite));
    try testing.expectEqual(@as(u8, 1), __home_rt_has_exception(rt));
    const exc = Value.fromBits(__home_rt_take_exception(rt));
    try testing.expect(std.mem.indexOf(u8, exc.asPtr(StrCell).slice(), "ERR_FEATURE_REMOVED") != null);

    // 6. Safe NaN/Inf/undefined stores to unboxed i32/i64 fields (no @intFromFloat UB trap!)
    _ = __home_rt_set_prop_ic(rt, obj, "count", 5, Value.undefinedVal().bits(), &ic);
    try testing.expectEqual(@as(f64, 0.0), Value.fromBits(__home_rt_get_prop_ic(rt, obj, "count", 5, &ic)).asNumber());
    _ = __home_rt_set_prop_ic(rt, obj, "count", 5, Value.fromNumber(std.math.inf(f64)).bits(), &ic);
    try testing.expectEqual(@as(f64, 0.0), Value.fromBits(__home_rt_get_prop_ic(rt, obj, "count", 5, &ic)).asNumber());

    // 7. String helpers (eq, charCodeAt, indexOf, slice) + PackedArray pop/gap-zeroing + Math.round
    const s1 = __home_rt_str_from_lit("hello world", 11);
    const s2 = __home_rt_str_concat_simple(__home_rt_str_from_lit("hello ", 6), __home_rt_str_from_lit("world", 5));
    try testing.expectEqual(@as(i64, 1), __home_rt_str_eq(s1, s2));
    try testing.expectEqual(@as(i64, -1), __home_rt_str_cmp(__home_rt_str_from_lit("apple", 5), __home_rt_str_from_lit("banana", 6)));
    try testing.expectEqual(@as(i64, 0), __home_rt_str_cmp(s1, s2));
    try testing.expectEqual(@as(i64, 1), __home_rt_str_cmp(__home_rt_str_from_lit("zeta", 4), __home_rt_str_from_lit("alpha", 5)));
    try testing.expectEqual(@as(i64, 'h'), __home_rt_str_char_code_at(s1, 0));
    try testing.expectEqual(@as(i64, 6), __home_rt_str_index_of(s1, __home_rt_str_from_lit("world", 5)));
    const sliced = __home_rt_str_slice(s1, 6, 11);
    try testing.expectEqualStrings("world", sliced.?.slice());
    const neg_slice = __home_rt_str_slice(s1, -5, 11);
    try testing.expectEqualStrings("world", neg_slice.?.slice());

    const pa = __home_rt_packed_arr_new(2);
    _ = __home_rt_packed_arr_push(pa, 11);
    _ = __home_rt_packed_arr_push(pa, 22);
    try testing.expectEqual(@as(u64, 22), __home_rt_packed_arr_pop(pa));
    try testing.expectEqual(@as(i64, 1), __home_rt_packed_arr_len(pa));
    // Sparse write past current len MUST zero intermediate slots!
    _ = __home_rt_packed_arr_set(pa, 3, 99);
    try testing.expectEqual(@as(u64, 0), __home_rt_packed_arr_get(pa, 1));
    try testing.expectEqual(@as(u64, 0), __home_rt_packed_arr_get(pa, 2));
    try testing.expectEqual(@as(u64, 99), __home_rt_packed_arr_get(pa, 3));

    try testing.expectEqual(@as(f64, 4.0), __home_rt_math_round(3.5));
    try testing.expectEqual(@as(f64, -3.0), __home_rt_math_round(-3.5));
    try testing.expectEqual(@as(f64, 0.0), __home_rt_math_round(0.49999999999999994));
    try testing.expectEqual(@as(f64, 8.0), __home_rt_math_pow(2.0, 3.0));
    try testing.expectEqual(@as(f64, 3.0), __home_rt_math_cbrt(27.0));
    try testing.expectEqual(@as(f64, 0.0), __home_rt_math_expm1(0.0));
    try testing.expectEqual(@as(f64, 0.0), __home_rt_math_log1p(0.0));
    try testing.expectEqualStrings("true", __home_rt_bool_to_str(1).?.slice());
    try testing.expectEqualStrings("false", __home_rt_bool_to_str(0).?.slice());
    try testing.expectEqual(@as(f64, 42.5), __home_rt_str_to_f64(__home_rt_str_from_lit("  42.5 ", 7)));
    try testing.expectEqual(@as(f64, 255.0), __home_rt_str_to_f64(__home_rt_str_from_lit("0xff", 4)));
    try testing.expect(std.math.isNan(__home_rt_str_to_f64(__home_rt_str_from_lit("abc", 3))));
    try testing.expectEqual(@as(i64, 1), __home_rt_str_ends_with(s1, __home_rt_str_from_lit("world", 5)));
    try testing.expectEqualStrings("hi", __home_rt_str_trim(__home_rt_str_from_lit("  hi\t\n", 6)).?.slice());
    try testing.expectEqualStrings("HELLO", __home_rt_str_to_upper(__home_rt_str_from_lit("Hello", 5)).?.slice());
    try testing.expectEqualStrings("hello", __home_rt_str_to_lower(__home_rt_str_from_lit("Hello", 5)).?.slice());
    try testing.expectEqualStrings("ababab", __home_rt_str_repeat(__home_rt_str_from_lit("ab", 2), 3).?.slice());
    try testing.expectEqualStrings("llo", __home_rt_str_substring(s1, 5, 2).?.slice());

    const parr = __home_rt_packed_arr_new(4).?;
    _ = __home_rt_packed_arr_push(parr, 10);
    _ = __home_rt_packed_arr_push(parr, 20);
    _ = __home_rt_packed_arr_push(parr, 30);
    try testing.expectEqual(@as(i64, 1), __home_rt_packed_arr_index_of(parr, 20, 0));
    try testing.expectEqual(@as(i64, -1), __home_rt_packed_arr_index_of(parr, 99, 0));
    const pslice = __home_rt_packed_arr_slice(parr, 1, 3).?;
    try testing.expectEqualStrings("20-30", __home_rt_packed_arr_join(pslice, __home_rt_str_from_lit("-", 1), 0).?.slice());
    _ = __home_rt_packed_arr_reverse(parr);
    try testing.expectEqualStrings("30,20,10", __home_rt_packed_arr_join(parr, null, 0).?.slice());

    try testing.expectEqual(@as(f64, 255.0), __home_rt_parse_int(__home_rt_str_from_lit("  0xffpx", 8), 0));
    try testing.expectEqual(@as(f64, 42.0), __home_rt_parse_int(__home_rt_str_from_lit("101010", 6), 2));
    try testing.expectEqual(@as(f64, -3.25), __home_rt_parse_float(__home_rt_str_from_lit(" -3.25abc", 9)));
    try testing.expectEqualStrings("foo-baz-bar", __home_rt_str_replace(__home_rt_str_from_lit("foo-bar-bar", 11), __home_rt_str_from_lit("bar", 3), __home_rt_str_from_lit("baz", 3), 0).?.slice());
    try testing.expectEqualStrings("foo-baz-baz", __home_rt_str_replace(__home_rt_str_from_lit("foo-bar-bar", 11), __home_rt_str_from_lit("bar", 3), __home_rt_str_from_lit("baz", 3), 1).?.slice());
    try testing.expectEqualStrings("007", __home_rt_str_pad(__home_rt_str_from_lit("7", 1), 3, __home_rt_str_from_lit("0", 1), 1).?.slice());
    try testing.expectEqualStrings("7..", __home_rt_str_pad(__home_rt_str_from_lit("7", 1), 3, __home_rt_str_from_lit(".", 1), 0).?.slice());
    try testing.expectEqual(@as(i64, 30), __home_rt_packed_arr_shift_i64(parr));
    try testing.expectEqual(@as(i64, 3), __home_rt_packed_arr_unshift_i64(parr, 99));
    try testing.expectEqual(@as(i64, 2), __home_rt_packed_arr_last_index_of_i64(parr, 10));
    const parts = __home_rt_str_split(__home_rt_str_from_lit("c,a,b", 5), __home_rt_str_from_lit(",", 1)).?;
    try testing.expectEqual(@as(u64, 3), parts.len);
    _ = __home_rt_packed_arr_sort_str(parts, 0);
    try testing.expectEqualStrings("a|b|c", __home_rt_packed_arr_join(parts, __home_rt_str_from_lit("|", 1), 2).?.slice());
    try testing.expectEqual(@as(i64, 1), __home_rt_packed_arr_index_of(parts, @intFromPtr(__home_rt_str_from_lit("b", 1)), 2));
    const sp_rem = __home_rt_packed_arr_splice(parts, 1, 1).?;
    try testing.expectEqualStrings("b", __home_rt_packed_arr_join(sp_rem, null, 2).?.slice());
    try testing.expectEqualStrings("a,c", __home_rt_packed_arr_join(parts, null, 2).?.slice());
    try testing.expect(__home_rt_date_now() > 1_700_000_000_000);
    const r = __home_rt_math_random();
    try testing.expect(r >= 0.0 and r < 1.0);
    const smap = __home_rt_map_new().?;
    _ = __home_rt_map_set(smap, @intFromPtr(__home_rt_str_from_lit("alpha", 5)), 100, 1);
    _ = __home_rt_map_set(smap, @intFromPtr(__home_rt_str_from_lit("beta", 4)), 200, 1);
    try testing.expectEqual(@as(i64, 2), __home_rt_map_size(smap));
    try testing.expectEqual(@as(u64, 100), __home_rt_map_get(smap, @intFromPtr(__home_rt_str_from_lit("alpha", 5)), 1));
    try testing.expectEqual(@as(i64, 1), __home_rt_map_has(smap, @intFromPtr(__home_rt_str_from_lit("beta", 4)), 1));
    try testing.expectEqual(@as(i64, 1), __home_rt_map_delete(smap, @intFromPtr(__home_rt_str_from_lit("alpha", 5)), 1));
    try testing.expectEqual(@as(i64, 1), __home_rt_map_size(smap));
    try testing.expectEqualStrings("\"a\\n\\\"b\\\"\"", __home_rt_json_stringify_str(__home_rt_str_from_lit("a\n\"b\"", 5)).?.slice());
    try testing.expectEqualStrings("[\"a\",\"c\"]", __home_rt_json_stringify_arr(parts, 2).?.slice());
    // Thompson NFA bytecode: ^a\d+$ -> BOL, LIT 'a', DIGIT, SPLIT(+3), JMP(-6), EOL, MATCH
    const rx_bc = [_]u8{ RxOp.BOL, RxOp.LIT, 'a', RxOp.DIGIT, RxOp.SPLIT, 3, 0, RxOp.JMP, @bitCast(@as(i8, -7)), @bitCast(@as(i8, -1)), RxOp.EOL, RxOp.MATCH };
    const rx_str = SimpleStr{ .ptr = &rx_bc, .len = rx_bc.len };
    try testing.expectEqual(@as(i64, 1), __home_rt_regex_test(&rx_str, 1, 1, __home_rt_str_from_lit("A42", 3)));
    try testing.expectEqual(@as(i64, 0), __home_rt_regex_test(&rx_str, 0, 1, __home_rt_str_from_lit("A42", 3)));
    try testing.expectEqual(@as(i64, 0), __home_rt_regex_test(&rx_str, 1, 1, __home_rt_str_from_lit("a42x", 4)));
    __home_rt_global_set(7, 12345);
    try testing.expectEqual(@as(u64, 12345), __home_rt_global_get(7));
    __home_rt_global_set_f64(8, 3.25);
    try testing.expectEqual(@as(f64, 3.25), __home_rt_global_get_f64(8));
    try testing.expectEqualStrings("3.14", __home_rt_f64_to_fixed(3.14159, 2).?.slice());
    try testing.expectEqualStrings("ff", __home_rt_i64_to_radix_str(255, 16).?.slice());
    try testing.expectEqualStrings("-101010", __home_rt_i64_to_radix_str(-42, 2).?.slice());
    try testing.expectEqualStrings("A", __home_rt_str_from_char_code(65).?.slice());
    // Regex search & replace: \d+ -> DIGIT, SPLIT(+3), JMP(-6), MATCH
    const dplus_bc = [_]u8{ RxOp.DIGIT, RxOp.SPLIT, 3, 0, RxOp.JMP, @bitCast(@as(i8, -7)), @bitCast(@as(i8, -1)), RxOp.MATCH };
    const dplus_str = SimpleStr{ .ptr = &dplus_bc, .len = dplus_bc.len };
    try testing.expectEqual(@as(i64, 4), __home_rt_regex_search(&dplus_str, 0, 0, __home_rt_str_from_lit("abc_123_def", 11)));
    try testing.expectEqualStrings("a#b#c", __home_rt_regex_replace(&dplus_str, 0, 0, __home_rt_str_from_lit("a12b345c", 8), __home_rt_str_from_lit("#", 1), 1).?.slice());
    const matches = __home_rt_regex_match(&dplus_str, 0, 0, __home_rt_str_from_lit("x10y205z3", 9), 1).?;
    try testing.expectEqual(@as(u64, 3), matches.len);
    try testing.expectEqualStrings("10,205,3", __home_rt_packed_arr_join(matches, null, 2).?.slice());
    const mk = __home_rt_map_keys(smap).?;
    try testing.expectEqual(@as(u64, 1), mk.len);
    const cloned = __home_rt_packed_arr_clone(parts).?;
    try testing.expectEqual(@as(u64, 2), cloned.len);
    const outer = __home_rt_packed_arr_new(2).?;
    _ = __home_rt_packed_arr_push(outer, @intFromPtr(parts));
    _ = __home_rt_packed_arr_push(outer, @intFromPtr(cloned));
    const flattened = __home_rt_packed_arr_flat(outer).?;
    try testing.expectEqualStrings("a,c,a,c", __home_rt_packed_arr_join(flattened, null, 2).?.slice());
    try testing.expectEqual(@as(i64, 1), __home_rt_object_is_f64(std.math.nan(f64), std.math.nan(f64)));
    try testing.expectEqual(@as(i64, 0), __home_rt_object_is_f64(0.0, -0.0));
    try testing.expectEqual(@as(i64, 0x1F600), __home_rt_str_code_point_at(__home_rt_str_from_code_point(0x1F600), 0));
    try testing.expectEqualStrings("1.23e+5", __home_rt_f64_to_exponential(123456.0, 2).?.slice());
    try testing.expectEqualStrings("hello\n\"x\"", __home_rt_json_parse_str(__home_rt_str_from_lit(" \"hello\\n\\\"x\\\"\" ", 16)).?.slice());
    const jp_arr = __home_rt_json_parse_arr_i64(__home_rt_str_from_lit("[10, -2, 35]", 12)).?;
    try testing.expectEqualStrings("10,-2,35", __home_rt_packed_arr_join(jp_arr, null, 0).?.slice());
    const jp_sarr = __home_rt_json_parse_arr_str(__home_rt_str_from_lit("[\"x\",\"y\"]", 9)).?;
    try testing.expectEqualStrings("x,y", __home_rt_packed_arr_join(jp_sarr, null, 2).?.slice());
    _ = __home_rt_packed_arr_fill_range(jp_arr, 7, 1, 3);
    try testing.expectEqualStrings("10,7,7", __home_rt_packed_arr_join(jp_arr, null, 0).?.slice());
    _ = __home_rt_packed_arr_copy_within(jp_arr, 1, 0, 2);
    try testing.expectEqualStrings("10,10,7", __home_rt_packed_arr_join(jp_arr, null, 0).?.slice());
    const jp_farr = __home_rt_json_parse_arr_f64(__home_rt_str_from_lit("[1.5, -2.25]", 12)).?;
    try testing.expectEqual(@as(u64, 2), jp_farr.len);
    try testing.expectEqual(@as(f64, -2.25), @as(f64, @bitCast(jp_farr.data.?[1])));
}


test "Wave 8C runtime safety & spec regressions: ECMA float format, JSON surrogates/long strings, SimpleMap SameValueZero/O(N), GC rooting, looseEquals" {
    const testing = std.testing;

    // 1. ECMA-262 float formatting across full IEEE-754 range (never overflows 64B buffer!)
    try testing.expectEqualStrings("1e+100", __home_rt_f64_to_str(1e100).?.slice());
    try testing.expectEqualStrings("1e+21", __home_rt_f64_to_str(1e21).?.slice());
    try testing.expectEqualStrings("1e-7", __home_rt_f64_to_str(1e-7).?.slice());
    try testing.expectEqualStrings("0", __home_rt_f64_to_str(-0.0).?.slice());
    try testing.expectEqualStrings("1.7976931348623157e+308", __home_rt_f64_to_str(std.math.floatMax(f64)).?.slice());
    try testing.expectEqualStrings("5e-324", __home_rt_f64_to_str(std.math.floatTrueMin(f64)).?.slice());

    // 2. JSON.parse: >2048-byte strings, UTF-16 surrogate pairs, and large-float array elements without UB
    var long_json_buf: [3002]u8 = undefined;
    long_json_buf[0] = '"';
    @memset(long_json_buf[1..3001], 'z');
    long_json_buf[3001] = '"';
    const parsed_long = __home_rt_json_parse_str(__home_rt_str_from_lit(&long_json_buf, long_json_buf.len)).?;
    try testing.expectEqual(@as(usize, 3000), parsed_long.len);

    const emoji_json = "\"\\uD83D\\uDE00\"";
    const parsed_emoji = __home_rt_json_parse_str(__home_rt_str_from_lit(emoji_json.ptr, emoji_json.len)).?;
    try testing.expectEqualStrings("\xF0\x9F\x98\x80", parsed_emoji.slice());

    const big_arr = __home_rt_json_parse_arr_i64(__home_rt_str_from_lit("[1e30, -1e30]", 13)).?;
    try testing.expectEqual(@as(u64, 2), big_arr.len);
    try testing.expectEqual(std.math.maxInt(i64), @as(i64, @bitCast(big_arr.data.?[0])));
    try testing.expectEqual(std.math.minInt(i64), @as(i64, @bitCast(big_arr.data.?[1])));

    // 3. SimpleMap SameValueZero (-0.0 === +0.0, NaN === NaN) and O(N) ordered iteration
    const m = __home_rt_map_new().?;
    const neg_zero_bits: u64 = @bitCast(@as(f64, -0.0));
    const pos_zero_bits: u64 = @bitCast(@as(f64, 0.0));
    _ = __home_rt_map_set(m, neg_zero_bits, 111, 0);
    try testing.expectEqual(@as(i64, 1), __home_rt_map_has(m, pos_zero_bits, 0));
    try testing.expectEqual(@as(u64, 111), __home_rt_map_get(m, pos_zero_bits, 0));
    const nan1: u64 = 0x7FF8_0000_0000_0001;
    const nan2: u64 = 0x7FF8_0000_0000_0002;
    _ = __home_rt_map_set(m, nan1, 222, 0);
    try testing.expectEqual(@as(u64, 222), __home_rt_map_get(m, nan2, 0));

    const m2 = __home_rt_map_new().?;
    for (0..300) |i| _ = __home_rt_map_set(m2, @intCast(i + 1), @intCast((i + 1) * 10), 0);
    _ = __home_rt_map_delete(m2, 5, 0);
    _ = __home_rt_map_set(m2, 5, 500, 0);
    const ks = __home_rt_map_keys(m2).?;
    try testing.expectEqual(@as(u64, 300), ks.len);
    try testing.expectEqual(@as(u64, 1), ks.data.?[0]);
    try testing.expectEqual(@as(u64, 5), ks.data.?[299]); // re-inserted at end!

    // 4. RegExp replace >128 matches (no 128-match silent truncation!)
    const lit_a = [_]u8{ RxOp.LIT, 'a', RxOp.MATCH };
    const lit_a_s = SimpleStr{ .ptr = &lit_a, .len = lit_a.len };
    var many_a: [200]u8 = @splat('a');
    const rep_res = __home_rt_regex_replace(&lit_a_s, 0, 0, __home_rt_str_from_lit(&many_a, many_a.len), __home_rt_str_from_lit("b", 1), 1).?;
    try testing.expectEqual(@as(usize, 200), rep_res.len);
    try testing.expectEqual(@as(u8, 'b'), rep_res.slice()[199]);

    // 5. Dynamic module globals > 1024, Math.pow(1, NaN), parseInt("-0"), looseEquals, string <
    __home_rt_global_set(2500, 987654);
    try testing.expectEqual(@as(u64, 987654), __home_rt_global_get(2500));
    try testing.expect(std.math.isNan(__home_rt_math_pow(1.0, std.math.nan(f64))));
    try testing.expect(std.math.isNan(__home_rt_math_pow(-1.0, std.math.inf(f64))));
    const pneg0 = __home_rt_parse_int(__home_rt_str_from_lit("-0", 2), 10);
    try testing.expect(pneg0 == 0.0 and !std.math.signbit(pneg0));
    try testing.expect(!Value.looseEquals(Value.nullVal(), Value.fromI64(0)));
    try testing.expect(!Value.looseEquals(Value.nullVal(), Value.fromBool(false)));
    try testing.expect(Value.looseEquals(Value.nullVal(), Value.undefinedVal()));

    var rt = try AotRuntime.create(testing.allocator, fm.RuntimeFeatureMask.minimal());
    defer rt.destroy();
    const sa = __home_rt_str_new(rt, "apple", 5);
    const sb = __home_rt_str_new(rt, "banana", 6);
    try testing.expect(Value.fromBits(__home_rt_lt(sa, sb)).asBool());
    try testing.expect(!Value.fromBits(__home_rt_lt(sb, sa)).asBool());

    // 6. AotRuntime roots current_exception across moving GC collect & formatValueAlloc handles circular arrays!
    __home_rt_throw(rt, sa);
    __home_rt_gc_collect(rt);
    const caught = Value.fromBits(__home_rt_take_exception(rt));
    try testing.expectEqualStrings("apple", caught.asPtr(StrCell).slice());

    const cyc = __home_rt_alloc_array(rt, 2);
    _ = __home_rt_array_push(rt, cyc, cyc);
    const fmt = try formatValueAlloc(testing.allocator, Value.fromBits(cyc));
    defer testing.allocator.free(fmt);
    try testing.expectEqualStrings("[[Circular]]", fmt);

    // 7. Stable merge sort (>16 elements), splice with insertion, URI encode/decode, and base64!
    const big = __home_rt_packed_arr_new(32).?;
    for (0..24) |bi| _ = __home_rt_packed_arr_push(big, @bitCast(@as(i64, @intCast(24 - bi))));
    _ = __home_rt_packed_arr_sort_i64(big, 0);
    try testing.expectEqual(@as(i64, 1), @as(i64, @bitCast(big.data.?[0])));
    try testing.expectEqual(@as(i64, 24), @as(i64, @bitCast(big.data.?[23])));

    const sp_src = __home_rt_packed_arr_new(4).?;
    _ = __home_rt_packed_arr_push(sp_src, 1);
    _ = __home_rt_packed_arr_push(sp_src, 2);
    _ = __home_rt_packed_arr_push(sp_src, 3);
    const sp_ins = __home_rt_packed_arr_new(4).?;
    _ = __home_rt_packed_arr_push(sp_ins, 90);
    _ = __home_rt_packed_arr_push(sp_ins, 91);
    const sp_del = __home_rt_packed_arr_splice_insert(sp_src, 1, 1, sp_ins).?;
    try testing.expectEqual(@as(u64, 1), sp_del.len);
    try testing.expectEqualStrings("1,90,91,3", __home_rt_packed_arr_join(sp_src, null, 0).?.slice());

    const enc_c = __home_rt_uri_encode(__home_rt_str_from_lit("a b/c?x=1", 9), 1).?;
    try testing.expectEqualStrings("a%20b%2Fc%3Fx%3D1", enc_c.slice());
    try testing.expectEqualStrings("a b/c?x=1", __home_rt_uri_decode(enc_c, 1).?.slice());
    const enc_u = __home_rt_uri_encode(__home_rt_str_from_lit("https://x.io/a b", 16), 0).?;
    try testing.expectEqualStrings("https://x.io/a%20b", enc_u.slice());
    const b64 = __home_rt_b64_encode(__home_rt_str_from_lit("Home AOT!", 9)).?;
    try testing.expectEqualStrings("SG9tZSBBT1Qh", b64.slice());
    try testing.expectEqualStrings("Home AOT!", __home_rt_b64_decode(b64).?.slice());

    // 8. Native UTC Date calendar, toISOString, and ISO-8601 Date.parse!
    const d_ms = __home_rt_date_utc(2026, 11, 25, 16, 59, 15, 250);
    try testing.expectEqualStrings("2026-12-25T16:59:15.250Z", __home_rt_date_to_iso(d_ms).?.slice());
    try testing.expectEqual(d_ms, __home_rt_date_parse(__home_rt_str_from_lit("2026-12-25T16:59:15.250Z", 24)));
    try testing.expectEqual(@as(i64, 2026), __home_rt_date_part(d_ms, 0));
    try testing.expectEqual(@as(i64, 11), __home_rt_date_part(d_ms, 1));
    try testing.expectEqual(@as(i64, 25), __home_rt_date_part(d_ms, 2));
    try testing.expectEqual(@as(i64, 5), __home_rt_date_part(d_ms, 3)); // Friday
    try testing.expectEqual(@as(i64, 16), __home_rt_date_part(d_ms, 4));
    try testing.expectEqual(@as(i64, 59), __home_rt_date_part(d_ms, 5));
    try testing.expectEqual(@as(i64, 15), __home_rt_date_part(d_ms, 6));
    try testing.expectEqual(@as(i64, 250), __home_rt_date_part(d_ms, 7));
    const d_upd = __home_rt_date_set_utc_part(d_ms, 0, 2030);
    try testing.expectEqualStrings("2030-12-25T16:59:15.250Z", __home_rt_date_to_iso(d_upd).?.slice());

    // 9. TextEncoder/TextDecoder UTF-8, Math.f16round, RegExp.escape, isWellFormed, and fromCharCode spread!
    const enc_bytes = __home_rt_utf8_encode(__home_rt_str_from_lit("Hi!€", 6)).?;
    try testing.expectEqual(@as(u64, 6), enc_bytes.len);
    try testing.expectEqualStrings("Hi!€", __home_rt_utf8_decode(enc_bytes).?.slice());
    try testing.expectEqual(@as(f64, 1.3369140625), __home_rt_math_f16round(1.337));
    try testing.expectEqualStrings("\\x61\\.b\\+c\\?\\x20\\(1\\)", __home_rt_regex_escape(__home_rt_str_from_lit("a.b+c? (1)", 10)).?.slice());
    try testing.expectEqual(@as(i64, 1), __home_rt_str_is_well_formed(__home_rt_str_from_lit("ok€", 5)));
    const cc_arr = __home_rt_packed_arr_new(4).?;
    _ = __home_rt_packed_arr_push(cc_arr, 72);
    _ = __home_rt_packed_arr_push(cc_arr, 105);
    _ = __home_rt_packed_arr_push(cc_arr, 33);
    try testing.expectEqualStrings("Hi!", __home_rt_str_from_char_codes_arr(cc_arr, 0).?.slice());

    // 10. URL, URLSearchParams, and ArrayBuffer/DataView!
    const u_rel = __home_rt_url_parse(
        __home_rt_str_from_lit("/api/v1?b=2&a=hello+world#sec", 29),
        __home_rt_str_from_lit("https://user:pass@example.com:8443/old", 38),
    ).?;
    try testing.expectEqualStrings("https:", __home_rt_url_part(u_rel, 0).?.slice());
    try testing.expectEqualStrings("example.com:8443", __home_rt_url_part(u_rel, 5).?.slice());
    try testing.expectEqualStrings("/api/v1", __home_rt_url_part(u_rel, 7).?.slice());
    try testing.expectEqualStrings("#sec", __home_rt_url_part(u_rel, 9).?.slice());

    const usp = __home_rt_usp_new(__home_rt_str_from_lit("b=2&a=hello+world&a=3", 21)).?;
    __home_rt_usp_set(usp, __home_rt_str_from_lit("b", 1), __home_rt_str_from_lit("99", 2));
    __home_rt_usp_sort(usp);
    try testing.expectEqual(@as(i64, 3), __home_rt_usp_size(usp));
    try testing.expectEqualStrings("a=hello+world&a=3&b=99", __home_rt_usp_to_string(usp).?.slice());
    try testing.expectEqual(@as(u64, 3), __home_rt_usp_keys(usp).?.len);
    try testing.expectEqual(@as(u64, 3), __home_rt_usp_values(usp).?.len);

    const ab = __home_rt_ab_new(16).?;
    __home_rt_ab_set_int(ab, 0, 2, -1234, 0);
    __home_rt_ab_set_int(ab, 2, 3, 0xABCD, 1);
    __home_rt_ab_set_float(ab, 8, 1, 3.141592653589793, 1);
    try testing.expectEqual(@as(i64, -1234), __home_rt_ab_get_int(ab, 0, 2, 0));
    try testing.expectEqual(@as(i64, 0xABCD), __home_rt_ab_get_int(ab, 2, 3, 1));
    try testing.expectEqual(@as(f64, 3.141592653589793), __home_rt_ab_get_float(ab, 8, 1, 1));
    const ab64 = __home_rt_ab_new(16).?;
    __home_rt_ab_set_int(ab64, 0, 6, 0x0102030405060708, 0);
    __home_rt_ab_set_int(ab64, 8, 6, -9876543210123, 1);
    try testing.expectEqual(@as(i64, 0x0102030405060708), __home_rt_ab_get_int(ab64, 0, 6, 0));
    try testing.expectEqual(@as(i64, -9876543210123), __home_rt_ab_get_int(ab64, 8, 6, 1));
    const sl = __home_rt_ab_slice(ab64, 8, 16).?;
    try testing.expectEqual(@as(i64, 8), __home_rt_ab_byte_len(sl));
    try testing.expectEqual(@as(i64, -9876543210123), __home_rt_ab_get_int(sl, 0, 6, 1));
}

// ============================================================================
// Wave 12C: Standard Runtime Primitives (#103, #108, #109, #110, #111)
// - `JSON.stringify` object/space + circular `TypeError`
// - `Error` layout + stack capture + `PcLocation` symbolication + stderr reporting
// - `console.error` / `console.warn` stderr (`fd 2`) helpers
// - Event-loop timers (`setTimeout`, `clearTimeout`, `queueMicrotask`, `drainEventLoop`)
// - `process` hooks (`argv`, `env`, `cwd`, `platform`, `arch`, `hrtime`, `exit`, `exitCode`)
// - OS CSPRNG `crypto.randomUUID` / `getRandomValues`, SHA-256, HMAC-SHA256
// - All 29 `__home_shim_*_init` modular feature-gated builtin entrypoints
// ============================================================================

/// Serialize an `AotObjectHeader` with optional `space` indentation; throws `TypeError` on cycles.
pub export fn __home_rt_json_stringify_obj(rt: *AotRuntime, obj_bits: u64, space_opt: ?*const SimpleStr) callconv(.c) u64 {
    const v = Value.fromBits(obj_bits);
    if (v.tag() != .object) return Value.undefinedVal().bits();
    const space = if (space_opt) |sp| sp.slice() else "";
    const json = v.asPtr(AotObjectHeader).stringifyJsonWithSpace(rt.allocator, space) catch |err| {
        if (err == error.CircularReference) {
            const msg = "TypeError: Converting circular structure to JSON";
            __home_rt_throw(rt, __home_rt_str_new(rt, msg.ptr, msg.len));
        }
        return Value.undefinedVal().bits();
    };
    defer rt.allocator.free(json);
    return __home_rt_str_new(rt, json.ptr, @intCast(json.len));
}

/// Native `Error` object layout for AOT exceptions (#108).
pub const AotError = extern struct {
    name: *const SimpleStr,
    message: *const SimpleStr,
    stack: *const SimpleStr,
};

var g_pc_table: []const PcLocation = &.{};

pub export fn __home_rt_register_pc_table(rt: ?*AotRuntime, ptr: ?[*]const PcLocation, len: usize) callconv(.c) void {
    const tbl: []const PcLocation = if (ptr) |p| p[0..len] else &.{};
    g_pc_table = tbl;
    if (rt) |r| r.pc_table = tbl;
}

pub export fn __home_rt_symbolicate_pc(rt: ?*const AotRuntime, pc: u64) callconv(.c) ?*SimpleStr {
    const tbl = if (rt) |r| (if (r.pc_table.len > 0) r.pc_table else g_pc_table) else g_pc_table;
    for (tbl) |loc| {
        if (loc.pc == pc) {
            var buf: [512]u8 = undefined;
            const txt = std.fmt.bufPrint(&buf, "    at {s} ({s}:{d}:{d})", .{
                loc.fn_name[0..loc.fn_name_len],
                loc.file_name[0..loc.file_name_len],
                loc.line,
                loc.col,
            }) catch return null;
            return strCopyNursery(txt);
        }
    }
    var buf: [64]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "    at 0x{x}", .{pc}) catch return null;
    return strCopyNursery(txt);
}

pub export fn __home_rt_error_new(name_opt: ?*const SimpleStr, msg_opt: ?*const SimpleStr) callconv(.c) ?*AotError {
    const mem = g_nursery.allocUninit(@sizeOf(AotError)) orelse return null;
    const err_obj: *AotError = @ptrCast(mem);
    const name_s = name_opt orelse __home_rt_str_from_lit("Error", 5) orelse return null;
    const msg_s = msg_opt orelse __home_rt_str_from_lit("", 0) orelse return null;
    var stack_buf: [512]u8 = undefined;
    const ret_pc = @returnAddress();
    const frame_line = if (__home_rt_symbolicate_pc(null, ret_pc)) |s| s.slice() else "    at <native>";
    const stack_txt = if (msg_s.len > 0)
        (std.fmt.bufPrint(&stack_buf, "{s}: {s}\n{s}", .{ name_s.slice(), msg_s.slice(), frame_line }) catch name_s.slice())
    else
        (std.fmt.bufPrint(&stack_buf, "{s}\n{s}", .{ name_s.slice(), frame_line }) catch name_s.slice());
    err_obj.* = .{
        .name = name_s,
        .message = msg_s,
        .stack = strCopyNursery(stack_txt) orelse name_s,
    };
    return err_obj;
}

pub export fn __home_rt_error_name(err_opt: ?*const AotError) callconv(.c) ?*const SimpleStr {
    const e = err_opt orelse return __home_rt_str_from_lit("Error", 5);
    return e.name;
}

pub export fn __home_rt_error_message(err_opt: ?*const AotError) callconv(.c) ?*const SimpleStr {
    const e = err_opt orelse return __home_rt_str_from_lit("", 0);
    return e.message;
}

pub export fn __home_rt_error_stack(err_opt: ?*const AotError) callconv(.c) ?*const SimpleStr {
    const e = err_opt orelse return __home_rt_str_from_lit("", 0);
    return e.stack;
}

pub export fn __home_rt_report_unhandled_exception(exc_bits: u64) callconv(.c) void {
    writeAllFd(2, "Uncaught ");
    const v = Value.fromBits(exc_bits);
    if (v.tag() == .string) {
        writeAllFd(2, v.strSlice());
        writeAllFd(2, "\n");
        return;
    }
    const txt = formatValueAlloc(std.heap.c_allocator, v) catch {
        writeAllFd(2, "<exception>\n");
        return;
    };
    defer std.heap.c_allocator.free(txt);
    writeAllFd(2, txt);
    writeAllFd(2, "\n");
}

// ---- `console.error` / `console.warn` stderr (`fd 2`) helpers (#109) ----

pub export fn __home_rt_console_err_i64(n: i64) callconv(.c) void {
    var buf: [32]u8 = undefined;
    writeAllFd(2, formatI64Into(&buf, n, true));
}

pub export fn __home_rt_console_err_f64(v: f64) callconv(.c) void {
    var buf: [64]u8 = undefined;
    const txt = formatF64Into(&buf, v, true) orelse return;
    writeAllFd(2, txt);
}

pub export fn __home_rt_console_err_str(s_opt: ?*const SimpleStr) callconv(.c) void {
    if (s_opt) |s| writeAllFd(2, s.slice());
    writeAllFd(2, "\n");
}

pub export fn __home_rt_console_err_write_i64(n: i64) callconv(.c) void {
    var buf: [32]u8 = undefined;
    writeAllFd(2, formatI64Into(&buf, n, false));
}

pub export fn __home_rt_console_err_write_f64(v: f64) callconv(.c) void {
    var buf: [64]u8 = undefined;
    const txt = formatF64Into(&buf, v, false) orelse return;
    writeAllFd(2, txt);
}

pub export fn __home_rt_console_err_write_str(s_opt: ?*const SimpleStr) callconv(.c) void {
    if (s_opt) |s| writeAllFd(2, s.slice());
}

pub export fn __home_rt_console_err_write_space() callconv(.c) void {
    writeAllFd(2, " ");
}

pub export fn __home_rt_console_err_write_nl() callconv(.c) void {
    writeAllFd(2, "\n");
}

// ---- Timers & Event Loop (`setTimeout`, `clearTimeout`, `queueMicrotask`) (#109) ----

fn callClosure0Naked() callconv(.naked) void {
    const builtin = @import("builtin");
    if (builtin.cpu.arch == .aarch64) {
        asm volatile (
            \\mov x15, x0
            \\br x1
        );
    } else if (builtin.cpu.arch == .x86_64) {
        if (builtin.os.tag == .windows) {
            asm volatile (
                \\mov %%rcx, %%r11
                \\jmp *%%rdx
            );
        } else {
            asm volatile (
                \\mov %%rdi, %%r11
                \\jmp *%%rsi
            );
        }
    } else {
        @compileError("unsupported arch for 0-arg closure trampoline");
    }
}

fn callClosure2Naked() callconv(.naked) void {
    const builtin = @import("builtin");
    if (builtin.cpu.arch == .aarch64) {
        asm volatile (
            \\mov x15, x2
            \\br x3
        );
    } else if (builtin.cpu.arch == .x86_64) {
        if (builtin.os.tag == .windows) {
            asm volatile (
                \\mov %%r8, %%r11
                \\jmp *%%r9
            );
        } else {
            asm volatile (
                \\mov %%rdx, %%r11
                \\jmp *%%rcx
            );
        }
    } else {
        @compileError("unsupported arch for 2-arg closure trampoline");
    }
}

fn invokeSimpleClosure2(clo: *const SimpleClosure, a0: usize, a1: usize) void {
    const fn_ptr: *const fn (usize, usize, usize, usize) callconv(.c) void = @ptrCast(&callClosure2Naked);
    fn_ptr(a0, a1, if (clo.env) |e| @intFromPtr(e) else 0, @intFromPtr(clo.fn_ptr));
}

// ---- Minimal `node:http` Server Runtime for Zero-JIT AOT Binaries ----

const http_req_shape = CompiledShape{
    .shape_id = 0,
    .flags = 0,
    .slot_count = 2,
    .unboxed_bitmap = 0,
    .fields = &[_]cs.FieldDesc{
        .{ .name = cs.StaticAtom.fromLit("method"), .slot_index = 0, .kind = .nanbox },
        .{ .name = cs.StaticAtom.fromLit("url"), .slot_index = 1, .kind = .nanbox },
    },
};

/// The `req` of a handler: an object like those of the program, which can keep it.
fn httpReqObject(method: []const u8, url: []const u8) ?u64 {
    const method_str = strCopyNursery(method) orelse return null;
    const url_str = strCopyNursery(url) orelse return null;
    const obj: *cs.AotObjectHeader = @ptrCast(@alignCast(__home_rt_obj_alloc_shaped(http_req_shape.slot_count, 0) orelse return null));
    obj.shape = &http_req_shape;
    _ = obj.setProperty(std.heap.c_allocator, "method", Value.fromStringPtr(method_str)) catch return null;
    _ = obj.setProperty(std.heap.c_allocator, "url", Value.fromStringPtr(url_str)) catch return null;
    return Value.fromObjectPtr(obj).bits();
}

pub const AotHttpRes = struct {
    status: i64 = 200,
    headers_buf: [2048]u8 = undefined,
    headers_len: usize = 0,
    /// The request is a `HEAD` request, whose response has no body.
    head_only: bool = false,
    /// The client needs `Connection: keep-alive` to keep the connection open.
    confirm_keep_alive: bool = false,
    /// The program set `Connection`.
    has_connection: bool = false,
    /// The program set `Content-Length`.
    has_length: bool = false,
    /// The program set `Transfer-Encoding: chunked`.
    chunked: bool = false,
};

pub const AotHttpServer = struct {
    fd: sockets.Socket = sockets.invalid,
    port: i64 = 0,
    handler: SimpleClosure,
    running: bool = false,
    /// Open connections.
    conns: usize = 0,
    /// Runs once the server is closed and its last connection has ended.
    on_close: ?SimpleClosure = null,
};

/// What programs hold for a response. A program can keep it for as long as it
/// likes, for example in a timer, so it is not a pointer: the number of the
/// request, then the index of its connection in `g_http_conns`. Once the response
/// has ended it finds nothing, even when the connection has gone on to another.
/// It is below 2^48, like the pointers it is kept in place of.
pub const AotHttpResHandle = u64;

const HttpConn = struct {
    server: *AotHttpServer,
    fd: sockets.Socket,
    input: http_request.Input,
    res: AotHttpRes,
    request_id: u32 = 0,
    /// The handler was called and the response has not ended.
    pending: bool = false,
    /// The response ended after the handler returned. What came in since then is next.
    resumed: bool = false,
    in_handler: bool = false,
    /// The client sends nothing more. It can still wait for a response.
    input_ended: bool = false,

    fn end(self: *HttpConn, slot: usize) void {
        sockets.close(self.fd);
        self.server.conns -= 1;
        g_http_conns.items[slot] = null;
        std.heap.c_allocator.destroy(self);
    }

    /// The connection of a response that has not ended yet.
    fn of(handle: AotHttpResHandle) ?*HttpConn {
        const slot: usize = @intCast(handle & 0xffff);
        if (slot >= g_http_conns.items.len) return null;
        const conn = g_http_conns.items[slot] orelse return null;
        return if (conn.pending and conn.request_id == handle >> 16) conn else null;
    }
};

const max_http_clients = 128;

/// Servers that are open or still have connections.
var g_http_servers: std.ArrayListUnmanaged(*AotHttpServer) = .empty;
var g_http_conns: std.ArrayListUnmanaged(?*HttpConn) = .empty;
var g_http_polled: std.ArrayListUnmanaged(sockets.PollFd) = .empty;
/// The index in `g_http_conns` for each socket in `g_http_polled` after those of the servers.
var g_http_polled_slots: std.ArrayListUnmanaged(usize) = .empty;
var g_http_request_id: u32 = 0;

extern "c" fn fflush(stream: ?*anyopaque) c_int;

fn httpStatusText(status: i64) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        else => "OK",
    };
}

fn httpHeaderAppend(res: *AotHttpRes, name: []const u8, val: Value) void {
    var vbuf: [128]u8 = undefined;
    var vslice: []const u8 = "";
    if (val.isNumber()) {
        const fv = val.asNumber();
        if (@trunc(fv) == fv and fv >= -9007199254740992.0 and fv <= 9007199254740992.0) {
            vslice = std.fmt.bufPrint(&vbuf, "{d}", .{@as(i64, @intFromFloat(fv))}) catch "0";
        } else {
            vslice = formatF64Into(&vbuf, fv, false) orelse "0";
        }
    } else switch (val.tag() orelse .undefined) {
        .string => vslice = if (compiledStr(val)) |ss| ss.slice() else "",
        .boolean => vslice = if (val.asBool()) "true" else "false",
        else => return,
    }
    const need = name.len + 2 + vslice.len + 2;
    if (res.headers_len + need > res.headers_buf.len) return;
    @memcpy(res.headers_buf[res.headers_len..][0..name.len], name);
    res.headers_len += name.len;
    res.headers_buf[res.headers_len] = ':';
    res.headers_buf[res.headers_len + 1] = ' ';
    res.headers_len += 2;
    @memcpy(res.headers_buf[res.headers_len..][0..vslice.len], vslice);
    res.headers_len += vslice.len;
    res.headers_buf[res.headers_len] = '\r';
    res.headers_buf[res.headers_len + 1] = '\n';
    res.headers_len += 2;
    if (std.ascii.eqlIgnoreCase(name, "connection")) res.has_connection = true;
    if (std.ascii.eqlIgnoreCase(name, "content-length")) res.has_length = true;
    if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and std.ascii.eqlIgnoreCase(vslice, "chunked")) res.chunked = true;
}

pub export fn __home_rt_http_create_server(handler_opt: ?*const SimpleClosure) callconv(.c) ?*AotHttpServer {
    const clo = handler_opt orelse return null;
    const srv = std.heap.c_allocator.create(AotHttpServer) catch return null;
    srv.* = .{ .handler = clo.* };
    return srv;
}

pub export fn __home_rt_http_server_listen(
    srv_opt: ?*AotHttpServer,
    port_in: i64,
    host_opt: ?*const SimpleStr,
    cb_opt: ?*const SimpleClosure,
) callconv(.c) ?*AotHttpServer {
    const srv = srv_opt orelse return null;
    _ = host_opt;
    const bind_port: u16 = if (port_in >= 0 and port_in <= 65535) @intCast(port_in) else 0;
    const listener = sockets.listenLoopback(bind_port, 256) orelse return srv;
    srv.port = listener.port;
    srv.fd = listener.socket;
    srv.running = true;
    if (std.mem.indexOfScalar(*AotHttpServer, g_http_servers.items, srv) == null) {
        g_http_servers.append(std.heap.c_allocator, srv) catch {
            sockets.close(srv.fd);
            srv.fd = sockets.invalid;
            srv.running = false;
            return srv;
        };
    }
    sockets.setNonBlocking(srv.fd);
    if (cb_opt) |cb| {
        invokeSimpleClosure0(cb);
        _ = fflush(null);
    }
    return srv;
}

pub export fn __home_rt_http_server_address_port(srv_opt: ?*const AotHttpServer) callconv(.c) i64 {
    const srv = srv_opt orelse return 0;
    return srv.port;
}

pub export fn __home_rt_http_server_close(srv_opt: ?*AotHttpServer, cb_opt: ?*const SimpleClosure) callconv(.c) void {
    const srv = srv_opt orelse return;
    if (std.mem.indexOfScalar(*AotHttpServer, g_http_servers.items, srv) == null) return __home_rt_queue_microtask(cb_opt);
    srv.running = false;
    if (srv.fd != sockets.invalid) {
        sockets.close(srv.fd);
        srv.fd = sockets.invalid;
    }
    if (cb_opt) |cb| srv.on_close = cb.*;
}

pub export fn __home_rt_http_res_write_head(handle: AotHttpResHandle, status: i64, headers_bits: u64) callconv(.c) AotHttpResHandle {
    const conn = HttpConn.of(handle) orelse return handle;
    const res = &conn.res;
    res.status = status;
    res.headers_len = 0;
    res.has_connection = false;
    res.has_length = false;
    res.chunked = false;
    const v = Value.fromBits(headers_bits);
    if (v.tag() == .object) {
        const obj = v.asPtr(cs.AotObjectHeader);
        const sid: usize = @intCast(obj.gc.word >> 32);
        if (sid != 0 and sid < g_shape_fields.items.len) {
            for (g_shape_fields.items[sid].items) |f| {
                httpHeaderAppend(res, f.name, readShapeField(obj, f));
            }
        }
        if (obj.overflow) |ov| {
            for (ov.entries.items) |e| {
                if (!e.deleted) httpHeaderAppend(res, e.key, e.value);
            }
        }
    }
    return handle;
}

pub export fn __home_rt_http_res_end(handle: AotHttpResHandle, body_opt: ?*const SimpleStr) callconv(.c) void {
    const conn = HttpConn.of(handle) orelse return;
    const res = &conn.res;
    conn.pending = false;
    conn.resumed = !conn.in_handler;
    // Clients take these to end after the headers.
    const no_body = res.head_only or res.status == 204 or res.status == 304 or (res.status >= 100 and res.status < 200);
    const body = if (no_body) "" else if (body_opt) |b| b.slice() else "";
    // The status line and the headers of the program take less than 2200 bytes.
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    out.print("HTTP/1.1 {d} {s}\r\n{s}", .{ res.status, httpStatusText(res.status), res.headers_buf[0..res.headers_len] }) catch return;
    if (res.confirm_keep_alive and !res.has_connection) out.writeAll("Connection: keep-alive\r\n") catch return;
    // The connection stays open, so the client has to know where the body ends.
    if (!no_body and !res.has_length and !res.chunked) out.print("Content-Length: {d}\r\n", .{body.len}) catch return;
    out.writeAll("\r\n") catch return;
    const chunked = res.chunked and !no_body;
    if (chunked and body.len > 0) out.print("{x}\r\n", .{body.len}) catch return;
    const tail: []const u8 = if (!chunked) "" else if (body.len > 0) "\r\n0\r\n\r\n" else "0\r\n\r\n";
    if (body.len + tail.len <= out.unusedCapacityLen()) {
        out.writeAll(body) catch return;
        out.writeAll(tail) catch return;
        sockets.send(conn.fd, out.buffered());
    } else {
        sockets.send(conn.fd, out.buffered());
        sockets.send(conn.fd, body);
        sockets.send(conn.fd, tail);
    }
}

/// Reads what the client sent and handles it. Returns whether the connection goes on.
fn readHttp(conn: *HttpConn, slot: usize) bool {
    const n = sockets.receive(conn.fd, conn.input.freeSpace()) catch |err| return err == error.WouldBlock;
    if (n == 0) conn.input_ended = true;
    conn.input.added(n);
    return handleHttp(conn, slot);
}

/// Calls the handler for the requests that are complete, one after the other: the
/// next waits for the response to the last. Returns whether the connection goes on.
fn handleHttp(conn: *HttpConn, slot: usize) bool {
    const srv = conn.server;
    while (!conn.pending) {
        if (!srv.running) return false;
        switch (conn.input.next()) {
            .request => |request| {
                const req = httpReqObject(request.method, request.url) orelse return false;
                conn.res = .{
                    .head_only = std.mem.eql(u8, request.method, "HEAD"),
                    .confirm_keep_alive = request.confirm_keep_alive,
                };
                g_http_request_id = @max(g_http_request_id +% 1, 1);
                conn.request_id = g_http_request_id;
                conn.pending = true;
                conn.in_handler = true;
                invokeSimpleClosure2(&srv.handler, @intCast(req), @intCast(@as(u64, conn.request_id) << 16 | slot));
                conn.in_handler = false;
            },
            .incomplete => return !conn.input_ended,
            .finished, .invalid_body => return false,
            .invalid_head => {
                sockets.send(conn.fd, "HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n");
                return false;
            },
            .head_too_large => {
                sockets.send(conn.fd, "HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\n\r\n");
                return false;
            },
        }
    }
    return true;
}

fn acceptHttp(srv: *AotHttpServer) void {
    // Drain all pending accepts in one pass and read right away.
    while (srv.running and srv.conns < max_http_clients) {
        const fd = sockets.accept(srv.fd) orelse return;
        sockets.setNoDelay(fd);
        sockets.setNonBlocking(fd);
        const slot = std.mem.indexOfScalar(?*HttpConn, g_http_conns.items, null) orelse g_http_conns.items.len;
        const conn = std.heap.c_allocator.create(HttpConn) catch {
            sockets.close(fd);
            continue;
        };
        if (slot > std.math.maxInt(u16) or (slot == g_http_conns.items.len and !appended(g_http_conns.append(std.heap.c_allocator, conn)))) {
            sockets.close(fd);
            std.heap.c_allocator.destroy(conn);
            continue;
        }
        g_http_conns.items[slot] = conn;
        conn.server = srv;
        conn.fd = fd;
        conn.input.init();
        conn.request_id = 0;
        conn.pending = false;
        conn.resumed = false;
        conn.in_handler = false;
        conn.input_ended = false;
        srv.conns += 1;
        if (!readHttp(conn, slot)) conn.end(slot);
    }
}

fn appended(result: std.mem.Allocator.Error!void) bool {
    result catch return false;
    return true;
}

/// Does what HTTP servers have to do now, or waits up to `timeout_ms` for something.
fn serveHttp(timeout_ms: c_int) void {
    var worked = false;
    for (g_http_conns.items, 0..) |conn_opt, slot| {
        const conn = conn_opt orelse continue;
        if (conn.pending) continue;
        // A closed server lets go of clients that wait for nothing.
        if (conn.server.running and !conn.resumed) continue;
        conn.resumed = false;
        worked = true;
        if (!handleHttp(conn, slot)) conn.end(slot);
    }
    var i: usize = 0;
    while (i < g_http_servers.items.len) {
        const srv = g_http_servers.items[i];
        if (srv.running or srv.conns > 0) {
            i += 1;
            continue;
        }
        _ = g_http_servers.orderedRemove(i);
        if (srv.fd != sockets.invalid) sockets.close(srv.fd);
        srv.fd = sockets.invalid;
        worked = true;
        const on_close = srv.on_close orelse continue;
        srv.on_close = null;
        invokeSimpleClosure0(&on_close);
    }
    if (worked) return;

    const polled = &g_http_polled;
    const slots = &g_http_polled_slots;
    polled.clearRetainingCapacity();
    slots.clearRetainingCapacity();
    polled.ensureTotalCapacity(std.heap.c_allocator, g_http_servers.items.len + g_http_conns.items.len) catch return;
    slots.ensureTotalCapacity(std.heap.c_allocator, g_http_conns.items.len) catch return;
    // A full server leaves new clients to the system until one of its own is done.
    for (g_http_servers.items) |srv| {
        if (srv.running and srv.conns < max_http_clients) polled.appendAssumeCapacity(.{ .fd = srv.fd, .events = sockets.POLL.IN, .revents = 0 });
    }
    const servers = polled.items.len;
    for (g_http_conns.items, 0..) |conn_opt, slot| {
        const conn = conn_opt orelse continue;
        // Nothing to read until the response has ended.
        if (conn.input_ended or (conn.pending and conn.input.freeSpace().len == 0)) continue;
        polled.appendAssumeCapacity(.{ .fd = conn.fd, .events = sockets.POLL.IN, .revents = 0 });
        slots.appendAssumeCapacity(slot);
    }
    // Windows does not wait when there is nothing to poll.
    if (polled.items.len == 0) return sleepNs(@as(u64, @intCast(timeout_ms)) * 1_000_000);
    if (sockets.poll(polled.items, timeout_ms) <= 0) return;

    // Clients that are here go before new ones.
    for (polled.items[servers..], slots.items) |polled_conn, slot| {
        if (polled_conn.revents == 0) continue;
        const conn = g_http_conns.items[slot].?;
        // Windows says only that a client hung up when it stopped sending, which reading tells
        // from one that is gone.
        const readable = polled_conn.revents & (sockets.POLL.IN | sockets.POLL.HUP) != 0;
        if (!readable or !readHttp(conn, slot)) conn.end(slot);
    }
    // Handlers can open and close servers, so this goes by socket.
    for (polled.items[0..servers]) |polled_server| {
        if (polled_server.revents & sockets.POLL.IN == 0) continue;
        for (g_http_servers.items) |srv| if (srv.fd == polled_server.fd) {
            acceptHttp(srv);
            break;
        };
    }
}

fn invokeSimpleClosure0(clo: *const SimpleClosure) void {
    const fn_ptr: *const fn (usize, usize) callconv(.c) void = @ptrCast(&callClosure0Naked);
    fn_ptr(if (clo.env) |e| @intFromPtr(e) else 0, @intFromPtr(clo.fn_ptr));
}

const AotTimer = struct {
    id: i64,
    due_ns: i64,
    clo: SimpleClosure,
};

threadlocal var g_next_timer_id: i64 = 1;
threadlocal var g_timers: std.ArrayListUnmanaged(AotTimer) = .empty;
threadlocal var g_simple_microtasks: std.ArrayListUnmanaged(SimpleClosure) = .empty;

fn monotonicNowNs() i64 {
    if (comptime is_windows) {
        var count: i64 = 0;
        var freq: i64 = 0;
        if (win32.QueryPerformanceCounter(&count) != 0 and win32.QueryPerformanceFrequency(&freq) != 0 and freq > 0) {
            return @intCast(@divTrunc(@as(i128, count) * 1_000_000_000, @as(i128, freq)));
        }
        return 0;
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) == 0) {
        return @as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec));
    }
    return 0;
}

pub export fn __home_rt_queue_microtask(clo_opt: ?*const SimpleClosure) callconv(.c) void {
    const clo = clo_opt orelse return;
    g_simple_microtasks.append(std.heap.c_allocator, clo.*) catch {};
}

pub export fn __home_rt_set_timeout(clo_opt: ?*const SimpleClosure, delay_ms: i64) callconv(.c) i64 {
    const clo = clo_opt orelse return 0;
    const id = g_next_timer_id;
    g_next_timer_id += 1;
    // As in Node, where the shortest delay is 1 ms and one that is too long counts as that.
    const clamped_ms: i64 = if (delay_ms >= 1 and delay_ms <= std.math.maxInt(i32)) delay_ms else 1;
    const due = monotonicNowNs() + clamped_ms * 1_000_000;
    g_timers.append(std.heap.c_allocator, .{ .id = id, .due_ns = due, .clo = clo.* }) catch return 0;
    return id;
}

pub export fn __home_rt_clear_timeout(timer_id: i64) callconv(.c) void {
    for (g_timers.items, 0..) |t, i| {
        if (t.id == timer_id) {
            _ = g_timers.orderedRemove(i);
            return;
        }
    }
}

/// Runs queued microtasks until both the simple and the promise queue are empty
/// (a promise callback may enqueue further simple microtasks and vice versa).
fn drainMicrotasks() void {
    while (true) {
        var did_work = false;
        if (g_simple_microtasks.items.len > 0) {
            did_work = true;
            var mt_idx: usize = 0;
            while (mt_idx < g_simple_microtasks.items.len) : (mt_idx += 1) {
                const clo = g_simple_microtasks.items[mt_idx];
                invokeSimpleClosure0(&clo);
            }
            g_simple_microtasks.clearRetainingCapacity();
        }
        if (g_default_rt) |rt| {
            if (rt.microtask_head < rt.microtasks.items.len) {
                did_work = true;
                __home_rt_run_microtasks(rt);
            }
        }
        if (!did_work) return;
    }
}

/// The timer that is due first, or the older one when two are due together.
fn nextTimer() ?usize {
    var best: ?usize = null;
    for (g_timers.items, 0..) |t, i| {
        if (best == null or t.due_ns < g_timers.items[best.?].due_ns) best = i;
    }
    return best;
}

fn sleepNs(ns: u64) void {
    if (comptime is_windows) {
        win32.Sleep(@intCast(@min(@max(ns / 1_000_000, 1), std.math.maxInt(u32))));
        return;
    }
    var req = std.c.timespec{
        .sec = @intCast(ns / 1_000_000_000),
        .nsec = @intCast(ns % 1_000_000_000),
    };
    var rem: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    while (std.c.nanosleep(&req, &rem) != 0) {
        if (std.c._errno().* != @intFromEnum(std.c.E.INTR)) return;
        req = rem;
    }
}

/// Runs the program after its first pass: until no microtask, timer, open server or
/// connection is left.
pub export fn __home_rt_drain_event_loop() callconv(.c) void {
    while (true) {
        drainMicrotasks();

        // Timers that are due now. Those they start are due 1 ms later at the earliest,
        // so servers get their turn.
        const now = monotonicNowNs();
        while (nextTimer()) |idx| {
            const timer = g_timers.items[idx];
            if (timer.due_ns > now) break;
            _ = g_timers.orderedRemove(idx);
            const undef: usize = @intCast(Value.undefinedVal().bits());
            invokeSimpleClosure2(&timer.clo, undef, undef);
            drainMicrotasks();
        }

        const wait_ns: ?u64 = if (nextTimer()) |idx| @intCast(@max(g_timers.items[idx].due_ns - monotonicNowNs(), 0)) else null;
        if (g_http_servers.items.len > 0) {
            // Rounded up, so that the timer is due afterwards.
            const wait_ms = if (wait_ns) |ns| std.math.divCeil(u64, ns, 1_000_000) catch unreachable else 1000;
            serveHttp(@intCast(@min(wait_ms, 1000)));
        } else if (wait_ns) |ns| {
            if (ns > 0) sleepNs(ns);
        } else return;
    }
}

// ---- `process` runtime hooks (#110) ----

var g_proc_argc: c_int = 0;
var g_proc_argv: ?[*]const [*:0]const u8 = null;
var g_proc_exit_code: i32 = 0;

pub export fn __home_rt_process_init(argc: c_int, argv: ?[*]const [*:0]const u8) callconv(.c) void {
    g_proc_argc = argc;
    g_proc_argv = argv;
}

extern "c" fn _NSGetArgc() *c_int;
extern "c" fn _NSGetArgv() *[*]const [*:0]const u8;

pub export fn __home_rt_process_argv() callconv(.c) ?*PackedArray {
    const builtin = @import("builtin");
    var argc = g_proc_argc;
    var argv = g_proc_argv;
    if (argv == null and builtin.os.tag == .macos) {
        argc = _NSGetArgc().*;
        argv = _NSGetArgv().*;
    }
    const n: u64 = if (argc > 0) @intCast(argc) else 0;
    const arr = __home_rt_packed_arr_new(@max(n + 1, 4)) orelse return null;
    if (argv) |av| {
        if (n > 0) {
            // Follow Node.js / Bun / Deno standalone convention:
            // process.argv[0] = executable, process.argv[1] = script/binary, process.argv[2..] = user args.
            const exe_s = std.mem.span(av[0]);
            if (strCopyNursery(exe_s)) |ss0| _ = __home_rt_packed_arr_push(arr, @intFromPtr(ss0));
            if (strCopyNursery(exe_s)) |ss1| _ = __home_rt_packed_arr_push(arr, @intFromPtr(ss1));
            for (1..@intCast(n)) |i| {
                const s = std.mem.span(av[i]);
                const ss = strCopyNursery(s) orelse continue;
                _ = __home_rt_packed_arr_push(arr, @intFromPtr(ss));
            }
        }
    } else if (builtin.os.tag == .linux) {
        const fd = std.c.open("/proc/self/cmdline", .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        if (fd >= 0) {
            defer _ = std.c.close(fd);
            var buf: [8192]u8 = undefined;
            const nr = std.c.read(fd, &buf, buf.len);
            if (nr > 0) {
                var start: usize = 0;
                var first = true;
                const slice = buf[0..@intCast(nr)];
                for (slice, 0..) |b, i| {
                    if (b == 0) {
                        if (strCopyNursery(slice[start..i])) |ss| {
                            _ = __home_rt_packed_arr_push(arr, @intFromPtr(ss));
                            if (first) {
                                if (strCopyNursery(slice[start..i])) |ss1| _ = __home_rt_packed_arr_push(arr, @intFromPtr(ss1));
                                first = false;
                            }
                        }
                        start = i + 1;
                    }
                }
            }
        }
    }
    return arr;
}

/// An environment variable on Windows, null when it is not set.
fn envCopy(name: []const u8) ?*SimpleStr {
    const value = windows.getenvAlloc(std.heap.c_allocator, name) orelse return null;
    defer std.heap.c_allocator.free(value);
    return strCopyNursery(value);
}

pub export fn __home_rt_process_env_get(key_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const key = (key_opt orelse return null).slice();
    if (key.len == 0 or key.len >= 512) return null;
    var zbuf: [512]u8 = undefined;
    @memcpy(zbuf[0..key.len], key);
    zbuf[key.len] = 0;
    if (comptime is_windows) return envCopy(key);
    const raw = std.c.getenv(@ptrCast(&zbuf)) orelse return null;
    return strCopyNursery(std.mem.span(raw));
}

pub export fn __home_rt_process_cwd() callconv(.c) ?*SimpleStr {
    var buf: [4096]u8 = undefined;
    if (comptime is_windows) {
        return strCopyNursery(windows.currentDir(&buf) orelse "");
    }
    const p = std.c.getcwd(&buf, buf.len) orelse return __home_rt_str_from_lit("", 0);
    return strCopyNursery(std.mem.sliceTo(p[0..buf.len], 0));
}

const PLATFORM_STR = blk: {
    const builtin = @import("builtin");
    const name: []const u8 = switch (builtin.os.tag) {
        .macos => "darwin",
        .windows => "win32",
        .linux => "linux",
        .freebsd => "freebsd",
        else => @tagName(builtin.os.tag),
    };
    break :blk SimpleStr{ .ptr = name.ptr, .len = name.len };
};

const ARCH_STR = blk: {
    const builtin = @import("builtin");
    const name: []const u8 = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        .x86 => "ia32",
        else => @tagName(builtin.cpu.arch),
    };
    break :blk SimpleStr{ .ptr = name.ptr, .len = name.len };
};

pub export fn __home_rt_process_platform() callconv(.c) *const SimpleStr {
    return &PLATFORM_STR;
}

pub export fn __home_rt_process_arch() callconv(.c) *const SimpleStr {
    return &ARCH_STR;
}

pub export fn __home_rt_process_hrtime_ns() callconv(.c) i64 {
    return monotonicNowNs();
}

pub export fn __home_rt_process_get_exit_code() callconv(.c) i64 {
    return g_proc_exit_code;
}

pub export fn __home_rt_process_set_exit_code(code: i64) callconv(.c) void {
    g_proc_exit_code = @truncate(code);
}

pub export fn __home_rt_process_exit(code: i64) callconv(.c) noreturn {
    std.c._exit(@intCast(@as(i32, @truncate(code))));
}

// ---- OS CSPRNG & Crypto Primitives (`crypto.randomUUID`, `getRandomValues`, SHA-256, HMAC-SHA256) (#111) ----

extern "c" fn arc4random_buf(buf: [*]u8, nbytes: usize) void;

fn fillCsprngBytes(dst: []u8) void {
    if (dst.len == 0) return;
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .macos or builtin.os.tag == .freebsd) {
        arc4random_buf(dst.ptr, dst.len);
        return;
    }
    if (comptime is_windows) {
        var off: usize = 0;
        while (off < dst.len) {
            const chunk: u32 = @intCast(@min(dst.len - off, 1 << 30));
            const status = win32.BCryptGenRandom(null, dst.ptr + off, chunk, win32.BCRYPT_USE_SYSTEM_PREFERRED_RNG);
            if (status < 0) @panic("OS CSPRNG (BCryptGenRandom) failed");
            off += chunk;
        }
        return;
    }
    if (comptime @import("builtin").os.tag == .linux) {
        var off: usize = 0;
        while (off < dst.len) {
            const rc = std.os.linux.getrandom(dst.ptr + off, dst.len - off, 0);
            const signed: isize = @bitCast(rc);
            if (signed > 0) {
                off += @intCast(signed);
            } else if (-signed == @intFromEnum(std.c.E.INTR)) {
                continue;
            } else break;
        }
        if (off == dst.len) return;
    }
    const fd = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd >= 0) {
        defer _ = std.c.close(fd);
        var off: usize = 0;
        while (off < dst.len) {
            const n = std.c.read(fd, dst.ptr + off, dst.len - off);
            if (n > 0) {
                off += @intCast(n);
            } else if (n < 0 and std.c._errno().* == @intFromEnum(std.c.E.INTR)) {
                continue;
            } else break;
        }
        if (off == dst.len) return;
    }
    // Fail closed: never emit predictable timestamp-seeded bytes from CSPRNG APIs.
    @panic("OS CSPRNG unavailable");
}

pub export fn __home_rt_crypto_get_random_values(ab_opt: ?*ByteBuf) callconv(.c) ?*ByteBuf {
    const ab = ab_opt orelse return null;
    if (ab.data) |d| {
        if (ab.len > 0) fillCsprngBytes(d[0..@intCast(ab.len)]);
    }
    return ab;
}

pub export fn __home_rt_crypto_get_random_values_arr(arr_opt: ?*PackedArray) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const data = arr.data orelse return arr;
    var tmp: [256]u8 = undefined;
    var off: usize = 0;
    const n: usize = @intCast(arr.len);
    while (off < n) {
        const chunk = @min(tmp.len, n - off);
        fillCsprngBytes(tmp[0..chunk]);
        for (0..chunk) |i| data[off + i] = tmp[i];
        off += chunk;
    }
    return arr;
}

pub export fn __home_rt_crypto_random_uuid() callconv(.c) ?*SimpleStr {
    var rnd: [16]u8 = undefined;
    fillCsprngBytes(&rnd);
    // RFC 4122 version 4 & variant 10xx
    rnd[6] = (rnd[6] & 0x0F) | 0x40;
    rnd[8] = (rnd[8] & 0x3F) | 0x80;
    const hex = "0123456789abcdef";
    var uuid: [36]u8 = undefined;
    var w: usize = 0;
    for (rnd, 0..) |b, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            uuid[w] = '-';
            w += 1;
        }
        uuid[w] = hex[b >> 4];
        uuid[w + 1] = hex[b & 0x0F];
        w += 2;
    }
    return strCopyNursery(&uuid);
}

fn formatDigestBytes(bytes: []const u8, enc: i64) ?*SimpleStr {
    if (enc == 0) {
        // lowercase hex
        const hex = "0123456789abcdef";
        const out_len = bytes.len * 2;
        const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + out_len) orelse return null;
        const out: *SimpleStr = @ptrCast(mem);
        const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
        for (bytes, 0..) |b, i| {
            dst[i * 2] = hex[b >> 4];
            dst[i * 2 + 1] = hex[b & 0x0F];
        }
        out.* = .{ .ptr = dst, .len = out_len };
        return out;
    }
    // enc: 1=base64+pad, 2=base64url(no pad), 3=base64url+pad, 4=base64(no pad)
    const url_safe = (enc == 2 or enc == 3);
    const omit_pad = (enc == 2 or enc == 4);
    const tbl = if (url_safe)
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    else
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const full_len = ((bytes.len + 2) / 3) * 4;
    const pad_count: usize = switch (bytes.len % 3) {
        1 => 2,
        2 => 1,
        else => 0,
    };
    const out_len = if (omit_pad) full_len - pad_count else full_len;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + @max(out_len, 1)) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    var i: usize = 0;
    var o: usize = 0;
    while (i < bytes.len) : (i += 3) {
        const b0: u32 = bytes[i];
        const b1: u32 = if (i + 1 < bytes.len) bytes[i + 1] else 0;
        const b2: u32 = if (i + 2 < bytes.len) bytes[i + 2] else 0;
        const triple = (b0 << 16) | (b1 << 8) | b2;
        dst[o] = tbl[(triple >> 18) & 0x3F];
        dst[o + 1] = tbl[(triple >> 12) & 0x3F];
        o += 2;
        if (i + 1 < bytes.len) {
            dst[o] = tbl[(triple >> 6) & 0x3F];
            o += 1;
        } else if (!omit_pad) {
            dst[o] = '=';
            o += 1;
        }
        if (i + 2 < bytes.len) {
            dst[o] = tbl[triple & 0x3F];
            o += 1;
        } else if (!omit_pad) {
            dst[o] = '=';
            o += 1;
        }
    }
    out.* = .{ .ptr = dst, .len = out_len };
    return out;
}

pub export fn __home_rt_crypto_hash_fmt(alg: i64, enc: i64, s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const data = if (s_opt) |s| s.slice() else "";
    switch (alg) {
        1 => {
            var d: [64]u8 = undefined;
            std.crypto.hash.sha2.Sha512.hash(data, &d, .{});
            return formatDigestBytes(&d, enc);
        },
        2 => {
            var d: [48]u8 = undefined;
            std.crypto.hash.sha2.Sha384.hash(data, &d, .{});
            return formatDigestBytes(&d, enc);
        },
        3 => {
            var d: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(data, &d, .{});
            return formatDigestBytes(&d, enc);
        },
        4 => {
            var d: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(data, &d, .{});
            return formatDigestBytes(&d, enc);
        },
        else => {
            var d: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &d, .{});
            return formatDigestBytes(&d, enc);
        },
    }
}

pub export fn __home_rt_crypto_hmac_fmt(alg: i64, enc: i64, key_opt: ?*const SimpleStr, msg_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const key = if (key_opt) |k| k.slice() else "";
    const msg = if (msg_opt) |m| m.slice() else "";
    switch (alg) {
        1 => {
            var mac: [64]u8 = undefined;
            std.crypto.auth.hmac.sha2.HmacSha512.create(&mac, msg, key);
            return formatDigestBytes(&mac, enc);
        },
        2 => {
            var mac: [48]u8 = undefined;
            std.crypto.auth.hmac.sha2.HmacSha384.create(&mac, msg, key);
            return formatDigestBytes(&mac, enc);
        },
        3 => {
            var mac: [20]u8 = undefined;
            std.crypto.auth.hmac.HmacSha1.create(&mac, msg, key);
            return formatDigestBytes(&mac, enc);
        },
        4 => {
            var mac: [16]u8 = undefined;
            std.crypto.auth.hmac.HmacMd5.create(&mac, msg, key);
            return formatDigestBytes(&mac, enc);
        },
        else => {
            var mac: [32]u8 = undefined;
            std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, msg, key);
            return formatDigestBytes(&mac, enc);
        },
    }
}

pub export fn __home_rt_crypto_sha256_hex(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    return __home_rt_crypto_hash_fmt(0, 0, s_opt);
}

pub export fn __home_rt_crypto_hmac_sha256_hex(key_opt: ?*const SimpleStr, msg_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    return __home_rt_crypto_hmac_fmt(0, 0, key_opt, msg_opt);
}

pub export fn __home_rt_crypto_random_int(min_v: i64, max_v: i64) callconv(.c) i64 {
    if (max_v <= min_v) return min_v;
    const min_u: u64 = @bitCast(min_v);
    const max_u: u64 = @bitCast(max_v);
    const range: u64 = max_u -% min_u;
    if (range <= 1) return min_v;
    const threshold: u64 = (@as(u64, 0) -% range) % range;
    var buf: [8]u8 = undefined;
    while (true) {
        fillCsprngBytes(&buf);
        const r = std.mem.readInt(u64, &buf, .little);
        if (r >= threshold) return @bitCast(min_u +% (r % range));
    }
}

pub export fn __home_rt_crypto_timing_safe_equal_arr(a_opt: ?*const PackedArray, b_opt: ?*const PackedArray) callconv(.c) i64 {
    const a = a_opt orelse return 0;
    const b = b_opt orelse return 0;
    if (a.len != b.len) return 0;
    const n: usize = @intCast(a.len);
    if (n == 0) return 1;
    const da = a.data orelse return 0;
    const db = b.data orelse return 0;
    var diff: u64 = 0;
    for (0..n) |i| {
        const va: u64 = da[i] & 0xFF;
        const vb: u64 = db[i] & 0xFF;
        diff |= (va ^ vb);
    }
    // Constant-time zero check without branching on `diff`.
    const is_nonzero: u64 = (diff | (0 -% diff)) >> 63;
    return @intCast(1 - is_nonzero);
}

pub export fn __home_rt_crypto_timing_safe_equal_ab(a_opt: ?*const ByteBuf, b_opt: ?*const ByteBuf) callconv(.c) i64 {
    const a = a_opt orelse return 0;
    const b = b_opt orelse return 0;
    if (a.len != b.len) return 0;
    const n: usize = @intCast(a.len);
    if (n == 0) return 1;
    const da = a.data orelse return 0;
    const db = b.data orelse return 0;
    var diff: u8 = 0;
    for (0..n) |i| diff |= (da[i] ^ db[i]);
    return if (diff == 0) 1 else 0;
}

fn hexNibVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

pub export fn __home_rt_u8_to_hex(arr_opt: ?*const PackedArray) callconv(.c) ?*SimpleStr {
    const arr = arr_opt orelse return __home_rt_str_from_lit("", 0);
    const n: usize = @intCast(arr.len);
    if (n == 0) return __home_rt_str_from_lit("", 0);
    const data = arr.data orelse return __home_rt_str_from_lit("", 0);
    const hex = "0123456789abcdef";
    const out_len = n * 2;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + out_len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    for (0..n) |i| {
        const b: u8 = @truncate(data[i]);
        dst[i * 2] = hex[b >> 4];
        dst[i * 2 + 1] = hex[b & 0x0F];
    }
    out.* = .{ .ptr = dst, .len = out_len };
    return out;
}

pub export fn __home_rt_u8_from_hex(s_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const s = if (s_opt) |p| p.slice() else "";
    if ((s.len & 1) != 0) {
        __home_rt_throw_simple(Value.fromI64(1).bits());
        return __home_rt_packed_arr_new(0);
    }
    const n = s.len / 2;
    const out = __home_rt_packed_arr_new(@intCast(@max(n, 1))) orelse return null;
    for (0..n) |i| {
        const hi = hexNibVal(s[i * 2]) orelse {
            __home_rt_throw_simple(Value.fromI64(1).bits());
            return __home_rt_packed_arr_new(0);
        };
        const lo = hexNibVal(s[i * 2 + 1]) orelse {
            __home_rt_throw_simple(Value.fromI64(1).bits());
            return __home_rt_packed_arr_new(0);
        };
        _ = __home_rt_packed_arr_push(out, (@as(u64, hi) << 4) | @as(u64, lo));
    }
    return out;
}

pub export fn __home_rt_u8_to_base64(arr_opt: ?*const PackedArray, flags: i64) callconv(.c) ?*SimpleStr {
    const arr = arr_opt orelse return __home_rt_str_from_lit("", 0);
    const n: usize = @intCast(arr.len);
    if (n == 0) return __home_rt_str_from_lit("", 0);
    const data = arr.data orelse return __home_rt_str_from_lit("", 0);
    var stack_buf: [256]u8 = undefined;
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |hb| std.heap.c_allocator.free(hb);
    const bytes: []u8 = if (n <= stack_buf.len) stack_buf[0..n] else blk: {
        const hb = std.heap.c_allocator.alloc(u8, n) catch return null;
        heap_buf = hb;
        break :blk hb;
    };
    for (0..n) |i| bytes[i] = @truncate(data[i]);
    const url_safe = (flags & 1) != 0;
    const omit_pad = (flags & 2) != 0;
    const enc: i64 = if (url_safe) (if (omit_pad) 2 else 3) else (if (omit_pad) 4 else 1);
    return formatDigestBytes(bytes, enc);
}

fn b64ValUrl(c: u8, url_safe: bool) ?u8 {
    if (c >= 'A' and c <= 'Z') return c - 'A';
    if (c >= 'a' and c <= 'z') return c - 'a' + 26;
    if (c >= '0' and c <= '9') return c - '0' + 52;
    if (url_safe) {
        if (c == '-') return 62;
        if (c == '_') return 63;
    } else {
        if (c == '+') return 62;
        if (c == '/') return 63;
    }
    return null;
}

pub export fn __home_rt_u8_from_base64(s_opt: ?*const SimpleStr, url_safe_i: i64) callconv(.c) ?*PackedArray {
    const s = if (s_opt) |p| p.slice() else "";
    const url_safe = (url_safe_i != 0);
    var clean = std.ArrayList(u8).empty;
    defer clean.deinit(std.heap.c_allocator);
    for (s) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0C') continue;
        clean.append(std.heap.c_allocator, c) catch return null;
    }
    var trimmed = clean.items;
    if (trimmed.len % 4 == 0) {
        if (trimmed.len >= 2 and trimmed[trimmed.len - 1] == '=' and trimmed[trimmed.len - 2] == '=') {
            trimmed = trimmed[0 .. trimmed.len - 2];
        } else if (trimmed.len >= 1 and trimmed[trimmed.len - 1] == '=') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
    }
    if (trimmed.len % 4 == 1) {
        __home_rt_throw_simple(Value.fromI64(1).bits());
        return __home_rt_packed_arr_new(0);
    }
    const est = (trimmed.len * 3) / 4;
    const out = __home_rt_packed_arr_new(@intCast(@max(est, 1))) orelse return null;
    var acc: u32 = 0;
    var bits: u5 = 0;
    for (trimmed) |c| {
        const v = b64ValUrl(c, url_safe) orelse {
            __home_rt_throw_simple(Value.fromI64(1).bits());
            return __home_rt_packed_arr_new(0);
        };
        acc = (acc << 6) | v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            _ = __home_rt_packed_arr_push(out, @as(u64, @as(u8, @truncate(acc >> bits))));
        }
    }
    return out;
}

fn isValidAbsoluteUrl(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\n\r");
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (colon == 0) return false;
    const c0 = s[0];
    if (!((c0 >= 'a' and c0 <= 'z') or (c0 >= 'A' and c0 <= 'Z'))) return false;
    for (s[1..colon]) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '+' or ch == '-' or ch == '.';
        if (!ok) return false;
    }
    var rest = s[colon + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '#')) |hi| rest = rest[0..hi];
    if (std.mem.indexOfScalar(u8, rest, '?')) |qi| rest = rest[0..qi];
    if (std.mem.startsWith(u8, rest, "//")) {
        rest = rest[2..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        var auth = rest[0..slash];
        if (std.mem.indexOfScalar(u8, auth, '@')) |at| auth = auth[at + 1 ..];
        if (auth.len == 0) {
            // Special schemes (http/https/ws/wss/ftp) require a non-empty host.
            const sch = s[0..colon];
            if (std.ascii.eqlIgnoreCase(sch, "http") or std.ascii.eqlIgnoreCase(sch, "https") or
                std.ascii.eqlIgnoreCase(sch, "ws") or std.ascii.eqlIgnoreCase(sch, "wss") or
                std.ascii.eqlIgnoreCase(sch, "ftp"))
            {
                return false;
            }
        }
        // Validate optional :port (unless IPv6 bracketed literal ends after ':').
        const rb = std.mem.lastIndexOfScalar(u8, auth, ']');
        if (std.mem.lastIndexOfScalar(u8, auth, ':')) |pcol| {
            if (rb == null or pcol > rb.?) {
                const port_s = auth[pcol + 1 ..];
                if (port_s.len > 0) {
                    const pnum = std.fmt.parseInt(u32, port_s, 10) catch return false;
                    if (pnum > 65535) return false;
                }
            }
        }
    }
    return true;
}

pub export fn __home_rt_url_can_parse(href_opt: ?*const SimpleStr, base_opt: ?*const SimpleStr) callconv(.c) i64 {
    const raw = (href_opt orelse return 0).slice();
    if (isValidAbsoluteUrl(raw)) return 1;
    const base_s = (base_opt orelse return 0).slice();
    if (base_s.len == 0) return 0;
    return if (isValidAbsoluteUrl(base_s)) 1 else 0;
}

pub export fn __home_rt_url_try_parse(href_opt: ?*const SimpleStr, base_opt: ?*const SimpleStr) callconv(.c) ?*AotUrl {
    if (__home_rt_url_can_parse(href_opt, base_opt) == 0) return null;
    return __home_rt_url_parse(href_opt, base_opt);
}

pub export fn __home_rt_buf_alloc(len_raw: i64, fill_raw: i64) callconv(.c) ?*PackedArray {
    const n: usize = if (len_raw <= 0) 0 else @intCast(len_raw);
    const out = __home_rt_packed_arr_new(@intCast(@max(n, 1))) orelse return null;
    const bval: u64 = @as(u8, @truncate(@as(u64, @bitCast(fill_raw))));
    if (n > 0) {
        if (out.data) |d| {
            @memset(d[0..n], bval);
            out.len = @intCast(n);
        }
    }
    return out;
}

pub export fn __home_rt_buf_concat(list_opt: ?*const PackedArray) callconv(.c) ?*PackedArray {
    const list = list_opt orelse return __home_rt_packed_arr_new(0);
    const count: usize = @intCast(list.len);
    const items = list.data orelse return __home_rt_packed_arr_new(0);
    var total: usize = 0;
    for (0..count) |i| {
        const ptr_u = items[i];
        if (ptr_u == 0) continue;
        const sub: *const PackedArray = @ptrFromInt(ptr_u);
        const sn = std.math.cast(usize, sub.len) orelse return null;
        total = std.math.add(usize, total, sn) catch return null;
    }
    const out = __home_rt_packed_arr_new(@intCast(@max(total, 1))) orelse return null;
    const dst = out.data orelse return out;
    var w: usize = 0;
    for (0..count) |i| {
        const ptr_u = items[i];
        if (ptr_u == 0) continue;
        const sub: *const PackedArray = @ptrFromInt(ptr_u);
        const sn: usize = @intCast(sub.len);
        if (sn > 0) {
            if (sub.data) |sd| {
                @memcpy(dst[w .. w + sn], sd[0..sn]);
                w += sn;
            }
        }
    }
    out.len = @intCast(w);
    return out;
}

pub export fn __home_rt_buf_compare(a_opt: ?*const PackedArray, b_opt: ?*const PackedArray) callconv(.c) i64 {
    const a_len: usize = if (a_opt) |a| @intCast(a.len) else 0;
    const b_len: usize = if (b_opt) |b| @intCast(b.len) else 0;
    const min_n = @min(a_len, b_len);
    if (min_n > 0) {
        const da = a_opt.?.data orelse return 0;
        const db = b_opt.?.data orelse return 0;
        for (0..min_n) |i| {
            const ba: u8 = @truncate(da[i]);
            const bb: u8 = @truncate(db[i]);
            if (ba < bb) return -1;
            if (ba > bb) return 1;
        }
    }
    if (a_len < b_len) return -1;
    if (a_len > b_len) return 1;
    return 0;
}

pub export fn __home_rt_buf_read_int(buf_opt: ?*const PackedArray, off_raw: i64, kind: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return 0;
    if (off_raw < 0) return 0;
    const off: usize = @intCast(off_raw);
    const n: usize = @intCast(buf.len);
    const width: usize = switch (kind) {
        0, 1 => 1,
        2, 3, 4, 5 => 2,
        else => 4,
    };
    if (off + width > n) return 0;
    const d = buf.data orelse return 0;
    const b0: u32 = @as(u8, @truncate(d[off]));
    if (width == 1) {
        return if (kind == 1) @as(i8, @bitCast(@as(u8, @truncate(b0)))) else @as(i64, b0);
    }
    const b1: u32 = @as(u8, @truncate(d[off + 1]));
    if (width == 2) {
        const is_le = (kind == 3 or kind == 5);
        const u16v: u16 = @truncate(if (is_le) (b0 | (b1 << 8)) else ((b0 << 8) | b1));
        return if (kind == 4 or kind == 5) @as(i16, @bitCast(u16v)) else @as(i64, u16v);
    }
    const b2: u32 = @as(u8, @truncate(d[off + 2]));
    const b3: u32 = @as(u8, @truncate(d[off + 3]));
    const is_le = (kind == 7 or kind == 9);
    const u32v: u32 = if (is_le)
        (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24))
    else
        ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3);
    return if (kind == 8 or kind == 9) @as(i32, @bitCast(u32v)) else @as(i64, u32v);
}

pub export fn __home_rt_buf_write_int(buf_opt: ?*PackedArray, val: i64, off_raw: i64, kind: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return off_raw;
    if (off_raw < 0) return off_raw;
    const off: usize = @intCast(off_raw);
    const n: usize = @intCast(buf.len);
    const width: usize = switch (kind) {
        0 => 1,
        1, 2 => 2,
        else => 4,
    };
    if (off + width > n) return off_raw;
    const d = buf.data orelse return off_raw;
    const u: u64 = @bitCast(val);
    switch (kind) {
        0 => d[off] = u & 0xFF,
        1 => { // 16BE
            d[off] = (u >> 8) & 0xFF;
            d[off + 1] = u & 0xFF;
        },
        2 => { // 16LE
            d[off] = u & 0xFF;
            d[off + 1] = (u >> 8) & 0xFF;
        },
        3 => { // 32BE
            d[off] = (u >> 24) & 0xFF;
            d[off + 1] = (u >> 16) & 0xFF;
            d[off + 2] = (u >> 8) & 0xFF;
            d[off + 3] = u & 0xFF;
        },
        else => { // 32LE
            d[off] = u & 0xFF;
            d[off + 1] = (u >> 8) & 0xFF;
            d[off + 2] = (u >> 16) & 0xFF;
            d[off + 3] = (u >> 24) & 0xFF;
        },
    }
    return off_raw + @as(i64, @intCast(width));
}

/// Node's `path` for the system the program runs on.
const rt_path = struct {
    const Allocator = std.mem.Allocator;

    const Host = struct {
        pub fn cwd(_: Host, a: Allocator) ?[]const u8 {
            var buf: [4096]u8 = undefined;
            const dir = if (comptime is_windows)
                windows.currentDir(&buf) orelse return null
            else
                std.mem.sliceTo(std.c.getcwd(&buf, buf.len) orelse return null, 0);
            return a.dupe(u8, dir) catch null;
        }

        /// Command prompts keep the directory of each drive in a variable such
        /// as `=C:`.
        pub fn driveCwd(_: Host, a: Allocator, device: []const u8) ?[]const u8 {
            const name = std.mem.concat(a, u8, &.{ "=", device }) catch return null;
            const dir = windows.getenvAlloc(a, name) orelse return null;
            return if (dir.len > 0) dir else null;
        }

        pub fn lower(_: Host, units: []u16) void {
            windows.lowercase(units);
        }
    };

    fn text(s_opt: ?*const SimpleStr) []const u8 {
        return if (s_opt) |s| s.slice() else "";
    }

    fn list(a: Allocator, arr_opt: ?*const PackedArray) Allocator.Error![]const []const u8 {
        const arr = arr_opt orelse return &.{};
        const items = arr.data orelse return &.{};
        const out = try a.alloc([]const u8, @intCast(arr.len));
        for (out, items[0..out.len]) |*to, item| to.* = text(@ptrFromInt(item));
        return out;
    }

    /// Calls a function of `node_path` with memory of its own.
    fn call(comptime function: anytype, args: anytype) ?*SimpleStr {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        return strCopyNursery(@call(.auto, function, .{arena.allocator()} ++ args) catch return null);
    }

    fn join(a: Allocator, arr_opt: ?*const PackedArray) Allocator.Error![]const u8 {
        return node_path.join(a, try list(a, arr_opt));
    }

    fn resolve(a: Allocator, arr_opt: ?*const PackedArray) Allocator.Error![]const u8 {
        return node_path.resolve(a, Host{}, try list(a, arr_opt));
    }

    fn relative(a: Allocator, from: []const u8, to: []const u8) Allocator.Error![]const u8 {
        return node_path.relative(a, Host{}, from, to);
    }

    fn parsePart(path: []const u8, part_kind: i64) []const u8 {
        const parsed = node_path.parse(path);
        return switch (part_kind) {
            0 => parsed.root,
            1 => parsed.dir,
            2 => parsed.base,
            3 => parsed.ext,
            4 => parsed.name,
            else => "",
        };
    }
};

pub export fn __home_rt_path_normalize(p_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    return rt_path.call(node_path.normalize, .{rt_path.text(p_opt)});
}

pub export fn __home_rt_path_join(arr_opt: ?*const PackedArray) callconv(.c) ?*SimpleStr {
    return rt_path.call(rt_path.join, .{arr_opt});
}

pub export fn __home_rt_path_basename(p_opt: ?*const SimpleStr, ext_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    return strCopyNursery(node_path.basename(rt_path.text(p_opt), rt_path.text(ext_opt)));
}

pub export fn __home_rt_path_dirname(p_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    return strCopyNursery(node_path.dirname(rt_path.text(p_opt)));
}

pub export fn __home_rt_path_extname(p_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    return strCopyNursery(node_path.extname(rt_path.text(p_opt)));
}

pub export fn __home_rt_path_is_absolute(p_opt: ?*const SimpleStr) callconv(.c) i64 {
    return if (node_path.isAbsolute(rt_path.text(p_opt))) 1 else 0;
}

pub export fn __home_rt_path_resolve(arr_opt: ?*const PackedArray) callconv(.c) ?*SimpleStr {
    return rt_path.call(rt_path.resolve, .{arr_opt});
}

pub export fn __home_rt_path_relative(from_opt: ?*const SimpleStr, to_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    return rt_path.call(rt_path.relative, .{ rt_path.text(from_opt), rt_path.text(to_opt) });
}

pub export fn __home_rt_buf_read_f64(buf_opt: ?*const PackedArray, off_raw: i64, kind: i64) callconv(.c) f64 {
    const buf = buf_opt orelse return 0.0;
    if (off_raw < 0) return 0.0;
    const off: usize = @intCast(off_raw);
    const n: usize = @intCast(buf.len);
    const is64 = (kind == 2 or kind == 3);
    const is_le = (kind == 1 or kind == 3);
    const width: usize = if (is64) 8 else 4;
    if (off + width > n) return 0.0;
    const d = buf.data orelse return 0.0;
    if (!is64) {
        var b: [4]u8 = undefined;
        for (0..4) |i| b[i] = @truncate(d[off + i]);
        const bits = std.mem.readInt(u32, &b, if (is_le) .little else .big);
        return @floatCast(@as(f32, @bitCast(bits)));
    }
    var b: [8]u8 = undefined;
    for (0..8) |i| b[i] = @truncate(d[off + i]);
    const bits = std.mem.readInt(u64, &b, if (is_le) .little else .big);
    return @bitCast(bits);
}

pub export fn __home_rt_buf_write_f64(buf_opt: ?*PackedArray, val: f64, off_raw: i64, kind: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return off_raw;
    if (off_raw < 0) return off_raw;
    const off: usize = @intCast(off_raw);
    const n: usize = @intCast(buf.len);
    const is64 = (kind == 2 or kind == 3);
    const is_le = (kind == 1 or kind == 3);
    const width: usize = if (is64) 8 else 4;
    if (off + width > n) return off_raw;
    const d = buf.data orelse return off_raw;
    if (!is64) {
        var b: [4]u8 = undefined;
        const f32v: f32 = @floatCast(val);
        std.mem.writeInt(u32, &b, @bitCast(f32v), if (is_le) .little else .big);
        for (0..4) |i| d[off + i] = b[i];
        return off_raw + 4;
    }
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, @bitCast(val), if (is_le) .little else .big);
    for (0..8) |i| d[off + i] = b[i];
    return off_raw + 8;
}

pub export fn __home_rt_buf_read_i64(buf_opt: ?*const PackedArray, off_raw: i64, is_le_i: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return 0;
    if (off_raw < 0) return 0;
    const off: usize = @intCast(off_raw);
    if (off + 8 > @as(usize, @intCast(buf.len))) return 0;
    const d = buf.data orelse return 0;
    var b: [8]u8 = undefined;
    for (0..8) |i| b[i] = @truncate(d[off + i]);
    return @bitCast(std.mem.readInt(u64, &b, if (is_le_i != 0) .little else .big));
}

pub export fn __home_rt_buf_write_i64(buf_opt: ?*PackedArray, val: i64, off_raw: i64, is_le_i: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return off_raw;
    if (off_raw < 0) return off_raw;
    const off: usize = @intCast(off_raw);
    if (off + 8 > @as(usize, @intCast(buf.len))) return off_raw;
    const d = buf.data orelse return off_raw;
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, @bitCast(val), if (is_le_i != 0) .little else .big);
    for (0..8) |i| d[off + i] = b[i];
    return off_raw + 8;
}

extern "c" fn gethostname(name: [*]u8, len: usize) c_int;
extern "c" fn sysconf(name: c_int) c_long;

pub export fn __home_rt_os_homedir() callconv(.c) ?*SimpleStr {
    if (comptime is_windows) {
        if (envCopy("USERPROFILE")) |dir| {
            if (dir.len > 0) return dir;
        }
        var buf: [4096]u8 = undefined;
        return strCopyNursery(windows.profileDir(&buf) orelse "");
    }
    const raw = std.c.getenv("HOME") orelse return __home_rt_str_from_lit("", 0);
    return strCopyNursery(std.mem.span(raw));
}

/// The variables Node reads, in its order.
fn windowsTmpdir() ?*SimpleStr {
    for ([_][]const u8{ "TEMP", "TMP" }) |name| {
        const dir = envCopy(name) orelse continue;
        const sl = dir.slice();
        if (sl.len == 0) continue;
        // `C:\` keeps its separator.
        if (sl.len > 1 and sl[sl.len - 1] == '\\' and sl[sl.len - 2] != ':') return strCopyNursery(sl[0 .. sl.len - 1]);
        return dir;
    }
    for ([_][]const u8{ "SystemRoot", "windir" }) |name| {
        const root = envCopy(name) orelse continue;
        if (root.len == 0) continue;
        const dir = std.mem.concat(std.heap.c_allocator, u8, &.{ root.slice(), "\\temp" }) catch return null;
        defer std.heap.c_allocator.free(dir);
        return strCopyNursery(dir);
    }
    return strCopyNursery("\\temp");
}

fn stripTrailingSlashNorm(s: []const u8) ?*SimpleStr {
    if (s.len > 1 and s[s.len - 1] == '/') return strCopyNursery(s[0 .. s.len - 1]);
    return strCopyNursery(s);
}

pub export fn __home_rt_os_tmpdir() callconv(.c) ?*SimpleStr {
    if (comptime is_windows) return windowsTmpdir();
    if (std.c.getenv("TMPDIR")) |raw| {
        const sl = std.mem.span(raw);
        if (sl.len > 0) return stripTrailingSlashNorm(sl);
    }
    return strCopyNursery("/tmp");
}

pub export fn __home_rt_os_hostname() callconv(.c) ?*SimpleStr {
    if (comptime is_windows) {
        var name: [1024]u8 = undefined;
        return strCopyNursery(windows.hostname(&name) orelse "");
    }
    var buf: [256]u8 = @splat(0);
    if (gethostname(&buf, buf.len - 1) != 0) return __home_rt_str_from_lit("", 0);
    return strCopyNursery(std.mem.sliceTo(&buf, 0));
}

pub export fn __home_rt_os_parallelism() callconv(.c) i64 {
    const builtin = @import("builtin");
    if (comptime is_windows) return windows.parallelism();
    const sc_nprocs: c_int = if (builtin.os.tag == .macos) 58 else 84; // _SC_NPROCESSORS_ONLN
    const n = sysconf(sc_nprocs);
    return if (n > 0) @intCast(n) else 1;
}

fn pathToZ(p_opt: ?*const SimpleStr, zbuf: *[4096]u8) ?[*:0]const u8 {
    const sl = (p_opt orelse return null).slice();
    if (sl.len == 0 or sl.len >= zbuf.len) return null;
    // Reject embedded NUL bytes to prevent path truncation at the C syscall boundary.
    if (std.mem.indexOfScalar(u8, sl, 0) != null) return null;
    @memcpy(zbuf[0..sl.len], sl);
    zbuf[sl.len] = 0;
    return @ptrCast(zbuf);
}

fn fsThrowErrno(msg: []const u8) void {
    if (strCopyNursery(msg)) |s| {
        __home_rt_throw_simple(@intFromPtr(s));
    } else {
        __home_rt_throw_simple(Value.fromI64(1).bits());
    }
}

pub export fn __home_rt_fs_exists(p_opt: ?*const SimpleStr) callconv(.c) i64 {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return 0;
    if (comptime is_windows) return if (windows.exists(std.mem.span(zp))) 1 else 0;
    return if (std.c.access(zp, 0) == 0) 1 else 0;
}

fn fsWriteRawBytes(p_opt: ?*const SimpleStr, bytes: []const u8, append_i: i64) void {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse {
        fsThrowErrno("ERR_INVALID_ARG_VALUE: invalid path");
        return;
    };
    if (comptime is_windows) {
        const file = windows.File.openWrite(std.mem.span(zp), append_i != 0) orelse {
            fsThrowErrno("EIO: failed to open file for writing");
            return;
        };
        defer file.close();
        if (!file.writeAll(bytes)) fsThrowErrno("EIO: short write");
        return;
    }
    const flags: std.c.O = if (append_i != 0)
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }
    else
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
    const fd = std.c.open(zp, flags, @as(std.c.mode_t, 0o644));
    if (fd < 0) {
        fsThrowErrno("EIO: failed to open file for writing");
        return;
    }
    defer _ = std.c.close(fd);
    var off: usize = 0;
    while (off < bytes.len) {
        const nw = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (nw > 0) {
            off += @intCast(nw);
        } else if (nw < 0 and std.c._errno().* == @intFromEnum(std.c.E.INTR)) {
            continue;
        } else {
            fsThrowErrno("EIO: short write");
            return;
        }
    }
}

pub export fn __home_rt_fs_write_str(p_opt: ?*const SimpleStr, s_opt: ?*const SimpleStr, append_i: i64) callconv(.c) void {
    const bytes = if (s_opt) |s| s.slice() else "";
    fsWriteRawBytes(p_opt, bytes, append_i);
}

pub export fn __home_rt_fs_write_buf(p_opt: ?*const SimpleStr, arr_opt: ?*const PackedArray, append_i: i64) callconv(.c) void {
    const arr = arr_opt orelse {
        fsWriteRawBytes(p_opt, "", append_i);
        return;
    };
    const n: usize = @intCast(arr.len);
    if (n == 0) {
        fsWriteRawBytes(p_opt, "", append_i);
        return;
    }
    const d = arr.data orelse return;
    const tmp = std.heap.c_allocator.alloc(u8, n) catch return;
    defer std.heap.c_allocator.free(tmp);
    for (0..n) |i| tmp[i] = @truncate(d[i]);
    fsWriteRawBytes(p_opt, tmp, append_i);
}

/// A file open for reading. `read` gives zero at the end and null on an error.
const ReadFile = if (is_windows) struct {
    file: windows.File,

    fn open(path: [*:0]const u8) ?ReadFile {
        return .{ .file = windows.File.openRead(std.mem.span(path)) orelse return null };
    }

    fn read(self: ReadFile, buf: []u8) ?usize {
        return self.file.read(buf);
    }

    fn close(self: ReadFile) void {
        self.file.close();
    }
} else struct {
    fd: c_int,

    fn open(path: [*:0]const u8) ?ReadFile {
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        return if (fd < 0) null else .{ .fd = fd };
    }

    fn read(self: ReadFile, buf: []u8) ?usize {
        while (true) {
            const nr = std.c.read(self.fd, buf.ptr, buf.len);
            if (nr >= 0) return @intCast(nr);
            if (std.c._errno().* != @intFromEnum(std.c.E.INTR)) return null;
        }
    }

    fn close(self: ReadFile) void {
        _ = std.c.close(self.fd);
    }
};

fn fsReadAllAlloc(p_opt: ?*const SimpleStr) ?[]u8 {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse {
        fsThrowErrno("ERR_INVALID_ARG_VALUE: invalid path");
        return null;
    };
    const file = ReadFile.open(zp) orelse {
        fsThrowErrno("ENOENT: failed to open file for reading");
        return null;
    };
    defer file.close();
    var out = std.ArrayList(u8).empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const nr = file.read(&chunk) orelse {
            out.deinit(std.heap.c_allocator);
            fsThrowErrno("EIO: failed to read file");
            return null;
        };
        if (nr == 0) break;
        out.appendSlice(std.heap.c_allocator, chunk[0..nr]) catch {
            out.deinit(std.heap.c_allocator);
            return null;
        };
    }
    return out.toOwnedSlice(std.heap.c_allocator) catch {
        out.deinit(std.heap.c_allocator);
        return null;
    };
}

pub export fn __home_rt_fs_read_str(p_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const bytes = fsReadAllAlloc(p_opt) orelse return __home_rt_str_from_lit("", 0);
    defer std.heap.c_allocator.free(bytes);
    return strCopyNursery(bytes);
}

pub export fn __home_rt_fs_read_buf(p_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const bytes = fsReadAllAlloc(p_opt) orelse return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(bytes);
    const arr = __home_rt_packed_arr_new(@intCast(@max(bytes.len, 1))) orelse return null;
    for (bytes) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

/// Windows takes both separators in a path.
fn isPathSep(c: u8) bool {
    return if (comptime is_windows) windows.isSep(c) else c == '/';
}

fn makeDir(path: [*:0]const u8) void {
    if (comptime is_windows) {
        _ = windows.mkdir(std.mem.span(path));
    } else {
        _ = std.c.mkdir(path, 0o755);
    }
}

fn removeDir(path: [*:0]const u8) void {
    if (comptime is_windows) {
        _ = windows.rmdir(std.mem.span(path));
    } else {
        _ = std.c.rmdir(path);
    }
}

fn removeFile(path: [*:0]const u8) void {
    if (comptime is_windows) {
        _ = windows.unlink(std.mem.span(path));
    } else {
        _ = std.c.unlink(path);
    }
}

pub export fn __home_rt_fs_mkdir(p_opt: ?*const SimpleStr, recursive_i: i64) callconv(.c) void {
    const sl = (p_opt orelse return).slice();
    if (sl.len == 0 or sl.len >= 4096) return;
    var zbuf: [4096]u8 = undefined;
    if (recursive_i != 0) {
        for (sl, 0..) |c, i| {
            zbuf[i] = c;
            if (isPathSep(c) and i > 0) {
                zbuf[i] = 0;
                makeDir(@ptrCast(&zbuf));
                zbuf[i] = c;
            }
        }
    } else {
        @memcpy(zbuf[0..sl.len], sl);
    }
    zbuf[sl.len] = 0;
    makeDir(@ptrCast(&zbuf));
}

pub export fn __home_rt_fs_unlink(p_opt: ?*const SimpleStr) callconv(.c) void {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return;
    removeFile(zp);
}

pub export fn __home_rt_fs_rename(old_opt: ?*const SimpleStr, new_opt: ?*const SimpleStr) callconv(.c) void {
    var z1: [4096]u8 = undefined;
    var z2: [4096]u8 = undefined;
    const zp1 = pathToZ(old_opt, &z1) orelse return;
    const zp2 = pathToZ(new_opt, &z2) orelse return;
    if (comptime is_windows) {
        _ = windows.rename(std.mem.span(zp1), std.mem.span(zp2));
        return;
    }
    _ = std.c.rename(zp1, zp2);
}

pub export fn __home_rt_fs_copy_file(src_opt: ?*const SimpleStr, dst_opt: ?*const SimpleStr) callconv(.c) void {
    const bytes = fsReadAllAlloc(src_opt) orelse return;
    defer std.heap.c_allocator.free(bytes);
    fsWriteRawBytes(dst_opt, bytes, 0);
}

/// The entries of a directory without `.` and `..`. A name is valid until the next call.
const OpenDir = if (is_windows) struct {
    dir: windows.Dir,

    fn open(path: [*:0]const u8) ?OpenDir {
        return .{ .dir = windows.Dir.open(std.mem.span(path)) orelse return null };
    }

    fn next(self: *OpenDir) ?[]const u8 {
        return self.dir.next();
    }

    fn close(self: *OpenDir) void {
        self.dir.close();
    }
} else struct {
    dir: *std.c.DIR,

    fn open(path: [*:0]const u8) ?OpenDir {
        return .{ .dir = std.c.opendir(path) orelse return null };
    }

    fn next(self: *OpenDir) ?[]const u8 {
        while (std.c.readdir(self.dir)) |ent| {
            const name = std.mem.sliceTo(&ent.name, 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return name;
        }
        return null;
    }

    fn close(self: *OpenDir) void {
        _ = std.c.closedir(self.dir);
    }
};

pub export fn __home_rt_fs_readdir(p_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return __home_rt_packed_arr_new(0);
    var dir = OpenDir.open(zp) orelse return __home_rt_packed_arr_new(0);
    defer dir.close();
    const out = __home_rt_packed_arr_new(8) orelse return null;
    while (dir.next()) |name| {
        if (strCopyNursery(name)) |ss| {
            _ = __home_rt_packed_arr_push(out, @intFromPtr(ss));
        }
    }
    return out;
}

extern "c" fn realpath(path: [*:0]const u8, resolved: ?[*]u8) ?[*:0]u8;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

pub const FsStat = extern struct {
    size: i64,
    mtime_ms: f64,
    is_file: i64,
    is_dir: i64,
    is_symlink: i64,
};

const PathStat = struct { mode: u32, size: i64, mtime_sec: i64, mtime_nsec: i64 };

/// What is at a path, or at the end of its links when `follow` is set.
/// On Linux `std.c` has `statx` and no `stat`.
fn statPath(path: [*:0]const u8, follow: bool) ?PathStat {
    if (comptime is_windows) {
        const st = windows.stat(std.mem.span(path), follow) orelse return null;
        const mode: u32 = switch (st.kind) {
            .file => 0o100000,
            .directory => 0o040000,
            .symlink => 0o120000,
            .character_device => 0o020000,
        };
        return .{ .mode = mode, .size = st.size, .mtime_sec = st.mtime_sec, .mtime_nsec = st.mtime_nsec };
    }
    const flags: u32 = if (follow) 0 else std.c.AT.SYMLINK_NOFOLLOW;
    if (comptime @import("builtin").os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(std.c.AT.FDCWD, path, flags, .{ .TYPE = true, .MODE = true, .SIZE = true, .MTIME = true }, &stx) != 0) return null;
        return .{ .mode = stx.mode, .size = @intCast(stx.size), .mtime_sec = stx.mtime.sec, .mtime_nsec = stx.mtime.nsec };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, path, &st, flags) != 0) return null;
    const mtime = st.mtime();
    return .{ .mode = st.mode, .size = @intCast(st.size), .mtime_sec = @intCast(mtime.sec), .mtime_nsec = @intCast(mtime.nsec) };
}

pub export fn __home_rt_fs_stat_obj(p_opt: ?*const SimpleStr, is_lstat_i: i64) callconv(.c) ?*FsStat {
    const mem = g_nursery.alloc(@sizeOf(FsStat)) orelse return null;
    const out: *FsStat = @ptrCast(mem);
    out.* = .{ .size = 0, .mtime_ms = 0.0, .is_file = 0, .is_dir = 0, .is_symlink = 0 };
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return out;
    const st = statPath(zp, is_lstat_i == 0) orelse return out;
    const ftype = st.mode & 0o170000;
    out.size = st.size;
    out.mtime_ms = @as(f64, @floatFromInt(st.mtime_sec)) * 1000.0 + @as(f64, @floatFromInt(st.mtime_nsec)) / 1_000_000.0;
    out.is_file = if (ftype == 0o100000) 1 else 0;
    out.is_dir = if (ftype == 0o040000) 1 else 0;
    out.is_symlink = if (ftype == 0o120000) 1 else 0;
    return out;
}

pub export fn __home_rt_fs_stat_i64(st_opt: ?*const FsStat, kind: i64) callconv(.c) i64 {
    const st = st_opt orelse return 0;
    return switch (kind) {
        0 => st.size,
        1 => st.is_file,
        2 => st.is_dir,
        3 => st.is_symlink,
        else => 0,
    };
}

pub export fn __home_rt_fs_stat_mtime_ms(st_opt: ?*const FsStat) callconv(.c) f64 {
    const st = st_opt orelse return 0.0;
    return st.mtime_ms;
}

pub export fn __home_rt_fs_realpath(p_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return __home_rt_str_from_lit("", 0);
    var out_buf: [4096]u8 = undefined;
    if (comptime is_windows) return strCopyNursery(windows.realpath(std.mem.span(zp), &out_buf) orelse (p_opt.?).slice());
    const res = realpath(zp, &out_buf) orelse return strCopyNursery((p_opt.?).slice());
    return strCopyNursery(std.mem.span(res));
}

pub export fn __home_rt_fs_mkdtemp(prefix_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const sl = (prefix_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    if (sl.len + 7 >= 4096) return __home_rt_str_from_lit("", 0);
    var tmpl: [4096]u8 = undefined;
    if (comptime is_windows) return strCopyNursery(windows.mkdtemp(sl, &tmpl, fillCsprngBytes) orelse "");
    @memcpy(tmpl[0..sl.len], sl);
    @memcpy(tmpl[sl.len .. sl.len + 6], "XXXXXX");
    tmpl[sl.len + 6] = 0;
    const res = mkdtemp(@ptrCast(&tmpl)) orelse return __home_rt_str_from_lit("", 0);
    return strCopyNursery(std.mem.span(res));
}

pub export fn __home_rt_fs_rmdir(p_opt: ?*const SimpleStr) callconv(.c) void {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return;
    removeDir(zp);
}

fn fsRmTreeZ(zp: [*:0]const u8, depth: u8) void {
    if (depth >= 64) return;
    const st = statPath(zp, false) orelse return;
    if ((st.mode & 0o170000) == 0o040000) {
        if (OpenDir.open(zp)) |opened| {
            var dir = opened;
            defer dir.close();
            const base = std.mem.span(zp);
            var child_buf: [4096]u8 = undefined;
            while (dir.next()) |name| {
                const need_sep: usize = if (base.len > 0 and !isPathSep(base[base.len - 1])) 1 else 0;
                if (base.len + need_sep + name.len + 1 >= child_buf.len) continue;
                @memcpy(child_buf[0..base.len], base);
                if (need_sep == 1) child_buf[base.len] = if (is_windows) '\\' else '/';
                @memcpy(child_buf[base.len + need_sep .. base.len + need_sep + name.len], name);
                child_buf[base.len + need_sep + name.len] = 0;
                fsRmTreeZ(@ptrCast(&child_buf), depth + 1);
            }
        }
        removeDir(zp);
    } else {
        removeFile(zp);
    }
}

pub export fn __home_rt_fs_rm_recursive(p_opt: ?*const SimpleStr) callconv(.c) void {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return;
    fsRmTreeZ(zp, 0);
}

pub export fn __home_rt_path_parse_part(p_opt: ?*const SimpleStr, part_kind: i64) callconv(.c) ?*SimpleStr {
    return strCopyNursery(rt_path.parsePart(rt_path.text(p_opt), part_kind));
}

pub export fn __home_rt_path_format(
    dir_opt: ?*const SimpleStr,
    root_opt: ?*const SimpleStr,
    base_opt: ?*const SimpleStr,
    name_opt: ?*const SimpleStr,
    ext_opt: ?*const SimpleStr,
) callconv(.c) ?*SimpleStr {
    return rt_path.call(node_path.format, .{node_path.Parsed{
        .dir = rt_path.text(dir_opt),
        .root = rt_path.text(root_opt),
        .base = rt_path.text(base_opt),
        .name = rt_path.text(name_opt),
        .ext = rt_path.text(ext_opt),
    }});
}

pub export fn __home_rt_packed_arr_with(arr_opt: ?*const PackedArray, idx: i64, val: u64) callconv(.c) ?*PackedArray {
    const cloned = __home_rt_packed_arr_clone(arr_opt) orelse return null;
    const len_i: i64 = @intCast(cloned.len);
    const norm: i64 = if (idx < 0) len_i + idx else idx;
    if (norm >= 0 and norm < len_i) {
        if (cloned.data) |d| d[@intCast(norm)] = val;
    }
    return cloned;
}

pub export fn __home_rt_crypto_random_bytes(size_raw: i64) callconv(.c) ?*PackedArray {
    const n: usize = if (size_raw > 0) @intCast(size_raw) else 0;
    const arr = __home_rt_packed_arr_new(@intCast(@max(n, 1))) orelse return null;
    if (n == 0) return arr;
    var tmp: [256]u8 = undefined;
    var done: usize = 0;
    while (done < n) {
        const chunk = @min(tmp.len, n - done);
        fillCsprngBytes(tmp[0..chunk]);
        for (tmp[0..chunk]) |b| _ = __home_rt_packed_arr_push(arr, b);
        done += chunk;
    }
    return arr;
}

pub export fn __home_rt_buf_swap(buf_opt: ?*PackedArray, width_raw: i64) callconv(.c) ?*PackedArray {
    const buf = buf_opt orelse return null;
    if (width_raw != 2 and width_raw != 4 and width_raw != 8) return buf;
    const w: usize = @intCast(width_raw);
    const n: usize = @intCast(buf.len);
    const d = buf.data orelse return buf;
    var i: usize = 0;
    while (i + w <= n) : (i += w) {
        var lo: usize = 0;
        var hi: usize = w - 1;
        while (lo < hi) {
            const tmp = d[i + lo];
            d[i + lo] = d[i + hi];
            d[i + hi] = tmp;
            lo += 1;
            hi -= 1;
        }
    }
    return buf;
}

pub export fn __home_rt_buf_copy(
    src_opt: ?*const PackedArray,
    dst_opt: ?*PackedArray,
    dst_start_raw: i64,
    src_start_raw: i64,
    src_end_raw: i64,
) callconv(.c) i64 {
    const src = src_opt orelse return 0;
    const dst = dst_opt orelse return 0;
    const src_len: i64 = @intCast(src.len);
    const dst_len: i64 = @intCast(dst.len);
    const ds: i64 = if (dst_start_raw < 0) 0 else dst_start_raw;
    const ss: i64 = if (src_start_raw < 0) 0 else src_start_raw;
    const se: i64 = if (src_end_raw < 0 or src_end_raw > src_len) src_len else src_end_raw;
    if (ds >= dst_len or ss >= se) return 0;
    const count_i = @min(se - ss, dst_len - ds);
    if (count_i <= 0) return 0;
    const sd = src.data orelse return 0;
    const dd = dst.data orelse return 0;
    const cnt: usize = @intCast(count_i);
    const d0: usize = @intCast(ds);
    const s0: usize = @intCast(ss);
    if (sd == dd and d0 > s0 and d0 < s0 + cnt) {
        var k: usize = cnt;
        while (k > 0) {
            k -= 1;
            dd[d0 + k] = sd[s0 + k];
        }
    } else {
        for (0..cnt) |k| dd[d0 + k] = sd[s0 + k];
    }
    return count_i;
}

pub export fn __home_rt_buf_write_str(buf_opt: ?*PackedArray, s_opt: ?*const SimpleStr, off_raw: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return 0;
    const sl = if (s_opt) |s| s.slice() else return 0;
    const n: i64 = @intCast(buf.len);
    if (off_raw < 0 or off_raw >= n) return 0;
    const off: usize = @intCast(off_raw);
    const avail: usize = @as(usize, @intCast(n)) - off;
    const cnt = @min(sl.len, avail);
    const d = buf.data orelse return 0;
    for (0..cnt) |i| d[off + i] = sl[i];
    return @intCast(cnt);
}

fn normBufFrom(len_i: i64, from_raw: i64) usize {
    if (from_raw < 0) {
        const adj = len_i + from_raw;
        return if (adj < 0) 0 else @intCast(adj);
    }
    return if (from_raw > len_i) @intCast(len_i) else @intCast(from_raw);
}

pub export fn __home_rt_buf_index_of_byte(buf_opt: ?*const PackedArray, byte_val: i64, from_raw: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return -1;
    const n: usize = @intCast(buf.len);
    const d = buf.data orelse return -1;
    const target: u8 = @truncate(@as(u64, @bitCast(byte_val)));
    var i = normBufFrom(@intCast(n), from_raw);
    while (i < n) : (i += 1) {
        if (@as(u8, @truncate(d[i])) == target) return @intCast(i);
    }
    return -1;
}

pub export fn __home_rt_buf_index_of_str(buf_opt: ?*const PackedArray, s_opt: ?*const SimpleStr, from_raw: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return -1;
    const sl = if (s_opt) |s| s.slice() else return -1;
    const n: usize = @intCast(buf.len);
    const start = normBufFrom(@intCast(n), from_raw);
    if (sl.len == 0) return @intCast(start);
    if (start + sl.len > n) return -1;
    const d = buf.data orelse return -1;
    var i = start;
    while (i + sl.len <= n) : (i += 1) {
        var ok = true;
        for (sl, 0..) |b, j| {
            if (@as(u8, @truncate(d[i + j])) != b) {
                ok = false;
                break;
            }
        }
        if (ok) return @intCast(i);
    }
    return -1;
}

pub export fn __home_rt_buf_index_of_buf(buf_opt: ?*const PackedArray, needle_opt: ?*const PackedArray, from_raw: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return -1;
    const needle = needle_opt orelse return -1;
    const n: usize = @intCast(buf.len);
    const m: usize = @intCast(needle.len);
    const start = normBufFrom(@intCast(n), from_raw);
    if (m == 0) return @intCast(start);
    if (start + m > n) return -1;
    const d = buf.data orelse return -1;
    const nd = needle.data orelse return -1;
    var i = start;
    while (i + m <= n) : (i += 1) {
        var ok = true;
        for (0..m) |j| {
            if (@as(u8, @truncate(d[i + j])) != @as(u8, @truncate(nd[j]))) {
                ok = false;
                break;
            }
        }
        if (ok) return @intCast(i);
    }
    return -1;
}

extern "c" fn symlink(target: [*:0]const u8, linkpath: [*:0]const u8) c_int;
extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
extern "c" fn chmod(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn truncate(path: [*:0]const u8, length: i64) c_int;
extern "c" fn getpid() c_int;
extern "c" fn getppid() c_int;
extern "c" fn sysctlbyname(name: [*:0]const u8, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*const anyopaque, newlen: usize) c_int;

pub export fn __home_rt_fs_symlink(target_opt: ?*const SimpleStr, link_opt: ?*const SimpleStr) callconv(.c) void {
    var z1: [4096]u8 = undefined;
    var z2: [4096]u8 = undefined;
    const zp1 = pathToZ(target_opt, &z1) orelse return;
    const zp2 = pathToZ(link_opt, &z2) orelse return;
    if (comptime is_windows) {
        _ = windows.symlink(std.mem.span(zp1), std.mem.span(zp2));
        return;
    }
    _ = symlink(zp1, zp2);
}

pub export fn __home_rt_fs_readlink(p_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return __home_rt_str_from_lit("", 0);
    var out_buf: [4096]u8 = undefined;
    if (comptime is_windows) return strCopyNursery(windows.readlink(std.mem.span(zp), &out_buf) orelse "");
    const n = readlink(zp, &out_buf, out_buf.len);
    if (n <= 0) return __home_rt_str_from_lit("", 0);
    return strCopyNursery(out_buf[0..@intCast(n)]);
}

pub export fn __home_rt_fs_chmod(p_opt: ?*const SimpleStr, mode_raw: i64) callconv(.c) void {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return;
    if (comptime is_windows) {
        _ = windows.chmod(std.mem.span(zp), @truncate(@as(u64, @bitCast(mode_raw))));
        return;
    }
    _ = chmod(zp, @truncate(@as(u64, @bitCast(mode_raw))));
}

pub export fn __home_rt_fs_truncate(p_opt: ?*const SimpleStr, len_raw: i64) callconv(.c) void {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return;
    if (comptime is_windows) {
        _ = windows.truncate(std.mem.span(zp), @max(len_raw, 0));
        return;
    }
    _ = truncate(zp, if (len_raw < 0) 0 else len_raw);
}

pub export fn __home_rt_os_endianness() callconv(.c) ?*SimpleStr {
    const builtin = @import("builtin");
    return if (builtin.cpu.arch.endian() == .little)
        __home_rt_str_from_lit("LE", 2)
    else
        __home_rt_str_from_lit("BE", 2);
}

pub export fn __home_rt_os_type() callconv(.c) ?*SimpleStr {
    const builtin = @import("builtin");
    const s: []const u8 = switch (builtin.os.tag) {
        .macos => "Darwin",
        .linux => "Linux",
        .windows => "Windows_NT",
        else => "Unix",
    };
    return __home_rt_str_from_lit(s.ptr, s.len);
}

pub export fn __home_rt_os_totalmem() callconv(.c) i64 {
    const builtin = @import("builtin");
    if (builtin.os.tag == .macos) {
        var mem: u64 = 0;
        var sz: usize = @sizeOf(u64);
        if (sysctlbyname("hw.memsize", &mem, &sz, null, 0) == 0) {
            return @intCast(@min(mem, @as(u64, std.math.maxInt(i64))));
        }
        return 0;
    }
    if (comptime is_windows) return windows.totalMemory();
    const pages = sysconf(85); // _SC_PHYS_PAGES on Linux
    const pgsz = sysconf(30); // _SC_PAGESIZE on Linux
    if (pages > 0 and pgsz > 0) return @as(i64, @intCast(pages)) * @as(i64, @intCast(pgsz));
    return 0;
}

pub export fn __home_rt_process_pid() callconv(.c) i64 {
    if (comptime is_windows) return windows.pid();
    return @intCast(getpid());
}

pub export fn __home_rt_process_ppid() callconv(.c) i64 {
    if (comptime is_windows) return windows.parentPid();
    return @intCast(getppid());
}

pub export fn __home_rt_buf_from_ab(ab_opt: ?*const ByteBuf) callconv(.c) ?*PackedArray {
    const ab = ab_opt orelse return __home_rt_packed_arr_new(0);
    const n: usize = @intCast(ab.len);
    const arr = __home_rt_packed_arr_new(@intCast(@max(n, 1))) orelse return null;
    if (n > 0) {
        if (ab.data) |src| {
            for (src[0..n]) |b| _ = __home_rt_packed_arr_push(arr, b);
        }
    }
    return arr;
}

fn crc32UpdateBytes(bytes: []const u8, init_val: i64, has_init: i64) i64 {
    var h = std.hash.Crc32.init();
    if (has_init != 0) {
        const init_u: u32 = @truncate(@as(u64, @bitCast(init_val)));
        h.crc = ~init_u;
    }
    h.update(bytes);
    return @intCast(h.final());
}

pub export fn __home_rt_zlib_crc32_str(s_opt: ?*const SimpleStr, init_val: i64, has_init: i64) callconv(.c) i64 {
    const bytes = if (s_opt) |s| s.slice() else "";
    return crc32UpdateBytes(bytes, init_val, has_init);
}

pub export fn __home_rt_zlib_crc32_buf(buf_opt: ?*const PackedArray, init_val: i64, has_init: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return crc32UpdateBytes("", init_val, has_init);
    const n: usize = @intCast(buf.len);
    if (n == 0) return crc32UpdateBytes("", init_val, has_init);
    const d = buf.data orelse return crc32UpdateBytes("", init_val, has_init);
    const tmp = std.heap.c_allocator.alloc(u8, n) catch return 0;
    defer std.heap.c_allocator.free(tmp);
    for (0..n) |i| tmp[i] = @truncate(d[i]);
    return crc32UpdateBytes(tmp, init_val, has_init);
}

fn zlibContainer(kind: i64) std.compress.flate.Container {
    return switch (kind) {
        0 => .gzip,
        1 => .zlib,
        else => .raw,
    };
}

fn zlibCompressSlice(bytes: []const u8, kind: i64) ?*PackedArray {
    var aw = std.Io.Writer.Allocating.init(std.heap.c_allocator);
    defer aw.deinit();
    const win = std.heap.c_allocator.alloc(u8, std.compress.flate.max_window_len) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(win);
    aw.writer.ensureUnusedCapacity(64) catch return __home_rt_packed_arr_new(0);
    var comp = std.compress.flate.Compress.init(&aw.writer, win, zlibContainer(kind), .default) catch return __home_rt_packed_arr_new(0);
    comp.writer.writeAll(bytes) catch return __home_rt_packed_arr_new(0);
    comp.finish() catch return __home_rt_packed_arr_new(0);
    const out_bytes = aw.written();
    const arr = __home_rt_packed_arr_new(@intCast(@max(out_bytes.len, 1))) orelse return null;
    for (out_bytes) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

pub export fn __home_rt_zlib_compress_str(s_opt: ?*const SimpleStr, kind: i64) callconv(.c) ?*PackedArray {
    const bytes = if (s_opt) |s| s.slice() else "";
    return zlibCompressSlice(bytes, kind);
}

pub export fn __home_rt_zlib_compress_buf(buf_opt: ?*const PackedArray, kind: i64) callconv(.c) ?*PackedArray {
    const buf = buf_opt orelse return zlibCompressSlice("", kind);
    const n: usize = @intCast(buf.len);
    if (n == 0) return zlibCompressSlice("", kind);
    const d = buf.data orelse return zlibCompressSlice("", kind);
    const tmp = std.heap.c_allocator.alloc(u8, n) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(tmp);
    for (0..n) |i| tmp[i] = @truncate(d[i]);
    return zlibCompressSlice(tmp, kind);
}

pub export fn __home_rt_zlib_decompress_buf(buf_opt: ?*const PackedArray, kind: i64) callconv(.c) ?*PackedArray {
    const buf = buf_opt orelse return __home_rt_packed_arr_new(0);
    const n: usize = @intCast(buf.len);
    if (n == 0) return __home_rt_packed_arr_new(0);
    const d = buf.data orelse return __home_rt_packed_arr_new(0);
    const tmp = std.heap.c_allocator.alloc(u8, n) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(tmp);
    for (0..n) |i| tmp[i] = @truncate(d[i]);
    var reader = std.Io.Reader.fixed(tmp);
    const win = std.heap.c_allocator.alloc(u8, std.compress.flate.max_window_len) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(win);
    var decomp = std.compress.flate.Decompress.init(&reader, zlibContainer(kind), win);
    const out_bytes = decomp.reader.allocRemaining(std.heap.c_allocator, .unlimited) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(out_bytes);
    const arr = __home_rt_packed_arr_new(@intCast(@max(out_bytes.len, 1))) orelse return null;
    for (out_bytes) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

pub export fn __home_rt_crypto_pbkdf2(
    pass_opt: ?*const SimpleStr,
    salt_opt: ?*const SimpleStr,
    iters_raw: i64,
    keylen_raw: i64,
    alg_id: i64,
) callconv(.c) ?*PackedArray {
    const klen: usize = if (keylen_raw > 0) @intCast(keylen_raw) else 0;
    if (klen == 0 or iters_raw <= 0) return __home_rt_packed_arr_new(0);
    const pass = if (pass_opt) |s| s.slice() else "";
    const salt = if (salt_opt) |s| s.slice() else "";
    const rounds: u32 = @intCast(@min(iters_raw, std.math.maxInt(u32)));
    const dk = std.heap.c_allocator.alloc(u8, klen) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(dk);
    const hmac = std.crypto.auth.hmac;
    switch (alg_id) {
        1 => std.crypto.pwhash.pbkdf2(dk, pass, salt, rounds, hmac.sha2.HmacSha512) catch return __home_rt_packed_arr_new(0),
        2 => std.crypto.pwhash.pbkdf2(dk, pass, salt, rounds, hmac.sha2.HmacSha384) catch return __home_rt_packed_arr_new(0),
        3 => std.crypto.pwhash.pbkdf2(dk, pass, salt, rounds, hmac.HmacSha1) catch return __home_rt_packed_arr_new(0),
        else => std.crypto.pwhash.pbkdf2(dk, pass, salt, rounds, hmac.sha2.HmacSha256) catch return __home_rt_packed_arr_new(0),
    }
    const arr = __home_rt_packed_arr_new(@intCast(@max(klen, 1))) orelse return null;
    for (dk) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

pub export fn __home_rt_crypto_hkdf(
    alg_id: i64,
    ikm_opt: ?*const SimpleStr,
    salt_opt: ?*const SimpleStr,
    info_opt: ?*const SimpleStr,
    keylen_raw: i64,
) callconv(.c) ?*ByteBuf {
    const klen: usize = if (keylen_raw > 0) @intCast(keylen_raw) else 0;
    const out = __home_rt_ab_new(@intCast(klen)) orelse return null;
    if (klen == 0) return out;
    const dst = (out.data orelse return out)[0..klen];
    const ikm = if (ikm_opt) |s| s.slice() else "";
    const salt = if (salt_opt) |s| s.slice() else "";
    const info = if (info_opt) |s| s.slice() else "";
    const hkdf = std.crypto.kdf.hkdf;
    switch (alg_id) {
        1 => {
            const H = hkdf.Hkdf(std.crypto.auth.hmac.sha2.HmacSha512);
            H.expand(dst, info, H.extract(salt, ikm));
        },
        2 => {
            const H = hkdf.Hkdf(std.crypto.auth.hmac.sha2.HmacSha384);
            H.expand(dst, info, H.extract(salt, ikm));
        },
        3 => {
            const H = hkdf.Hkdf(std.crypto.auth.hmac.HmacSha1);
            H.expand(dst, info, H.extract(salt, ikm));
        },
        else => {
            const H = hkdf.HkdfSha256;
            H.expand(dst, info, H.extract(salt, ikm));
        },
    }
    return out;
}

fn normBufLastFrom(len_i: i64, m_i: i64, from_raw: i64, has_from: i64) i64 {
    const max_start = len_i - m_i;
    if (max_start < 0) return -1;
    if (has_from == 0) return max_start;
    var f = from_raw;
    if (f < 0) f = len_i + f;
    if (f < 0) return -1;
    return if (f > max_start) max_start else f;
}

pub export fn __home_rt_buf_last_index_of_byte(buf_opt: ?*const PackedArray, byte_val: i64, from_raw: i64, has_from: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return -1;
    const n: i64 = @intCast(buf.len);
    const start_i = normBufLastFrom(n, 1, from_raw, has_from);
    if (start_i < 0) return -1;
    const d = buf.data orelse return -1;
    const target: u8 = @truncate(@as(u64, @bitCast(byte_val)));
    var i: usize = @intCast(start_i);
    while (true) {
        if (@as(u8, @truncate(d[i])) == target) return @intCast(i);
        if (i == 0) break;
        i -= 1;
    }
    return -1;
}

pub export fn __home_rt_buf_last_index_of_str(buf_opt: ?*const PackedArray, s_opt: ?*const SimpleStr, from_raw: i64, has_from: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return -1;
    const sl = if (s_opt) |s| s.slice() else return -1;
    const n: i64 = @intCast(buf.len);
    const m: i64 = @intCast(sl.len);
    const start_i = normBufLastFrom(n, m, from_raw, has_from);
    if (start_i < 0) return -1;
    if (sl.len == 0) return start_i;
    const d = buf.data orelse return -1;
    var i: usize = @intCast(start_i);
    while (true) {
        var ok = true;
        for (sl, 0..) |b, j| {
            if (@as(u8, @truncate(d[i + j])) != b) {
                ok = false;
                break;
            }
        }
        if (ok) return @intCast(i);
        if (i == 0) break;
        i -= 1;
    }
    return -1;
}

pub export fn __home_rt_buf_last_index_of_buf(buf_opt: ?*const PackedArray, needle_opt: ?*const PackedArray, from_raw: i64, has_from: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return -1;
    const needle = needle_opt orelse return -1;
    const n: i64 = @intCast(buf.len);
    const m: i64 = @intCast(needle.len);
    const start_i = normBufLastFrom(n, m, from_raw, has_from);
    if (start_i < 0) return -1;
    if (needle.len == 0) return start_i;
    const d = buf.data orelse return -1;
    const nd = needle.data orelse return -1;
    var i: usize = @intCast(start_i);
    while (true) {
        var ok = true;
        for (0..@intCast(m)) |j| {
            if (@as(u8, @truncate(d[i + j])) != @as(u8, @truncate(nd[j]))) {
                ok = false;
                break;
            }
        }
        if (ok) return @intCast(i);
        if (i == 0) break;
        i -= 1;
    }
    return -1;
}

pub export fn __home_rt_buf_read_var_int(buf_opt: ?*const PackedArray, off_raw: i64, blen_raw: i64, flags: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return 0;
    if (off_raw < 0 or blen_raw < 1 or blen_raw > 6) return 0;
    const off: usize = @intCast(off_raw);
    const blen: usize = @intCast(blen_raw);
    if (off + blen > @as(usize, @intCast(buf.len))) return 0;
    const d = buf.data orelse return 0;
    const is_le = (flags & 1) != 0;
    const is_signed = (flags & 2) != 0;
    var acc: u64 = 0;
    if (is_le) {
        var k: usize = blen;
        while (k > 0) {
            k -= 1;
            acc = (acc << 8) | @as(u8, @truncate(d[off + k]));
        }
    } else {
        for (0..blen) |k| {
            acc = (acc << 8) | @as(u8, @truncate(d[off + k]));
        }
    }
    if (is_signed) {
        const shift: u6 = @intCast(64 - blen * 8);
        return (@as(i64, @bitCast(acc << shift))) >> shift;
    }
    return @intCast(acc);
}

pub export fn __home_rt_buf_write_var_int(buf_opt: ?*PackedArray, val: i64, off_raw: i64, blen_raw: i64, flags: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return 0;
    if (off_raw < 0 or blen_raw < 1 or blen_raw > 6) return 0;
    const off: usize = @intCast(off_raw);
    const blen: usize = @intCast(blen_raw);
    if (off + blen > @as(usize, @intCast(buf.len))) return 0;
    const d = buf.data orelse return 0;
    const u: u64 = @bitCast(val);
    const is_le = (flags & 1) != 0;
    if (is_le) {
        for (0..blen) |k| {
            d[off + k] = (u >> @intCast(k * 8)) & 0xFF;
        }
    } else {
        for (0..blen) |k| {
            d[off + blen - 1 - k] = (u >> @intCast(k * 8)) & 0xFF;
        }
    }
    return @intCast(off + blen);
}

pub export fn __home_rt_buf_byte_length(s_opt: ?*const SimpleStr, enc: i64) callconv(.c) i64 {
    const sl = if (s_opt) |s| s.slice() else return 0;
    switch (enc) {
        1, 2 => {
            // Count UTF-16 code units: 4-byte UTF-8 sequences = 2 units (surrogate pair), others = 1.
            var units: usize = 0;
            var i: usize = 0;
            while (i < sl.len) {
                const b = sl[i];
                if (b < 0x80) {
                    units += 1;
                    i += 1;
                } else if ((b & 0xE0) == 0xC0) {
                    units += 1;
                    i += @min(2, sl.len - i);
                } else if ((b & 0xF0) == 0xE0) {
                    units += 1;
                    i += @min(3, sl.len - i);
                } else if ((b & 0xF8) == 0xF0) {
                    units += 2;
                    i += @min(4, sl.len - i);
                } else {
                    units += 1;
                    i += 1;
                }
            }
            return @intCast(if (enc == 2) units * 2 else units);
        },
        3 => return @intCast(sl.len / 2), // hex
        4 => {
            // base64 / base64url: strip up to 2 trailing '=' padding chars
            var n = sl.len;
            if (n > 0 and sl[n - 1] == '=') n -= 1;
            if (n > 0 and sl[n - 1] == '=') n -= 1;
            return @intCast((n * 3) >> 2);
        },
        else => return @intCast(sl.len), // utf8
    }
}

fn hashBytesToBuf(alg: i64, bytes: []const u8) ?*PackedArray {
    var digest_buf: [64]u8 = undefined;
    const dlen: usize = switch (alg) {
        1 => blk: {
            var d: [64]u8 = undefined;
            std.crypto.hash.sha2.Sha512.hash(bytes, &d, .{});
            @memcpy(digest_buf[0..64], &d);
            break :blk 64;
        },
        2 => blk: {
            var d: [48]u8 = undefined;
            std.crypto.hash.sha2.Sha384.hash(bytes, &d, .{});
            @memcpy(digest_buf[0..48], &d);
            break :blk 48;
        },
        3 => blk: {
            var d: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(bytes, &d, .{});
            @memcpy(digest_buf[0..20], &d);
            break :blk 20;
        },
        4 => blk: {
            var d: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(bytes, &d, .{});
            @memcpy(digest_buf[0..16], &d);
            break :blk 16;
        },
        else => blk: {
            var d: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
            @memcpy(digest_buf[0..32], &d);
            break :blk 32;
        },
    };
    const arr = __home_rt_packed_arr_new(@intCast(dlen)) orelse return null;
    for (digest_buf[0..dlen]) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

pub export fn __home_rt_crypto_hash_raw_str(alg: i64, s_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const data = if (s_opt) |s| s.slice() else "";
    return hashBytesToBuf(alg, data);
}

pub export fn __home_rt_crypto_hash_raw_buf(alg: i64, buf_opt: ?*const PackedArray) callconv(.c) ?*PackedArray {
    const buf = buf_opt orelse return hashBytesToBuf(alg, "");
    const n: usize = @intCast(buf.len);
    if (n == 0) return hashBytesToBuf(alg, "");
    const d = buf.data orelse return hashBytesToBuf(alg, "");
    const tmp = std.heap.c_allocator.alloc(u8, n) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(tmp);
    for (0..n) |i| tmp[i] = @truncate(d[i]);
    return hashBytesToBuf(alg, tmp);
}

pub export fn __home_rt_crypto_hash_fmt_buf(alg: i64, enc: i64, buf_opt: ?*const PackedArray) callconv(.c) ?*SimpleStr {
    const raw = __home_rt_crypto_hash_raw_buf(alg, buf_opt) orelse return __home_rt_str_from_lit("", 0);
    const n: usize = @intCast(raw.len);
    var d_bytes: [64]u8 = undefined;
    const cnt = @min(n, 64);
    if (raw.data) |rd| {
        for (0..cnt) |i| d_bytes[i] = @truncate(rd[i]);
    }
    return formatDigestBytes(d_bytes[0..cnt], enc);
}

pub export fn __home_rt_crypto_scrypt(
    pass_opt: ?*const SimpleStr,
    salt_opt: ?*const SimpleStr,
    keylen_raw: i64,
    n_raw: i64,
    r_raw: i64,
    p_raw: i64,
) callconv(.c) ?*PackedArray {
    if (keylen_raw <= 0 or keylen_raw > 65536) return __home_rt_packed_arr_new(0);
    const klen: usize = @intCast(keylen_raw);
    const n_val: u64 = if (n_raw <= 1) 16384 else @intCast(n_raw);
    if ((n_val & (n_val - 1)) != 0) return __home_rt_packed_arr_new(0);
    const ln: u6 = @intCast(@ctz(n_val));
    const r_val: u30 = if (r_raw <= 0) 8 else @intCast(@min(r_raw, 1024));
    const p_val: u30 = if (p_raw <= 0) 1 else @intCast(@min(p_raw, 1024));
    const pass = if (pass_opt) |s| s.slice() else "";
    const salt = if (salt_opt) |s| s.slice() else "";
    const out = std.heap.c_allocator.alloc(u8, klen) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(out);
    std.crypto.pwhash.scrypt.kdf(std.heap.c_allocator, out, pass, salt, .{ .ln = ln, .r = r_val, .p = p_val }) catch return __home_rt_packed_arr_new(0);
    const arr = __home_rt_packed_arr_new(@intCast(klen)) orelse return null;
    for (out) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn utimes(path: [*:0]const u8, times: *const [2]std.c.timeval) c_int;

pub export fn __home_rt_fs_access(p_opt: ?*const SimpleStr, mode_raw: i64) callconv(.c) i64 {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return -1;
    if (comptime is_windows) return if (windows.access(std.mem.span(zp), mode_raw & 2 != 0)) 0 else -1;
    return if (access(zp, @intCast(mode_raw)) == 0) 0 else -1;
}

pub export fn __home_rt_fs_utimes(p_opt: ?*const SimpleStr, atime_s: f64, mtime_s: f64) callconv(.c) void {
    var zbuf: [4096]u8 = undefined;
    const zp = pathToZ(p_opt, &zbuf) orelse return;
    if (comptime is_windows) {
        _ = windows.utimes(std.mem.span(zp), atime_s, mtime_s);
        return;
    }
    const a_sec_f = @floor(atime_s);
    const m_sec_f = @floor(mtime_s);
    const tv = [2]std.c.timeval{
        .{ .sec = @intFromFloat(a_sec_f), .usec = @intFromFloat((atime_s - a_sec_f) * 1_000_000.0) },
        .{ .sec = @intFromFloat(m_sec_f), .usec = @intFromFloat((mtime_s - m_sec_f) * 1_000_000.0) },
    };
    _ = utimes(zp, &tv);
}

pub export fn __home_rt_os_release() callconv(.c) ?*SimpleStr {
    if (comptime is_windows) {
        var buf: [64]u8 = undefined;
        return strCopyNursery(windows.release(&buf));
    }
    const u = std.posix.uname();
    return strCopyNursery(std.mem.sliceTo(&u.release, 0));
}

pub export fn __home_rt_os_machine() callconv(.c) ?*SimpleStr {
    if (comptime is_windows) {
        return strCopyNursery(windows.machine());
    }
    const u = std.posix.uname();
    return strCopyNursery(std.mem.sliceTo(&u.machine, 0));
}

pub export fn __home_rt_os_uptime() callconv(.c) i64 {
    const builtin = @import("builtin");
    if (builtin.os.tag == .macos) {
        var bt: std.c.timeval = .{ .sec = 0, .usec = 0 };
        var sz: usize = @sizeOf(std.c.timeval);
        if (sysctlbyname("kern.boottime", &bt, &sz, null, 0) == 0) {
            var now_ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
            if (std.c.clock_gettime(.REALTIME, &now_ts) == 0 and now_ts.sec > bt.sec) {
                return @intCast(now_ts.sec - bt.sec);
            }
        }
        return 0;
    }
    if (comptime is_windows) return windows.uptimeSeconds();
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    if (std.c.clock_gettime(.MONOTONIC, &ts) == 0 and ts.sec > 0) return @intCast(ts.sec);
    return 0;
}

extern "c" fn getloadavg(loadavg: [*]f64, nelem: c_int) c_int;

pub export fn __home_rt_os_version() callconv(.c) ?*SimpleStr {
    if (comptime is_windows) {
        var buf: [1024]u8 = undefined;
        return strCopyNursery(windows.version(&buf));
    }
    const u = std.posix.uname();
    return strCopyNursery(std.mem.sliceTo(&u.version, 0));
}

pub export fn __home_rt_os_loadavg() callconv(.c) ?*PackedArray {
    var av = [3]f64{ 0.0, 0.0, 0.0 };
    // Windows keeps no load average, and Node reports zeros there.
    if (comptime !is_windows) _ = getloadavg(&av, 3);
    const arr = __home_rt_packed_arr_new(3) orelse return null;
    for (av) |v| _ = __home_rt_packed_arr_push(arr, @bitCast(v));
    return arr;
}

pub const AotAeadCtx = struct {
    alg: u8, // 0=aes-256-gcm, 1=aes-128-gcm, 2=chacha20-poly1305, 3=aes-256-cbc, 4=aes-128-cbc, 5=aes-256-ctr, 6=aes-128-ctr
    is_decipher: bool,
    key: [32]u8 = @splat(0),
    iv: [16]u8 = @splat(0),
    tag: [16]u8 = @splat(0),
    has_tag: bool = false,
    auth_failed: bool = false,
    aad: std.ArrayListUnmanaged(u8) = .empty,
    buf: std.ArrayListUnmanaged(u8) = .empty,
};

fn copyPackedBytes(arr_opt: ?*const PackedArray, dst: []u8) void {
    const arr = arr_opt orelse return;
    const d = arr.data orelse return;
    const cnt = @min(@as(usize, @intCast(arr.len)), dst.len);
    for (0..cnt) |i| dst[i] = @truncate(d[i]);
}

pub export fn __home_rt_crypto_aead_new(alg: i64, is_decipher: i64, key_opt: ?*const PackedArray, iv_opt: ?*const PackedArray) callconv(.c) ?*AotAeadCtx {
    const ctx = std.heap.c_allocator.create(AotAeadCtx) catch return null;
    ctx.* = .{
        .alg = @truncate(@as(u64, @bitCast(alg))),
        .is_decipher = (is_decipher != 0),
    };
    copyPackedBytes(key_opt, &ctx.key);
    copyPackedBytes(iv_opt, &ctx.iv);
    return ctx;
}

pub export fn __home_rt_crypto_aead_set_aad_buf(ctx_opt: ?*AotAeadCtx, aad_opt: ?*const PackedArray) callconv(.c) ?*AotAeadCtx {
    const ctx = ctx_opt orelse return null;
    const aad = aad_opt orelse return ctx;
    const d = aad.data orelse return ctx;
    const n: usize = @intCast(aad.len);
    ctx.aad.ensureUnusedCapacity(std.heap.c_allocator, n) catch return ctx;
    for (0..n) |i| ctx.aad.appendAssumeCapacity(@truncate(d[i]));
    return ctx;
}

pub export fn __home_rt_crypto_aead_set_aad_str(ctx_opt: ?*AotAeadCtx, s_opt: ?*const SimpleStr) callconv(.c) ?*AotAeadCtx {
    const ctx = ctx_opt orelse return null;
    const sl = if (s_opt) |s| s.slice() else return ctx;
    ctx.aad.appendSlice(std.heap.c_allocator, sl) catch {};
    return ctx;
}

pub export fn __home_rt_crypto_aead_set_tag(ctx_opt: ?*AotAeadCtx, tag_opt: ?*const PackedArray) callconv(.c) ?*AotAeadCtx {
    const ctx = ctx_opt orelse return null;
    copyPackedBytes(tag_opt, &ctx.tag);
    ctx.has_tag = true;
    return ctx;
}

pub export fn __home_rt_crypto_aead_update_buf(ctx_opt: ?*AotAeadCtx, data_opt: ?*const PackedArray) callconv(.c) ?*PackedArray {
    if (ctx_opt) |ctx| {
        if (data_opt) |arr| {
            if (arr.data) |d| {
                const n: usize = @intCast(arr.len);
                if (ctx.buf.ensureUnusedCapacity(std.heap.c_allocator, n)) |_| {
                    for (0..n) |i| ctx.buf.appendAssumeCapacity(@truncate(d[i]));
                } else |_| {}
            }
        }
    }
    return __home_rt_packed_arr_new(0);
}

pub export fn __home_rt_crypto_aead_update_str(ctx_opt: ?*AotAeadCtx, s_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    if (ctx_opt) |ctx| {
        if (s_opt) |s| {
            ctx.buf.appendSlice(std.heap.c_allocator, s.slice()) catch {};
        }
    }
    return __home_rt_packed_arr_new(0);
}

fn ctrIncBe128(ctr: *[16]u8) void {
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        const sum = @addWithOverflow(ctr[i], 1);
        ctr[i] = sum[0];
        if (sum[1] == 0) break;
    }
}

pub export fn __home_rt_crypto_aead_final(ctx_opt: ?*AotAeadCtx) callconv(.c) ?*PackedArray {
    const ctx = ctx_opt orelse return __home_rt_packed_arr_new(0);
    const in_bytes = ctx.buf.items;
    const aad_bytes = ctx.aad.items;
    // AES-256-CBC (3) & AES-128-CBC (4) with PKCS#7 padding
    if (ctx.alg == 3 or ctx.alg == 4) {
        const is_128 = (ctx.alg == 4);
        if (!ctx.is_decipher) {
            const pad: usize = 16 - (in_bytes.len % 16);
            const total = in_bytes.len + pad;
            const out = std.heap.c_allocator.alloc(u8, total) catch return __home_rt_packed_arr_new(0);
            defer std.heap.c_allocator.free(out);
            var prev = ctx.iv;
            var off: usize = 0;
            if (is_128) {
                var k16: [16]u8 = undefined;
                @memcpy(&k16, ctx.key[0..16]);
                const enc = std.crypto.core.aes.Aes128.initEnc(k16);
                while (off < total) : (off += 16) {
                    var blk: [16]u8 = undefined;
                    for (0..16) |j| {
                        const b: u8 = if (off + j < in_bytes.len) in_bytes[off + j] else @intCast(pad);
                        blk[j] = b ^ prev[j];
                    }
                    var ct_blk: [16]u8 = undefined;
                    enc.encrypt(&ct_blk, &blk);
                    @memcpy(out[off .. off + 16], &ct_blk);
                    prev = ct_blk;
                }
            } else {
                const enc = std.crypto.core.aes.Aes256.initEnc(ctx.key);
                while (off < total) : (off += 16) {
                    var blk: [16]u8 = undefined;
                    for (0..16) |j| {
                        const b: u8 = if (off + j < in_bytes.len) in_bytes[off + j] else @intCast(pad);
                        blk[j] = b ^ prev[j];
                    }
                    var ct_blk: [16]u8 = undefined;
                    enc.encrypt(&ct_blk, &blk);
                    @memcpy(out[off .. off + 16], &ct_blk);
                    prev = ct_blk;
                }
            }
            const arr = __home_rt_packed_arr_new(@intCast(@max(out.len, 1))) orelse return null;
            for (out) |b| _ = __home_rt_packed_arr_push(arr, b);
            return arr;
        } else {
            if (in_bytes.len == 0 or (in_bytes.len % 16) != 0) {
                ctx.auth_failed = true;
                return __home_rt_packed_arr_new(0);
            }
            const out = std.heap.c_allocator.alloc(u8, in_bytes.len) catch return __home_rt_packed_arr_new(0);
            defer std.heap.c_allocator.free(out);
            var prev = ctx.iv;
            var off: usize = 0;
            if (is_128) {
                var k16: [16]u8 = undefined;
                @memcpy(&k16, ctx.key[0..16]);
                const dec = std.crypto.core.aes.Aes128.initDec(k16);
                while (off < in_bytes.len) : (off += 16) {
                    var ct_blk: [16]u8 = undefined;
                    @memcpy(&ct_blk, in_bytes[off .. off + 16]);
                    var pt_blk: [16]u8 = undefined;
                    dec.decrypt(&pt_blk, &ct_blk);
                    for (0..16) |j| out[off + j] = pt_blk[j] ^ prev[j];
                    prev = ct_blk;
                }
            } else {
                const dec = std.crypto.core.aes.Aes256.initDec(ctx.key);
                while (off < in_bytes.len) : (off += 16) {
                    var ct_blk: [16]u8 = undefined;
                    @memcpy(&ct_blk, in_bytes[off .. off + 16]);
                    var pt_blk: [16]u8 = undefined;
                    dec.decrypt(&pt_blk, &ct_blk);
                    for (0..16) |j| out[off + j] = pt_blk[j] ^ prev[j];
                    prev = ct_blk;
                }
            }
            const pad_b = out[out.len - 1];
            if (pad_b == 0 or pad_b > 16 or pad_b > out.len) {
                ctx.auth_failed = true;
                return __home_rt_packed_arr_new(0);
            }
            const pad: usize = pad_b;
            for (out[out.len - pad ..]) |b| {
                if (b != pad_b) {
                    ctx.auth_failed = true;
                    return __home_rt_packed_arr_new(0);
                }
            }
            const pt_len = out.len - pad;
            const arr = __home_rt_packed_arr_new(@intCast(@max(pt_len, 1))) orelse return null;
            for (out[0..pt_len]) |b| _ = __home_rt_packed_arr_push(arr, b);
            return arr;
        }
    }
    // AES-256-CTR (5) & AES-128-CTR (6) (encrypt and decrypt are identical keystream XOR)
    if (ctx.alg == 5 or ctx.alg == 6) {
        const out = std.heap.c_allocator.alloc(u8, in_bytes.len) catch return __home_rt_packed_arr_new(0);
        defer std.heap.c_allocator.free(out);
        var ctr = ctx.iv;
        var off: usize = 0;
        if (ctx.alg == 6) {
            var k16: [16]u8 = undefined;
            @memcpy(&k16, ctx.key[0..16]);
            const enc = std.crypto.core.aes.Aes128.initEnc(k16);
            while (off < in_bytes.len) {
                var ks: [16]u8 = undefined;
                enc.encrypt(&ks, &ctr);
                ctrIncBe128(&ctr);
                const chunk = @min(16, in_bytes.len - off);
                for (0..chunk) |j| out[off + j] = in_bytes[off + j] ^ ks[j];
                off += chunk;
            }
        } else {
            const enc = std.crypto.core.aes.Aes256.initEnc(ctx.key);
            while (off < in_bytes.len) {
                var ks: [16]u8 = undefined;
                enc.encrypt(&ks, &ctr);
                ctrIncBe128(&ctr);
                const chunk = @min(16, in_bytes.len - off);
                for (0..chunk) |j| out[off + j] = in_bytes[off + j] ^ ks[j];
                off += chunk;
            }
        }
        const arr = __home_rt_packed_arr_new(@intCast(@max(out.len, 1))) orelse return null;
        for (out) |b| _ = __home_rt_packed_arr_push(arr, b);
        return arr;
    }
    var iv12: [12]u8 = undefined;
    @memcpy(&iv12, ctx.iv[0..12]);
    const out = std.heap.c_allocator.alloc(u8, in_bytes.len) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(out);
    if (!ctx.is_decipher) {
        switch (ctx.alg) {
            1 => {
                var k16: [16]u8 = undefined;
                @memcpy(&k16, ctx.key[0..16]);
                std.crypto.aead.aes_gcm.Aes128Gcm.encrypt(out, &ctx.tag, in_bytes, aad_bytes, iv12, k16);
            },
            2 => {
                std.crypto.aead.chacha_poly.ChaCha20Poly1305.encrypt(out, &ctx.tag, in_bytes, aad_bytes, iv12, ctx.key);
            },
            else => {
                std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(out, &ctx.tag, in_bytes, aad_bytes, iv12, ctx.key);
            },
        }
        ctx.has_tag = true;
    } else {
        if (!ctx.has_tag) {
            ctx.auth_failed = true;
            return __home_rt_packed_arr_new(0);
        }
        const ok: bool = switch (ctx.alg) {
            1 => blk: {
                var k16: [16]u8 = undefined;
                @memcpy(&k16, ctx.key[0..16]);
                std.crypto.aead.aes_gcm.Aes128Gcm.decrypt(out, in_bytes, ctx.tag, aad_bytes, iv12, k16) catch break :blk false;
                break :blk true;
            },
            2 => blk: {
                std.crypto.aead.chacha_poly.ChaCha20Poly1305.decrypt(out, in_bytes, ctx.tag, aad_bytes, iv12, ctx.key) catch break :blk false;
                break :blk true;
            },
            else => blk: {
                std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(out, in_bytes, ctx.tag, aad_bytes, iv12, ctx.key) catch break :blk false;
                break :blk true;
            },
        };
        if (!ok) {
            ctx.auth_failed = true;
            return __home_rt_packed_arr_new(0);
        }
    }
    const arr = __home_rt_packed_arr_new(@intCast(@max(out.len, 1))) orelse return null;
    for (out) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

pub export fn __home_rt_crypto_aead_get_tag(ctx_opt: ?*const AotAeadCtx) callconv(.c) ?*PackedArray {
    const ctx = ctx_opt orelse return __home_rt_packed_arr_new(0);
    const arr = __home_rt_packed_arr_new(16) orelse return null;
    for (ctx.tag) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

pub export fn __home_rt_crypto_aead_failed(ctx_opt: ?*const AotAeadCtx) callconv(.c) i64 {
    const ctx = ctx_opt orelse return 1;
    return if (ctx.auth_failed) 1 else 0;
}

pub const AotEd25519Key = struct {
    kp: std.crypto.sign.Ed25519.KeyPair,
};

pub export fn __home_rt_crypto_ed25519_keygen() callconv(.c) ?*AotEd25519Key {
    var seed: [32]u8 = undefined;
    fillCsprngBytes(&seed);
    const kp = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed) catch return null;
    const obj = std.heap.c_allocator.create(AotEd25519Key) catch return null;
    obj.* = .{ .kp = kp };
    return obj;
}

fn ed25519SignSlice(key_opt: ?*const AotEd25519Key, msg: []const u8) ?*PackedArray {
    const k = key_opt orelse return __home_rt_packed_arr_new(0);
    const sig = k.kp.sign(msg, null) catch return __home_rt_packed_arr_new(0);
    const sb = sig.toBytes();
    const arr = __home_rt_packed_arr_new(64) orelse return null;
    for (sb) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

pub export fn __home_rt_crypto_ed25519_sign_str(key_opt: ?*const AotEd25519Key, s_opt: ?*const SimpleStr) callconv(.c) ?*PackedArray {
    const msg = if (s_opt) |s| s.slice() else "";
    return ed25519SignSlice(key_opt, msg);
}

pub export fn __home_rt_crypto_ed25519_sign_buf(key_opt: ?*const AotEd25519Key, buf_opt: ?*const PackedArray) callconv(.c) ?*PackedArray {
    const buf = buf_opt orelse return ed25519SignSlice(key_opt, "");
    const n: usize = @intCast(buf.len);
    if (n == 0) return ed25519SignSlice(key_opt, "");
    const d = buf.data orelse return ed25519SignSlice(key_opt, "");
    const tmp = std.heap.c_allocator.alloc(u8, n) catch return __home_rt_packed_arr_new(0);
    defer std.heap.c_allocator.free(tmp);
    for (0..n) |i| tmp[i] = @truncate(d[i]);
    return ed25519SignSlice(key_opt, tmp);
}

fn ed25519VerifySlice(key_opt: ?*const AotEd25519Key, msg: []const u8, sig_opt: ?*const PackedArray) i64 {
    const k = key_opt orelse return 0;
    const sig_arr = sig_opt orelse return 0;
    if (sig_arr.len != 64) return 0;
    const sd = sig_arr.data orelse return 0;
    var sb: [64]u8 = undefined;
    for (0..64) |i| sb[i] = @truncate(sd[i]);
    const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sb);
    sig.verify(msg, k.kp.public_key) catch return 0;
    return 1;
}

pub export fn __home_rt_crypto_ed25519_verify_str(key_opt: ?*const AotEd25519Key, s_opt: ?*const SimpleStr, sig_opt: ?*const PackedArray) callconv(.c) i64 {
    const msg = if (s_opt) |s| s.slice() else "";
    return ed25519VerifySlice(key_opt, msg, sig_opt);
}

pub export fn __home_rt_crypto_ed25519_verify_buf(key_opt: ?*const AotEd25519Key, buf_opt: ?*const PackedArray, sig_opt: ?*const PackedArray) callconv(.c) i64 {
    const buf = buf_opt orelse return ed25519VerifySlice(key_opt, "", sig_opt);
    const n: usize = @intCast(buf.len);
    if (n == 0) return ed25519VerifySlice(key_opt, "", sig_opt);
    const d = buf.data orelse return ed25519VerifySlice(key_opt, "", sig_opt);
    const tmp = std.heap.c_allocator.alloc(u8, n) catch return 0;
    defer std.heap.c_allocator.free(tmp);
    for (0..n) |i| tmp[i] = @truncate(d[i]);
    return ed25519VerifySlice(key_opt, tmp, sig_opt);
}

pub export fn __home_rt_util_format(fmt_opt: ?*const SimpleStr, args_opt: ?*const PackedArray) callconv(.c) ?*SimpleStr {
    const fmt_s = if (fmt_opt) |s| s.slice() else return __home_rt_str_from_lit("", 0);
    const args_len: usize = if (args_opt) |a| @intCast(a.len) else 0;
    const args_data = if (args_opt) |a| a.data else null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.heap.c_allocator);
    var ai: usize = 0;
    var i: usize = 0;
    while (i < fmt_s.len) {
        if (fmt_s[i] == '%' and i + 1 < fmt_s.len) {
            const spec = fmt_s[i + 1];
            if (spec == '%') {
                out.append(std.heap.c_allocator, '%') catch {};
                i += 2;
                continue;
            }
            if ((spec == 's' or spec == 'd' or spec == 'i' or spec == 'f' or spec == 'j' or spec == 'o' or spec == 'O') and ai < args_len and args_data != null) {
                const raw_ptr = args_data.?[ai];
                ai += 1;
                if (raw_ptr != 0) {
                    const ps: *const SimpleStr = @ptrFromInt(raw_ptr);
                    out.appendSlice(std.heap.c_allocator, ps.slice()) catch {};
                }
                i += 2;
                continue;
            }
        }
        out.append(std.heap.c_allocator, fmt_s[i]) catch {};
        i += 1;
    }
    while (ai < args_len and args_data != null) : (ai += 1) {
        out.append(std.heap.c_allocator, ' ') catch {};
        const raw_ptr = args_data.?[ai];
        if (raw_ptr != 0) {
            const ps: *const SimpleStr = @ptrFromInt(raw_ptr);
            out.appendSlice(std.heap.c_allocator, ps.slice()) catch {};
        }
    }
    return strCopyNursery(out.items);
}

pub const AotX25519Key = struct {
    kp: std.crypto.dh.X25519.KeyPair,
};

pub export fn __home_rt_crypto_x25519_keygen() callconv(.c) ?*AotX25519Key {
    var seed: [32]u8 = undefined;
    fillCsprngBytes(&seed);
    const raw_kp = std.crypto.dh.X25519.KeyPair.generateDeterministic(seed);
    const kp = if (@typeInfo(@TypeOf(raw_kp)) == .error_union) raw_kp catch return null else raw_kp;
    const obj = std.heap.c_allocator.create(AotX25519Key) catch return null;
    obj.* = .{ .kp = kp };
    return obj;
}

pub export fn __home_rt_crypto_x25519_dh(priv_opt: ?*const AotX25519Key, pub_opt: ?*const AotX25519Key) callconv(.c) ?*PackedArray {
    const priv = priv_opt orelse return __home_rt_packed_arr_new(0);
    const pubk = pub_opt orelse return __home_rt_packed_arr_new(0);
    const shared = std.crypto.dh.X25519.scalarmult(priv.kp.secret_key, pubk.kp.public_key) catch return __home_rt_packed_arr_new(0);
    const arr = __home_rt_packed_arr_new(32) orelse return null;
    for (shared) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

pub const AotHashState = struct {
    alg: i64,
    is_hmac: bool,
    key: std.ArrayListUnmanaged(u8) = .empty,
    data: std.ArrayListUnmanaged(u8) = .empty,
};

pub export fn __home_rt_crypto_hash_new(alg: i64) callconv(.c) ?*AotHashState {
    const st = std.heap.c_allocator.create(AotHashState) catch return null;
    st.* = .{ .alg = alg, .is_hmac = false };
    return st;
}

pub export fn __home_rt_crypto_hmac_new_str(alg: i64, key_opt: ?*const SimpleStr) callconv(.c) ?*AotHashState {
    const st = std.heap.c_allocator.create(AotHashState) catch return null;
    st.* = .{ .alg = alg, .is_hmac = true };
    if (key_opt) |ks| st.key.appendSlice(std.heap.c_allocator, ks.slice()) catch {};
    return st;
}

pub export fn __home_rt_crypto_hmac_new_buf(alg: i64, key_opt: ?*const PackedArray) callconv(.c) ?*AotHashState {
    const st = std.heap.c_allocator.create(AotHashState) catch return null;
    st.* = .{ .alg = alg, .is_hmac = true };
    if (key_opt) |kb| {
        const n: usize = @intCast(kb.len);
        if (kb.data) |kd| {
            st.key.ensureUnusedCapacity(std.heap.c_allocator, n) catch {};
            for (0..n) |i| st.key.append(std.heap.c_allocator, @truncate(kd[i])) catch {};
        }
    }
    return st;
}

pub export fn __home_rt_crypto_hash_update_str(ctx_opt: ?*AotHashState, s_opt: ?*const SimpleStr) callconv(.c) ?*AotHashState {
    const st = ctx_opt orelse return null;
    if (s_opt) |s| st.data.appendSlice(std.heap.c_allocator, s.slice()) catch {};
    return st;
}

pub export fn __home_rt_crypto_hash_update_buf(ctx_opt: ?*AotHashState, buf_opt: ?*const PackedArray) callconv(.c) ?*AotHashState {
    const st = ctx_opt orelse return null;
    if (buf_opt) |b| {
        const n: usize = @intCast(b.len);
        if (b.data) |bd| {
            st.data.ensureUnusedCapacity(std.heap.c_allocator, n) catch {};
            for (0..n) |i| st.data.append(std.heap.c_allocator, @truncate(bd[i])) catch {};
        }
    }
    return st;
}

fn computeHashStateDigest(st: *const AotHashState, out_buf: *[64]u8) []const u8 {
    const msg = st.data.items;
    if (st.is_hmac) {
        const key = st.key.items;
        return switch (st.alg) {
            1 => blk: {
                std.crypto.auth.hmac.sha2.HmacSha512.create(out_buf[0..64], msg, key);
                break :blk out_buf[0..64];
            },
            2 => blk: {
                std.crypto.auth.hmac.sha2.HmacSha384.create(out_buf[0..48], msg, key);
                break :blk out_buf[0..48];
            },
            3 => blk: {
                std.crypto.auth.hmac.HmacSha1.create(out_buf[0..20], msg, key);
                break :blk out_buf[0..20];
            },
            4 => blk: {
                std.crypto.auth.hmac.HmacMd5.create(out_buf[0..16], msg, key);
                break :blk out_buf[0..16];
            },
            else => blk: {
                std.crypto.auth.hmac.sha2.HmacSha256.create(out_buf[0..32], msg, key);
                break :blk out_buf[0..32];
            },
        };
    }
    return switch (st.alg) {
        1 => blk: {
            std.crypto.hash.sha2.Sha512.hash(msg, out_buf[0..64], .{});
            break :blk out_buf[0..64];
        },
        2 => blk: {
            std.crypto.hash.sha2.Sha384.hash(msg, out_buf[0..48], .{});
            break :blk out_buf[0..48];
        },
        3 => blk: {
            std.crypto.hash.Sha1.hash(msg, out_buf[0..20], .{});
            break :blk out_buf[0..20];
        },
        4 => blk: {
            std.crypto.hash.Md5.hash(msg, out_buf[0..16], .{});
            break :blk out_buf[0..16];
        },
        else => blk: {
            std.crypto.hash.sha2.Sha256.hash(msg, out_buf[0..32], .{});
            break :blk out_buf[0..32];
        },
    };
}

pub export fn __home_rt_crypto_hash_digest_fmt(ctx_opt: ?*const AotHashState, enc: i64) callconv(.c) ?*SimpleStr {
    const st = ctx_opt orelse return __home_rt_str_from_lit("", 0);
    var raw: [64]u8 = undefined;
    const digest = computeHashStateDigest(st, &raw);
    return formatDigestBytes(digest, enc);
}

pub export fn __home_rt_crypto_hash_digest_buf(ctx_opt: ?*const AotHashState) callconv(.c) ?*PackedArray {
    const st = ctx_opt orelse return __home_rt_packed_arr_new(0);
    var raw: [64]u8 = undefined;
    const digest = computeHashStateDigest(st, &raw);
    const arr = __home_rt_packed_arr_new(@intCast(digest.len)) orelse return null;
    for (digest) |b| _ = __home_rt_packed_arr_push(arr, b);
    return arr;
}

fn hexNibble(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

pub export fn __home_rt_buf_write_enc(buf_opt: ?*PackedArray, s_opt: ?*const SimpleStr, off_raw: i64, len_raw: i64, enc: i64) callconv(.c) i64 {
    const buf = buf_opt orelse return 0;
    const sl = if (s_opt) |s| s.slice() else return 0;
    const n: i64 = @intCast(buf.len);
    if (off_raw < 0 or off_raw >= n) return 0;
    const off: usize = @intCast(off_raw);
    const avail: usize = @as(usize, @intCast(n)) - off;
    const limit: usize = if (len_raw < 0) avail else @min(@as(usize, @intCast(len_raw)), avail);
    if (limit == 0 or sl.len == 0) return 0;
    const d = buf.data orelse return 0;
    if (enc == 2) {
        // hex
        var written: usize = 0;
        var i: usize = 0;
        while (written < limit and i + 1 < sl.len) : (i += 2) {
            const hi = hexNibble(sl[i]) orelse break;
            const lo = hexNibble(sl[i + 1]) orelse break;
            d[off + written] = (@as(u64, hi) << 4) | @as(u64, lo);
            written += 1;
        }
        return @intCast(written);
    }
    if (enc == 3 or enc == 4) {
        // base64 (3) / base64url (4)
        const dec = __home_rt_u8_from_base64(s_opt, if (enc == 4) 1 else 0) orelse return 0;
        const dn: usize = @intCast(dec.len);
        const dd = dec.data orelse return 0;
        const cnt = @min(dn, limit);
        for (0..cnt) |i| d[off + i] = dd[i];
        return @intCast(cnt);
    }
    if (enc == 1) {
        // latin1 / binary / ascii: 1 byte per codepoint (low 8 bits)
        var written: usize = 0;
        var it = (std.unicode.Utf8View.init(sl) catch {
            const cnt = @min(sl.len, limit);
            for (0..cnt) |i| d[off + i] = sl[i];
            return @intCast(cnt);
        }).iterator();
        while (written < limit) {
            const cp = it.nextCodepoint() orelse break;
            d[off + written] = @as(u8, @truncate(cp));
            written += 1;
        }
        return @intCast(written);
    }
    // utf8: do not split multi-byte UTF-8 sequences when truncated at `limit`
    var cnt = @min(sl.len, limit);
    if (cnt < sl.len) {
        while (cnt > 0 and (sl[cnt] & 0xC0) == 0x80) : (cnt -= 1) {}
    }
    for (0..cnt) |i| d[off + i] = sl[i];
    return @intCast(cnt);
}

pub export fn __home_rt_util_strip_vt(s_opt: ?*const SimpleStr) callconv(.c) ?*SimpleStr {
    const s = s_opt orelse return __home_rt_str_from_lit("", 0);
    const sl = s.slice();
    if (std.mem.indexOfScalar(u8, sl, 0x1B) == null) return @constCast(s);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.heap.c_allocator);
    var i: usize = 0;
    while (i < sl.len) {
        if (sl[i] == 0x1B and i + 1 < sl.len) {
            const next = sl[i + 1];
            if (next == '[') {
                // CSI: ESC [ (0x30..0x3F)* (0x20..0x2F)* (0x40..0x7E)
                var j = i + 2;
                while (j < sl.len and sl[j] >= 0x30 and sl[j] <= 0x3F) : (j += 1) {}
                while (j < sl.len and sl[j] >= 0x20 and sl[j] <= 0x2F) : (j += 1) {}
                if (j < sl.len and sl[j] >= 0x40 and sl[j] <= 0x7E) {
                    i = j + 1;
                    continue;
                }
            } else if (next == ']') {
                // OSC: ESC ] ... (BEL | ESC \)
                var j = i + 2;
                while (j < sl.len) : (j += 1) {
                    if (sl[j] == 0x07) {
                        i = j + 1;
                        break;
                    }
                    if (sl[j] == 0x1B and j + 1 < sl.len and sl[j + 1] == '\\') {
                        i = j + 2;
                        break;
                    }
                } else {
                    i = sl.len;
                }
                continue;
            } else if (next >= 0x40 and next <= 0x7E) {
                i += 2;
                continue;
            }
        }
        out.append(std.heap.c_allocator, sl[i]) catch {};
        i += 1;
    }
    return strCopyNursery(out.items);
}

const MachVmStat64 = extern struct {
    free_count: u32 = 0,
    active_count: u32 = 0,
    inactive_count: u32 = 0,
    wire_count: u32 = 0,
    zero_fill_count: u64 = 0,
    reactivations: u64 = 0,
    pageins: u64 = 0,
    pageouts: u64 = 0,
    faults: u64 = 0,
    cow_faults: u64 = 0,
    lookups: u64 = 0,
    hits: u64 = 0,
    purges: u64 = 0,
    purgeable_count: u32 = 0,
    speculative_count: u32 = 0,
    decompressions: u64 = 0,
    compressions: u64 = 0,
    swapins: u64 = 0,
    swapouts: u64 = 0,
    compressor_page_count: u32 = 0,
    throttled_count: u32 = 0,
    external_page_count: u32 = 0,
    internal_page_count: u32 = 0,
    total_uncompressed_pages_in_compressor: u64 = 0,
};

extern "c" fn mach_host_self() u32;
extern "c" fn host_statistics64(host_priv: u32, flavor: i32, info: *anyopaque, count: *u32) i32;

pub export fn __home_rt_os_freemem() callconv(.c) i64 {
    const builtin = @import("builtin");
    if (builtin.os.tag == .macos) {
        var page_sz: u64 = 0;
        var psz_len: usize = @sizeOf(u64);
        if (sysctlbyname("hw.pagesize", &page_sz, &psz_len, null, 0) != 0 or page_sz == 0) page_sz = 16384;
        var vm: MachVmStat64 = .{};
        var count: u32 = @sizeOf(MachVmStat64) / @sizeOf(u32);
        if (host_statistics64(mach_host_self(), 4, &vm, &count) == 0) {
            const avail = @as(u64, vm.free_count) * page_sz;
            return @intCast(@min(avail, @as(u64, std.math.maxInt(i64))));
        }
        return 0;
    }
    if (comptime is_windows) return windows.freeMemory();
    const pages = sysconf(86); // _SC_AVPHYS_PAGES on Linux
    const pgsz = sysconf(30); // _SC_PAGESIZE on Linux
    if (pages > 0 and pgsz > 0) return @as(i64, @intCast(pages)) * @as(i64, @intCast(pgsz));
    return 0;
}

// ---- 29 Feature-Gated Modular Builtin Shim Entrypoints (#109, `feature_mask.BUILTIN_SHIMS`) ----

fn shimGate(rt: ?*AotRuntime, feat: fm.Feature) i64 {
    if (rt) |r| {
        if (!r.features.has(feat)) {
            _ = __home_rt_feature_removed(r, @intFromEnum(feat));
            return 0;
        }
    }
    return 1;
}

pub export fn __home_shim_events_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .events); }
pub export fn __home_shim_buffer_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .buffer); }
pub export fn __home_shim_string_decoder_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .buffer); }
pub export fn __home_shim_tty_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .tty); }
pub export fn __home_shim_streams_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .streams); }
pub export fn __home_shim_zlib_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .zlib); }
pub export fn __home_shim_glob_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .glob); }
pub export fn __home_shim_file_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .fs); }
pub export fn __home_shim_async_hooks_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .async_hooks); }
pub export fn __home_shim_performance_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .process); }
pub export fn __home_shim_markdown_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .markdown); }
pub export fn __home_shim_timers_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .timers); }
pub export fn __home_shim_spawn_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .spawn); }
pub export fn __home_shim_exec_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .spawn); }
pub export fn __home_shim_sqlite_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .sqlite); }
pub export fn __home_shim_v8_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .v8_compat); }
pub export fn __home_shim_net_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .sockets); }
pub export fn __home_shim_dns_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .dns); }
pub export fn __home_shim_path_win32_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .path); }
pub export fn __home_shim_vm_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .vm); }
pub export fn __home_shim_parse_args_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .process); }
pub export fn __home_shim_node_extras_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .process); }
pub export fn __home_shim_bun_extras_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .process); }
pub export fn __home_shim_net_dgram_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .sockets); }
pub export fn __home_shim_http_wire_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .http); }
pub export fn __home_shim_node_compat_ext_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .process); }
pub export fn __home_shim_yaml_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .yaml); }
pub export fn __home_shim_crypto_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .crypto); }
pub export fn __home_shim_builtins_core_init(rt: ?*AotRuntime) callconv(.c) i64 { return shimGate(rt, .console); }

test "Wave 12C runtime: ECMA toFixed/toExp/toPrec, UTF-16 strings, Error/PcLocation, timers, process, crypto, and 29 shims" {
    const testing = std.testing;

    // 1. Locale-independent ECMA toFixed / toExponential / toPrecision (>20 digits & >= 1e21!)
    try testing.expectEqualStrings("1e+150", __home_rt_f64_to_fixed(1e150, 0).?.slice());
    try testing.expectEqualStrings("3.1400000000000001243449788", __home_rt_f64_to_fixed(3.14, 25).?.slice());
    try testing.expectEqualStrings("0.0000000000000000000000000", __home_rt_f64_to_fixed(-0.0, 25).?.slice());
    try testing.expectEqualStrings("1.23e+5", __home_rt_f64_to_exponential(123456.0, 2).?.slice());
    try testing.expectEqualStrings("0.00e+0", __home_rt_f64_to_exponential(0.0, 2).?.slice());
    try testing.expectEqualStrings("1.2e+5", __home_rt_f64_to_precision(123456.0, 2).?.slice());
    try testing.expectEqualStrings("123.5", __home_rt_f64_to_precision(123.456, 4).?.slice());
    try testing.expectEqualStrings("0.00123", __home_rt_f64_to_precision(0.001234, 3).?.slice());

    // 2. UTF-16 code-unit string indexing + exponential-doubling repeat
    const euro = __home_rt_str_from_lit("Hi!€", 6).?;
    try testing.expectEqual(@as(i64, 4), __home_rt_str_len(euro));
    try testing.expectEqual(@as(i64, 0x20AC), __home_rt_str_char_code_at(euro, 3));
    try testing.expectEqualStrings("€", __home_rt_str_slice(euro, 3, 4).?.slice());

    const emoji = __home_rt_str_from_lit("a\xF0\x9F\x98\x80b", 6).?; // "a😀b"
    try testing.expectEqual(@as(i64, 4), __home_rt_str_len(emoji));
    try testing.expectEqual(@as(i64, 0xD83D), __home_rt_str_char_code_at(emoji, 1));
    try testing.expectEqual(@as(i64, 0xDE00), __home_rt_str_char_code_at(emoji, 2));
    try testing.expectEqual(@as(i64, 'b'), __home_rt_str_char_code_at(emoji, 3));
    try testing.expectEqual(@as(i64, 3), __home_rt_str_index_of(emoji, __home_rt_str_from_lit("b", 1)));

    const rep = __home_rt_str_repeat(__home_rt_str_from_lit("xy", 2), 1000).?;
    try testing.expectEqual(@as(usize, 2000), rep.len);
    try testing.expectEqualStrings("xyxy", rep.slice()[1996..2000]);

    // 3. Error + PcLocation symbolication + JSON.stringify circular TypeError
    var rt = try AotRuntime.create(testing.allocator, fm.RuntimeFeatureMask.minimal());
    defer rt.destroy();
    const pcs = [_]PcLocation{
        .{ .pc = 0xCAFE, .fn_name = "boom", .fn_name_len = 4, .file_name = "app.ts", .file_name_len = 6, .line = 42, .col = 7 },
    };
    __home_rt_register_pc_table(rt, &pcs, pcs.len);
    try testing.expectEqualStrings("    at boom (app.ts:42:7)", __home_rt_symbolicate_pc(rt, 0xCAFE).?.slice());
    const err_obj = __home_rt_error_new(__home_rt_str_from_lit("TypeError", 9), __home_rt_str_from_lit("bad arg", 7)).?;
    try testing.expectEqualStrings("TypeError", __home_rt_error_name(err_obj).?.slice());
    try testing.expect(std.mem.indexOf(u8, __home_rt_error_stack(err_obj).?.slice(), "TypeError: bad arg") != null);

    // 4. Timers & microtask ordering
    const TimerState = struct {
        var order: [4]u8 = @splat(0);
        var count: usize = 0;
        fn onMicro() callconv(.c) void {
            order[count] = 'M';
            count += 1;
        }
        fn onTimer1() callconv(.c) void {
            order[count] = '1';
            count += 1;
        }
        fn onTimer2() callconv(.c) void {
            order[count] = '2';
            count += 1;
        }
    };
    TimerState.count = 0;
    const c_m = SimpleClosure{ .fn_ptr = &TimerState.onMicro, .env = null };
    const c_1 = SimpleClosure{ .fn_ptr = &TimerState.onTimer1, .env = null };
    const c_2 = SimpleClosure{ .fn_ptr = &TimerState.onTimer2, .env = null };
    const tid_cancel = __home_rt_set_timeout(&c_2, 0);
    _ = __home_rt_set_timeout(&c_1, 0);
    __home_rt_clear_timeout(tid_cancel);
    __home_rt_queue_microtask(&c_m);
    __home_rt_drain_event_loop();
    try testing.expectEqualStrings("M1", TimerState.order[0..TimerState.count]);

    // 5. process hooks + crypto CSPRNG UUID & SHA-256 / HMAC-SHA256 + feature-gated shims
    try testing.expect(__home_rt_process_platform().len > 0);
    try testing.expect(__home_rt_process_arch().len > 0);
    try testing.expect(__home_rt_process_cwd().?.len > 0);
    try testing.expect(__home_rt_process_hrtime_ns() > 0);
    const uuid = __home_rt_crypto_random_uuid().?.slice();
    try testing.expectEqual(@as(usize, 36), uuid.len);
    try testing.expectEqual(@as(u8, '-'), uuid[8]);
    try testing.expectEqual(@as(u8, '4'), uuid[14]);
    try testing.expectEqualStrings(
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
        __home_rt_crypto_sha256_hex(__home_rt_str_from_lit("hello", 5)).?.slice(),
    );
    try testing.expectEqualStrings(
        "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8",
        __home_rt_crypto_hmac_sha256_hex(
            __home_rt_str_from_lit("key", 3),
            __home_rt_str_from_lit("The quick brown fox jumps over the lazy dog", 43),
        ).?.slice(),
    );
    try testing.expectEqual(@as(i64, 1), __home_shim_builtins_core_init(rt));
    try testing.expectEqual(@as(i64, 0), __home_shim_sqlite_init(rt)); // trimmed in minimal mask!
    try testing.expectEqual(@as(u8, 1), __home_rt_has_exception(rt));
    _ = __home_rt_take_exception(rt);
}

test "AOT runtime multi-alg crypto hash/hmac, randomInt, timingSafeEqual, Uint8Array hex/base64, and URL.canParse" {
    const testing = std.testing;
    const msg = __home_rt_str_from_lit("hello", 5);
    const key = __home_rt_str_from_lit("secret", 6);
    // SHA-512, SHA-384, SHA-1, MD5, and SHA-256 base64 / base64url
    try testing.expectEqualStrings(
        "9b71d224bd62f3785d96d46ad3ea3d73319bfbc2890caadae2dff72519673ca72323c3d99ba5c11d7c7acc6e14b8c5da0c4663475c2e5c3adef46f73bcdec043",
        __home_rt_crypto_hash_fmt(1, 0, msg).?.slice(),
    );
    try testing.expectEqualStrings(
        "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d",
        __home_rt_crypto_hash_fmt(3, 0, msg).?.slice(),
    );
    try testing.expectEqualStrings(
        "5d41402abc4b2a76b9719d911017c592",
        __home_rt_crypto_hash_fmt(4, 0, msg).?.slice(),
    );
    try testing.expectEqualStrings(
        "LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=",
        __home_rt_crypto_hash_fmt(0, 1, msg).?.slice(),
    );
    try testing.expectEqualStrings(
        "LPJNul-wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ",
        __home_rt_crypto_hash_fmt(0, 2, msg).?.slice(),
    );
    try testing.expectEqualStrings(
        "88aab3ede8d3adf94d26ab90d3bafd4a2083070c3bcce9c014ee04a443847c0b",
        __home_rt_crypto_hmac_fmt(0, 0, key, msg).?.slice(),
    );
    // randomInt bounds
    for (0..32) |_| {
        const rv = __home_rt_crypto_random_int(10, 20);
        try testing.expect(rv >= 10 and rv < 20);
    }
    // Uint8Array fromHex / toHex / fromBase64 / toBase64 + timingSafeEqual
    const u8_a = __home_rt_u8_from_hex(__home_rt_str_from_lit("486f6d65", 8)).?;
    try testing.expectEqual(@as(u64, 4), u8_a.len);
    try testing.expectEqualStrings("486f6d65", __home_rt_u8_to_hex(u8_a).?.slice());
    try testing.expectEqualStrings("SG9tZQ==", __home_rt_u8_to_base64(u8_a, 0).?.slice());
    const u8_b = __home_rt_u8_from_base64(__home_rt_str_from_lit("SG9tZQ==", 8), 0).?;
    try testing.expectEqual(@as(i64, 1), __home_rt_crypto_timing_safe_equal_arr(u8_a, u8_b));
    u8_b.data.?[0] ^= 1;
    try testing.expectEqual(@as(i64, 0), __home_rt_crypto_timing_safe_equal_arr(u8_a, u8_b));
    // URL.canParse
    try testing.expectEqual(@as(i64, 1), __home_rt_url_can_parse(__home_rt_str_from_lit("https://example.com/a", 21), null));
    try testing.expectEqual(@as(i64, 0), __home_rt_url_can_parse(__home_rt_str_from_lit("not-a-url", 9), null));
    try testing.expectEqual(@as(i64, 1), __home_rt_url_can_parse(__home_rt_str_from_lit("/rel", 4), __home_rt_str_from_lit("https://example.com", 19)));
    try testing.expectEqual(@as(i64, 0), __home_rt_url_can_parse(__home_rt_str_from_lit("https://example.com:99999", 25), null));
    // URL.tryParse, Date.toUTCString, Buffer.alloc / Buffer.concat
    try testing.expect(__home_rt_url_try_parse(__home_rt_str_from_lit("not-a-url", 9), null) == null);
    const u_ok = __home_rt_url_try_parse(__home_rt_str_from_lit("https://example.com:8443/api", 28), null).?;
    try testing.expectEqualStrings("example.com:8443", __home_rt_url_part(u_ok, 5).?.slice());
    try testing.expectEqualStrings("Mon, 01 Jun 2026 08:30:05 GMT", __home_rt_date_to_utc_string(__home_rt_date_utc(2026, 5, 1, 8, 30, 5, 0)).?.slice());
    const b_fill = __home_rt_buf_alloc(4, 0x41).?;
    const b_list = __home_rt_packed_arr_new(2).?;
    _ = __home_rt_packed_arr_push(b_list, @intFromPtr(u8_a));
    _ = __home_rt_packed_arr_push(b_list, @intFromPtr(b_fill));
    const b_cat = __home_rt_buf_concat(b_list).?;
    try testing.expectEqualStrings("HomeAAAA", __home_rt_utf8_decode(b_cat).?.slice());
    // Buffer compare & binary read/write
    try testing.expectEqual(@as(i64, 0), __home_rt_buf_compare(u8_a, u8_a));
    try testing.expectEqual(@as(i64, -1), __home_rt_buf_compare(u8_a, b_cat));
    const rw = __home_rt_buf_alloc(8, 0).?;
    try testing.expectEqual(@as(i64, 2), __home_rt_buf_write_int(rw, 0x1234, 0, 1)); // u16BE
    try testing.expectEqual(@as(i64, 6), __home_rt_buf_write_int(rw, -50000, 2, 4)); // i32LE
    try testing.expectEqual(@as(i64, 0x1234), __home_rt_buf_read_int(rw, 0, 2)); // u16BE
    try testing.expectEqual(@as(i64, -50000), __home_rt_buf_read_int(rw, 2, 9)); // i32LE
    // Buffer float/double/BigInt64, os.*, and fs sync I/O
    const fbuf = __home_rt_buf_alloc(20, 0).?;
    try testing.expectEqual(@as(i64, 4), __home_rt_buf_write_f64(fbuf, 1.5, 0, 0));
    try testing.expectEqual(@as(i64, 12), __home_rt_buf_write_f64(fbuf, 3.25, 4, 3));
    try testing.expectEqual(@as(i64, 20), __home_rt_buf_write_i64(fbuf, -1234567890123, 12, 0));
    try testing.expectEqual(@as(f64, 1.5), __home_rt_buf_read_f64(fbuf, 0, 0));
    try testing.expectEqual(@as(f64, 3.25), __home_rt_buf_read_f64(fbuf, 4, 3));
    try testing.expectEqual(@as(i64, -1234567890123), __home_rt_buf_read_i64(fbuf, 12, 0));
    try testing.expect(__home_rt_os_parallelism() >= 1);
    try testing.expect(__home_rt_os_tmpdir().?.len > 0);
    try testing.expect(__home_rt_os_hostname().?.len > 0);
    // Windows has no `/tmp`.
    const tmp = __home_rt_os_tmpdir().?;
    const fp = __home_rt_str_concat_simple(tmp, __home_rt_str_from_lit("/home_aot_rt_fs_unit_test.txt", 29)).?;
    __home_rt_fs_write_str(fp, __home_rt_str_from_lit("hello", 5), 0);
    __home_rt_fs_write_str(fp, __home_rt_str_from_lit(" world", 6), 1);
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_exists(fp));
    try testing.expectEqualStrings("hello world", __home_rt_fs_read_str(fp).?.slice());
    const st = __home_rt_fs_stat_obj(fp, 0).?;
    try testing.expectEqual(@as(i64, 11), __home_rt_fs_stat_i64(st, 0));
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_stat_i64(st, 1));
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_stat_i64(st, 2));
    try testing.expect(__home_rt_fs_stat_mtime_ms(st) > 0.0);
    __home_rt_fs_unlink(fp);
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_exists(fp));
    // mkdtemp + recursive rm + realpath
    const td = __home_rt_fs_mkdtemp(__home_rt_str_concat_simple(tmp, __home_rt_str_from_lit("/home_aot_mkd_", 14))).?;
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_exists(td));
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_stat_i64(__home_rt_fs_stat_obj(td, 0), 2));
    try testing.expect(__home_rt_fs_realpath(td).?.len > 0);
    __home_rt_fs_rm_recursive(td);
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_exists(td));
    // Array.prototype.with & crypto.randomBytes
    const w_arr = __home_rt_packed_arr_new(3).?;
    _ = __home_rt_packed_arr_push(w_arr, 10);
    _ = __home_rt_packed_arr_push(w_arr, 20);
    _ = __home_rt_packed_arr_push(w_arr, 30);
    const w_out = __home_rt_packed_arr_with(w_arr, -1, 77).?;
    try testing.expectEqual(@as(u64, 30), w_arr.data.?[2]);
    try testing.expectEqual(@as(u64, 77), w_out.data.?[2]);
    const rbytes = __home_rt_crypto_random_bytes(16).?;
    try testing.expectEqual(@as(u64, 16), rbytes.len);
    // Buffer swap/copy/write/indexOf, fs symlink/readlink/truncate, os.endianness/type/totalmem, process.pid/ppid
    const sw = __home_rt_u8_from_hex(__home_rt_str_from_lit("01020304", 8)).?;
    _ = __home_rt_buf_swap(sw, 2);
    try testing.expectEqualStrings("02010403", __home_rt_u8_to_hex(sw).?.slice());
    _ = __home_rt_buf_swap(sw, 4);
    try testing.expectEqualStrings("03040102", __home_rt_u8_to_hex(sw).?.slice());
    const cp_dst = __home_rt_buf_alloc(6, '.').?;
    const cp_src = __home_rt_utf8_encode(__home_rt_str_from_lit("abcdef", 6)).?;
    try testing.expectEqual(@as(i64, 3), __home_rt_buf_copy(cp_src, cp_dst, 1, 2, 5));
    try testing.expectEqualStrings(".cde..", __home_rt_utf8_decode(cp_dst).?.slice());
    const wr_b = __home_rt_buf_alloc(6, '_').?;
    try testing.expectEqual(@as(i64, 3), __home_rt_buf_write_str(wr_b, __home_rt_str_from_lit("Hi!", 3), 2));
    try testing.expectEqualStrings("__Hi!_", __home_rt_utf8_decode(wr_b).?.slice());
    const hay = __home_rt_utf8_encode(__home_rt_str_from_lit("hello world hello", 17)).?;
    try testing.expectEqual(@as(i64, 6), __home_rt_buf_index_of_str(hay, __home_rt_str_from_lit("world", 5), 0));
    try testing.expectEqual(@as(i64, 12), __home_rt_buf_index_of_str(hay, __home_rt_str_from_lit("hello", 5), -5));
    try testing.expectEqual(@as(i64, 4), __home_rt_buf_index_of_byte(hay, 'o', 0));
    try testing.expectEqualStrings("LE", __home_rt_os_endianness().?.slice());
    try testing.expect(__home_rt_os_type().?.len > 0);
    try testing.expect(__home_rt_os_totalmem() > 0);
    try testing.expect(__home_rt_process_pid() > 0);
    try testing.expect(__home_rt_process_ppid() > 0);
    // zlib CRC-32 + gzip/deflate/deflateRaw round-trip, PBKDF2, HKDF, Buffer lastIndexOf & readVarInt
    const h_crc = __home_rt_zlib_crc32_str(__home_rt_str_from_lit("hello", 5), 0, 0);
    try testing.expectEqual(@as(i64, 907060870), h_crc);
    try testing.expectEqual(@as(i64, 222957957), __home_rt_zlib_crc32_str(__home_rt_str_from_lit(" world", 6), h_crc, 1));
    const gz = __home_rt_zlib_compress_str(__home_rt_str_from_lit("hello world hello world", 23), 0).?;
    try testing.expectEqualStrings("hello world hello world", __home_rt_utf8_decode(__home_rt_zlib_decompress_buf(gz, 0)).?.slice());
    const df = __home_rt_zlib_compress_str(__home_rt_str_from_lit("hello world hello world", 23), 1).?;
    try testing.expectEqualStrings("hello world hello world", __home_rt_utf8_decode(__home_rt_zlib_decompress_buf(df, 1)).?.slice());
    const dr = __home_rt_zlib_compress_str(__home_rt_str_from_lit("hello world hello world", 23), 2).?;
    try testing.expectEqualStrings("hello world hello world", __home_rt_utf8_decode(__home_rt_zlib_decompress_buf(dr, 2)).?.slice());
    const pb = __home_rt_crypto_pbkdf2(__home_rt_str_from_lit("password", 8), __home_rt_str_from_lit("salt", 4), 100, 16, 0).?;
    try testing.expectEqualStrings("07e6997180cf7f12904f04100d405d34", __home_rt_u8_to_hex(pb).?.slice());
    const hk_ab = __home_rt_crypto_hkdf(0, __home_rt_str_from_lit("secret", 6), __home_rt_str_from_lit("salt", 4), __home_rt_str_from_lit("info", 4), 16).?;
    const hk_buf = __home_rt_buf_from_ab(hk_ab).?;
    try testing.expectEqualStrings("f6d2fcc47cb939deafe3853a1e641a27", __home_rt_u8_to_hex(hk_buf).?.slice());
    const vb = __home_rt_u8_from_hex(__home_rt_str_from_lit("123456789abc", 12)).?;
    try testing.expectEqual(@as(i64, 1193046), __home_rt_buf_read_var_int(vb, 0, 3, 0));
    try testing.expectEqual(@as(i64, 7903932), __home_rt_buf_read_var_int(vb, 3, 3, 2));
    try testing.expectEqual(@as(i64, 5649426), __home_rt_buf_read_var_int(vb, 0, 3, 1));
    try testing.expectEqual(@as(i64, -4416904), __home_rt_buf_read_var_int(vb, 3, 3, 3));
    const abra = __home_rt_utf8_encode(__home_rt_str_from_lit("abracadabra", 11)).?;
    try testing.expectEqual(@as(i64, 7), __home_rt_buf_last_index_of_str(abra, __home_rt_str_from_lit("abra", 4), 0, 0));
    try testing.expectEqual(@as(i64, 0), __home_rt_buf_last_index_of_str(abra, __home_rt_str_from_lit("abra", 4), 6, 1));
    try testing.expectEqual(@as(i64, 10), __home_rt_buf_last_index_of_byte(abra, 'a', 0, 0));
    // Buffer writeVarInt & byteLength, crypto scrypt & one-shot hash, fs access/utimes, os release/machine/uptime
    const wb = __home_rt_buf_alloc(6, 0).?;
    try testing.expectEqual(@as(i64, 3), __home_rt_buf_write_var_int(wb, 0x123456, 0, 3, 0));
    try testing.expectEqual(@as(i64, 6), __home_rt_buf_write_var_int(wb, -4416904, 3, 3, 1));
    try testing.expectEqualStrings("123456789abc", __home_rt_u8_to_hex(wb).?.slice());
    try testing.expectEqual(@as(i64, 5), __home_rt_buf_byte_length(__home_rt_str_from_lit("hi€", 5), 0));
    try testing.expectEqual(@as(i64, 3), __home_rt_buf_byte_length(__home_rt_str_from_lit("hi€", 5), 1));
    try testing.expectEqual(@as(i64, 6), __home_rt_buf_byte_length(__home_rt_str_from_lit("hi€", 5), 2));
    try testing.expectEqual(@as(i64, 2), __home_rt_buf_byte_length(__home_rt_str_from_lit("4869", 4), 3));
    try testing.expectEqual(@as(i64, 2), __home_rt_buf_byte_length(__home_rt_str_from_lit("SGk=", 4), 4));
    const sc = __home_rt_crypto_scrypt(__home_rt_str_from_lit("password", 8), __home_rt_str_from_lit("salt", 4), 16, 1024, 8, 1).?;
    try testing.expectEqualStrings("16dbc8906763c7f048977a68f9d305f7", __home_rt_u8_to_hex(sc).?.slice());
    const hraw = __home_rt_crypto_hash_raw_str(0, __home_rt_str_from_lit("hello", 5)).?;
    try testing.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", __home_rt_u8_to_hex(hraw).?.slice());
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_access(tmp, 0));
    try testing.expectEqual(@as(i64, -1), __home_rt_fs_access(__home_rt_str_concat_simple(tmp, __home_rt_str_from_lit("/nonexistent_home_aot_probe_999", 31)), 0));
    try testing.expect(__home_rt_os_release().?.len > 0);
    try testing.expect(__home_rt_os_machine().?.len > 0);
    try testing.expect(__home_rt_os_uptime() > 0);
    // os.version/loadavg, process.hrtime.bigint, and AEAD ciphers (AES-256-GCM, AES-128-GCM, ChaCha20-Poly1305)
    try testing.expect(__home_rt_os_version().?.len > 0);
    try testing.expectEqual(@as(u64, 3), __home_rt_os_loadavg().?.len);
    try testing.expect(__home_rt_process_hrtime_ns() > 0);
    const k32 = __home_rt_u8_from_hex(__home_rt_str_from_lit("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", 64)).?;
    const k16 = __home_rt_u8_from_hex(__home_rt_str_from_lit("000102030405060708090a0b0c0d0e0f", 32)).?;
    const iv12 = __home_rt_u8_from_hex(__home_rt_str_from_lit("a0a1a2a3a4a5a6a7a8a9aaab", 24)).?;
    const enc256 = __home_rt_crypto_aead_new(0, 0, k32, iv12).?;
    _ = __home_rt_crypto_aead_set_aad_str(enc256, __home_rt_str_from_lit("hdr", 3));
    _ = __home_rt_crypto_aead_update_str(enc256, __home_rt_str_from_lit("hello aead", 10));
    const ct256 = __home_rt_crypto_aead_final(enc256).?;
    const tag256 = __home_rt_crypto_aead_get_tag(enc256).?;
    try testing.expectEqualStrings("8e7d10412aeb63da0301", __home_rt_u8_to_hex(ct256).?.slice());
    try testing.expectEqualStrings("68e946bcca353a729e939c465ef8a933", __home_rt_u8_to_hex(tag256).?.slice());
    const dec256 = __home_rt_crypto_aead_new(0, 1, k32, iv12).?;
    _ = __home_rt_crypto_aead_set_aad_str(dec256, __home_rt_str_from_lit("hdr", 3));
    _ = __home_rt_crypto_aead_set_tag(dec256, tag256);
    _ = __home_rt_crypto_aead_update_buf(dec256, ct256);
    const pt256 = __home_rt_crypto_aead_final(dec256).?;
    try testing.expectEqual(@as(i64, 0), __home_rt_crypto_aead_failed(dec256));
    try testing.expectEqualStrings("hello aead", __home_rt_utf8_decode(pt256).?.slice());
    const enc128 = __home_rt_crypto_aead_new(1, 0, k16, iv12).?;
    _ = __home_rt_crypto_aead_update_str(enc128, __home_rt_str_from_lit("short", 5));
    try testing.expectEqualStrings("d9ee57c90a", __home_rt_u8_to_hex(__home_rt_crypto_aead_final(enc128)).?.slice());
    try testing.expectEqualStrings("d906b04ab593047fd213c7e053b68d3e", __home_rt_u8_to_hex(__home_rt_crypto_aead_get_tag(enc128)).?.slice());
    const encCha = __home_rt_crypto_aead_new(2, 0, k32, iv12).?;
    _ = __home_rt_crypto_aead_set_aad_str(encCha, __home_rt_str_from_lit("aad", 3));
    _ = __home_rt_crypto_aead_update_str(encCha, __home_rt_str_from_lit("poly1305!", 9));
    try testing.expectEqualStrings("7cc414267cd5f29881", __home_rt_u8_to_hex(__home_rt_crypto_aead_final(encCha)).?.slice());
    try testing.expectEqualStrings("531f4b4b11cd18a0b69cf610978c9d95", __home_rt_u8_to_hex(__home_rt_crypto_aead_get_tag(encCha)).?.slice());
    const badDec = __home_rt_crypto_aead_new(0, 1, k32, iv12).?;
    _ = __home_rt_crypto_aead_set_tag(badDec, tag256); // missing AAD -> must fail auth!
    _ = __home_rt_crypto_aead_update_buf(badDec, ct256);
    _ = __home_rt_crypto_aead_final(badDec);
    try testing.expectEqual(@as(i64, 1), __home_rt_crypto_aead_failed(badDec));
    // AES-256-CBC, AES-128-CBC, AES-256-CTR, AES-128-CTR, Ed25519, and util.format
    const iv16 = __home_rt_u8_from_hex(__home_rt_str_from_lit("00112233445566778899aabbccddeeff", 32)).?;
    const cbc256 = __home_rt_crypto_aead_new(3, 0, k32, iv16).?;
    _ = __home_rt_crypto_aead_update_str(cbc256, __home_rt_str_from_lit("hello cbc mode!", 15));
    const cbc256_ct = __home_rt_crypto_aead_final(cbc256).?;
    try testing.expectEqualStrings("ca1e058d1e4db400bcd80fdc388e93e2", __home_rt_u8_to_hex(cbc256_ct).?.slice());
    const cbc256_d = __home_rt_crypto_aead_new(3, 1, k32, iv16).?;
    _ = __home_rt_crypto_aead_update_buf(cbc256_d, cbc256_ct);
    try testing.expectEqualStrings("hello cbc mode!", __home_rt_utf8_decode(__home_rt_crypto_aead_final(cbc256_d)).?.slice());
    const cbc128 = __home_rt_crypto_aead_new(4, 0, k16, iv16).?;
    _ = __home_rt_crypto_aead_update_str(cbc128, __home_rt_str_from_lit("0123456789abcdef", 16));
    const cbc128_ct = __home_rt_crypto_aead_final(cbc128).?;
    try testing.expectEqualStrings("c85ddd42116e27b8e80df1f0c9d7edebef9c30d350b976c493a53abc02b0a551", __home_rt_u8_to_hex(cbc128_ct).?.slice());
    const ctr256 = __home_rt_crypto_aead_new(5, 0, k32, iv16).?;
    _ = __home_rt_crypto_aead_update_str(ctr256, __home_rt_str_from_lit("stream ctr payload 12345", 24));
    const ctr256_ct = __home_rt_crypto_aead_final(ctr256).?;
    try testing.expectEqualStrings("fdd6c5af300a65dc9e8e69e02a300ce6971baec37ec2b8ff", __home_rt_u8_to_hex(ctr256_ct).?.slice());
    const ctr128 = __home_rt_crypto_aead_new(6, 0, k16, iv16).?;
    _ = __home_rt_crypto_aead_update_str(ctr128, __home_rt_str_from_lit("ctr128", 6));
    try testing.expectEqualStrings("0ab092e95843", __home_rt_u8_to_hex(__home_rt_crypto_aead_final(ctr128)).?.slice());
    const edkp = __home_rt_crypto_ed25519_keygen().?;
    const edsig = __home_rt_crypto_ed25519_sign_str(edkp, __home_rt_str_from_lit("sign me", 7)).?;
    try testing.expectEqual(@as(u64, 64), edsig.len);
    try testing.expectEqual(@as(i64, 1), __home_rt_crypto_ed25519_verify_str(edkp, __home_rt_str_from_lit("sign me", 7), edsig));
    try testing.expectEqual(@as(i64, 0), __home_rt_crypto_ed25519_verify_str(edkp, __home_rt_str_from_lit("tampered", 8), edsig));
    const uargs = __home_rt_packed_arr_new(4).?;
    _ = __home_rt_packed_arr_push(uargs, @intFromPtr(__home_rt_str_from_lit("home", 4)));
    _ = __home_rt_packed_arr_push(uargs, @intFromPtr(__home_rt_str_from_lit("42", 2)));
    _ = __home_rt_packed_arr_push(uargs, @intFromPtr(__home_rt_str_from_lit("3.5", 3)));
    _ = __home_rt_packed_arr_push(uargs, @intFromPtr(__home_rt_str_from_lit("extra", 5)));
    try testing.expectEqualStrings("hi home n=42 f=3.5 % extra", __home_rt_util_format(__home_rt_str_from_lit("hi %s n=%d f=%f %%", 18), uargs).?.slice());
    // X25519 keygen/DH, stateful streaming Hash/HMAC, Buffer.write encoding, util.stripVTControlCharacters, os.freemem
    const x_a = __home_rt_crypto_x25519_keygen().?;
    const x_b = __home_rt_crypto_x25519_keygen().?;
    const s_ab = __home_rt_crypto_x25519_dh(x_a, x_b).?;
    const s_ba = __home_rt_crypto_x25519_dh(x_b, x_a).?;
    try testing.expectEqual(@as(u64, 32), s_ab.len);
    try testing.expectEqualStrings(__home_rt_u8_to_hex(s_ab).?.slice(), __home_rt_u8_to_hex(s_ba).?.slice());
    const hst = __home_rt_crypto_hash_new(0).?;
    _ = __home_rt_crypto_hash_update_str(hst, __home_rt_str_from_lit("hel", 3));
    _ = __home_rt_crypto_hash_update_buf(hst, __home_rt_utf8_encode(__home_rt_str_from_lit("lo", 2)));
    try testing.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", __home_rt_crypto_hash_digest_fmt(hst, 0).?.slice());
    try testing.expectEqual(@as(u64, 32), __home_rt_crypto_hash_digest_buf(hst).?.len);
    const hmst = __home_rt_crypto_hmac_new_buf(0, __home_rt_utf8_encode(__home_rt_str_from_lit("key", 3))).?;
    _ = __home_rt_crypto_hash_update_str(hmst, __home_rt_str_from_lit("msg", 3));
    try testing.expectEqualStrings("2d93cbc1be167bcb1637a4a23cbff01a7878f0c50ee833954ea5221bb1b8c628", __home_rt_crypto_hash_digest_fmt(hmst, 0).?.slice());
    const wbuf = __home_rt_buf_alloc(6, 0x2e).?;
    try testing.expectEqual(@as(i64, 2), __home_rt_buf_write_enc(wbuf, __home_rt_str_from_lit("4869", 4), 1, 4, 2));
    try testing.expectEqual(@as(i64, 2), __home_rt_buf_write_enc(wbuf, __home_rt_str_from_lit("SGk=", 4), 3, 2, 3));
    try testing.expectEqualStrings(".HiHi.", __home_rt_utf8_decode(wbuf).?.slice());
    const u8buf = __home_rt_buf_alloc(4, 0x5f).?;
    try testing.expectEqual(@as(i64, 2), __home_rt_buf_write_enc(u8buf, __home_rt_str_from_lit("hi€", 5), 0, 4, 0));
    try testing.expectEqualStrings("hi__", __home_rt_utf8_decode(u8buf).?.slice());
    const vt_in = "\x1b[31mhello\x1b[0m \x1b]0;title\x07world";
    try testing.expectEqualStrings("hello world", __home_rt_util_strip_vt(__home_rt_str_from_lit(vt_in.ptr, vt_in.len)).?.slice());
    try testing.expect(__home_rt_os_freemem() > 0);
    try testing.expectEqualStrings("5", __home_rt_nanbox_to_str(Value.fromNumber(5.0).bits()).?.slice());
    try testing.expectEqualStrings("8.5", __home_rt_nanbox_to_str(Value.fromNumber(8.5).bits()).?.slice());
    try testing.expectEqualStrings("true", __home_rt_nanbox_to_str(Value.fromBool(true).bits()).?.slice());
    try testing.expectEqualStrings("false", __home_rt_nanbox_to_str(Value.fromBool(false).bits()).?.slice());
    try testing.expectEqualStrings("null", __home_rt_nanbox_to_str(Value.nullVal().bits()).?.slice());
    try testing.expectEqualStrings("undefined", __home_rt_nanbox_to_str(Value.undefinedVal().bits()).?.slice());
}

test "AOT runtime file system: files, directories, links, times, and recursive removal" {
    const testing = std.testing;
    const S = struct {
        fn str(text: []const u8) *SimpleStr {
            return strCopyNursery(text).?;
        }

        fn join(dir: []const u8, name: []const u8) *SimpleStr {
            var buf: [4096]u8 = undefined;
            return str(std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch unreachable);
        }

        fn has(arr: *const PackedArray, name: []const u8) bool {
            for (arr.data.?[0..@intCast(arr.len)]) |bits| {
                if (std.mem.eql(u8, @as(*const SimpleStr, @ptrFromInt(bits)).slice(), name)) return true;
            }
            return false;
        }
    };

    const root_str = __home_rt_fs_mkdtemp(S.join(__home_rt_os_tmpdir().?.slice(), "home-aot-rt-")).?;
    const root = try testing.allocator.dupe(u8, root_str.slice());
    defer testing.allocator.free(root);
    try testing.expect(std.mem.indexOf(u8, root, "home-aot-rt-") != null);
    defer __home_rt_fs_rm_recursive(S.str(root));
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_stat_obj(S.str(root), 0).?.is_dir);

    // Text goes in and out unchanged, `\n` included, and names are not ASCII only.
    const file = S.join(root, "gr\u{00fc}\u{00df}e \u{20ac} \u{1F600}.txt");
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_exists(file));
    __home_rt_fs_write_str(file, S.str("one\n"), 0);
    __home_rt_fs_write_str(file, S.str("two\n"), 1);
    try testing.expectEqualStrings("one\ntwo\n", __home_rt_fs_read_str(file).?.slice());
    __home_rt_fs_write_str(file, S.str("three"), 0);
    try testing.expectEqualStrings("three", __home_rt_fs_read_str(file).?.slice());
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_exists(file));

    __home_rt_fs_truncate(file, 2);
    __home_rt_fs_utimes(file, 1_000_000_000.0, 1_234_567_890.5);
    const st = __home_rt_fs_stat_obj(file, 0).?;
    try testing.expectEqual(@as(i64, 2), st.size);
    try testing.expectEqual(@as(i64, 1), st.is_file);
    try testing.expectEqual(@as(f64, 1_234_567_890_500.0), st.mtime_ms);

    // Read only: node's `W_OK` is 2, and `R_OK` 4.
    __home_rt_fs_chmod(file, 0o444);
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_access(file, 4));
    if (is_windows or std.c.getuid() != 0) try testing.expectEqual(@as(i64, -1), __home_rt_fs_access(file, 2));
    __home_rt_fs_chmod(file, 0o644);
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_access(file, 2));

    // Directories, listed without `.` and `..`.
    const deep = S.join(root, "a/b/c");
    __home_rt_fs_mkdir(deep, 1);
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_stat_obj(deep, 0).?.is_dir);
    __home_rt_fs_copy_file(file, S.join(root, "a/copy.txt"));
    __home_rt_fs_rename(S.join(root, "a/copy.txt"), S.join(root, "a/moved.txt"));
    try testing.expectEqualStrings("th", __home_rt_fs_read_str(S.join(root, "a/moved.txt")).?.slice());
    const names = __home_rt_fs_readdir(S.join(root, "a")).?;
    try testing.expectEqual(@as(u64, 2), names.len);
    try testing.expect(S.has(names, "b") and S.has(names, "moved.txt"));
    try testing.expect(S.has(__home_rt_fs_readdir(S.str(root)).?, "gr\u{00fc}\u{00df}e \u{20ac} \u{1F600}.txt"));

    // `rmdir` leaves a directory with entries alone, and `unlink` any directory.
    __home_rt_fs_rmdir(S.join(root, "a"));
    __home_rt_fs_unlink(deep);
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_exists(deep));
    __home_rt_fs_rmdir(deep);
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_exists(deep));

    // Links. Without the right to create them, Windows leaves nothing behind.
    const link = S.join(root, "a/b/link");
    __home_rt_fs_symlink(S.str("../../kept"), link);
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_exists(link)); // dangling
    __home_rt_fs_unlink(link);
    __home_rt_fs_mkdir(S.join(root, "kept"), 0);
    __home_rt_fs_write_str(S.join(root, "kept/file"), S.str("x"), 0);
    __home_rt_fs_symlink(S.str("../../kept"), link);
    if (__home_rt_fs_stat_obj(link, 1).?.is_symlink == 1) {
        const target = __home_rt_fs_readlink(link).?.slice();
        try testing.expectEqualStrings(if (is_windows) "..\\..\\kept" else "../../kept", target);
        try testing.expectEqual(@as(i64, @intCast(target.len)), __home_rt_fs_stat_obj(link, 1).?.size);
        try testing.expectEqual(@as(i64, 1), __home_rt_fs_stat_obj(link, 0).?.is_dir);
        try testing.expectEqualStrings(__home_rt_fs_realpath(S.join(root, "kept")).?.slice(), __home_rt_fs_realpath(link).?.slice());
        try testing.expect(S.has(__home_rt_fs_readdir(link).?, "file"));
    } else try testing.expect(is_windows);

    // A read-only file goes too, and what a link points to stays.
    __home_rt_fs_write_str(S.join(root, "a/b/locked"), S.str("x"), 0);
    __home_rt_fs_chmod(S.join(root, "a/b/locked"), 0o444);
    __home_rt_fs_rm_recursive(S.join(root, "a"));
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_exists(S.join(root, "a")));
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_exists(S.join(root, "kept/file")));

    // Longer than the 260 characters Windows takes without its `\\?\` form.
    var long: [300]u8 = @splat('d');
    long[99] = '/';
    long[199] = '/';
    __home_rt_fs_mkdir(S.join(root, &long), 1);
    const long_file = S.str(S.join(S.join(root, &long).slice(), "file").slice());
    __home_rt_fs_write_str(long_file, S.str("far"), 0);
    try testing.expectEqualStrings("far", __home_rt_fs_read_str(long_file).?.slice());
    __home_rt_fs_rm_recursive(S.str(root));
    try testing.expectEqual(@as(i64, 0), __home_rt_fs_exists(S.str(root)));
}

test "AOT runtime os: every value the system reports" {
    const testing = std.testing;
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_stat_obj(__home_rt_os_homedir(), 0).?.is_dir);
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_stat_obj(__home_rt_os_tmpdir(), 0).?.is_dir);
    try testing.expectEqual(@as(i64, 1), __home_rt_fs_stat_obj(__home_rt_process_cwd(), 0).?.is_dir);
    try testing.expect(__home_rt_os_hostname().?.len > 0);
    try testing.expect(__home_rt_os_parallelism() > 0);
    try testing.expect(__home_rt_os_totalmem() > __home_rt_os_freemem());
    try testing.expect(__home_rt_os_freemem() > 0);
    try testing.expect(__home_rt_os_uptime() > 0);
    try testing.expect(__home_rt_process_pid() > 0);
    try testing.expect(__home_rt_process_ppid() > 0);
    try testing.expect(__home_rt_process_ppid() != __home_rt_process_pid());
    try testing.expect(__home_rt_process_env_get(strCopyNursery("PATH")).?.len > 0);
    try testing.expectEqual(@as(?*SimpleStr, null), __home_rt_process_env_get(strCopyNursery("HOME_AOT_RT_NOT_SET")));

    const release = __home_rt_os_release().?.slice();
    try testing.expect(std.mem.count(u8, release, ".") >= 2);
    const machine = __home_rt_os_machine().?.slice();
    const version = __home_rt_os_version().?.slice();
    const load = __home_rt_os_loadavg().?;
    try testing.expectEqual(@as(u64, 3), load.len);
    if (is_windows) {
        try testing.expect(std.mem.startsWith(u8, release, "10.0."));
        try testing.expect(std.mem.eql(u8, machine, "x86_64") or std.mem.eql(u8, machine, "arm64"));
        try testing.expect(std.mem.startsWith(u8, version, "Windows "));
        for (load.data.?[0..3]) |bits| try testing.expectEqual(@as(f64, 0.0), @as(f64, @bitCast(bits)));
    } else {
        try testing.expect(machine.len > 0 and version.len > 0);
    }
}

test "AOT runtime path: the results of path.posix" {
    if (is_windows) return error.SkipZigTest;
    const testing = std.testing;
    try testing.expectEqualStrings("/a/c/d", __home_rt_path_normalize(__home_rt_str_from_lit("/a/b/../c/./d", 13)).?.slice());
    try testing.expectEqualStrings("file", __home_rt_path_basename(__home_rt_str_from_lit("/a/b/file.ts", 12), __home_rt_str_from_lit(".ts", 3)).?.slice());
    try testing.expectEqualStrings("/a/b", __home_rt_path_dirname(__home_rt_str_from_lit("/a/b/c.ts", 9)).?.slice());
    try testing.expectEqualStrings(".md", __home_rt_path_extname(__home_rt_str_from_lit("index.coffee.md", 15)).?.slice());
    try testing.expectEqualStrings("", __home_rt_path_extname(__home_rt_str_from_lit(".index", 6)).?.slice());
    try testing.expectEqual(@as(i64, 1), __home_rt_path_is_absolute(__home_rt_str_from_lit("/usr/bin", 8)));
    try testing.expectEqual(@as(i64, 0), __home_rt_path_is_absolute(__home_rt_str_from_lit("rel/path", 8)));
    const r_segs = __home_rt_packed_arr_new(4).?;
    _ = __home_rt_packed_arr_push(r_segs, @intFromPtr(__home_rt_str_from_lit("/a/b", 4)));
    _ = __home_rt_packed_arr_push(r_segs, @intFromPtr(__home_rt_str_from_lit("c", 1)));
    _ = __home_rt_packed_arr_push(r_segs, @intFromPtr(__home_rt_str_from_lit("../d", 4)));
    try testing.expectEqualStrings("/a/b/d", __home_rt_path_resolve(r_segs).?.slice());
    try testing.expectEqualStrings(
        "../../impl/bbb",
        __home_rt_path_relative(
            __home_rt_str_from_lit("/data/orandea/test/aaa", 22),
            __home_rt_str_from_lit("/data/orandea/impl/bbb", 22),
        ).?.slice(),
    );
    const pex = __home_rt_str_from_lit("/home/user/dir/file.txt", 23);
    try testing.expectEqualStrings("/", __home_rt_path_parse_part(pex, 0).?.slice());
    try testing.expectEqualStrings("/home/user/dir", __home_rt_path_parse_part(pex, 1).?.slice());
    try testing.expectEqualStrings("file.txt", __home_rt_path_parse_part(pex, 2).?.slice());
    try testing.expectEqualStrings(".txt", __home_rt_path_parse_part(pex, 3).?.slice());
    try testing.expectEqualStrings("file", __home_rt_path_parse_part(pex, 4).?.slice());
    try testing.expectEqualStrings(
        "/a/b/idx.ts",
        __home_rt_path_format(
            __home_rt_str_from_lit("/a/b", 4),
            null,
            null,
            __home_rt_str_from_lit("idx", 3),
            __home_rt_str_from_lit(".ts", 3),
        ).?.slice(),
    );
    // `path_posix.zig` has the many cases. These go through the calls programs make.
    const S = PathTest;
    try S.expect("/a/b", __home_rt_path_join(S.arr(&.{ "/a", "", "c/../b" })));
    try S.expect(".", __home_rt_path_join(null));
    try S.expect("", __home_rt_path_extname(S.str("..")));
    try S.expect("a/", __home_rt_path_basename(S.str("a/"), S.str("xa")));
    try S.expect("//", __home_rt_path_dirname(S.str("//a")));
    try S.expect("/a/x.ts", __home_rt_path_format(S.str("/a"), null, null, S.str("x"), S.str("ts")));
    try S.expect("/ab", __home_rt_path_format(null, S.str("/a"), S.str("b"), null, null));
    try S.expect("/a//b", __home_rt_path_format(S.str("/a/"), null, S.str("b"), null, null));
    const cwd = __home_rt_process_cwd().?.slice();
    try S.expect(cwd, __home_rt_path_resolve(null));
    try S.expect(cwd, __home_rt_path_resolve(S.arr(&.{""})));
    try S.expect(__home_rt_path_join(S.arr(&.{ cwd, "a" })).?.slice(), __home_rt_path_resolve(S.arr(&.{"a"})));
    try S.expect("a", __home_rt_path_relative(S.str(cwd), S.str("a")));
}

/// Values for the tests of `path`.
const PathTest = struct {
    fn str(text: []const u8) ?*const SimpleStr {
        return strCopyNursery(text);
    }

    fn arr(texts: []const []const u8) ?*const PackedArray {
        const out = __home_rt_packed_arr_new(@intCast(@max(texts.len, 1))).?;
        for (texts) |text| _ = __home_rt_packed_arr_push(out, @intFromPtr(str(text).?));
        return out;
    }

    fn expect(expected: []const u8, actual: ?*const SimpleStr) !void {
        try std.testing.expectEqualStrings(expected, actual.?.slice());
    }
};

test "AOT runtime path: the results of path.win32" {
    if (!is_windows) return error.SkipZigTest;
    const testing = std.testing;
    const S = PathTest;
    // `path_win32.zig` has the many cases. These go through the calls programs make.
    try S.expect("C:\\a\\c\\d", __home_rt_path_normalize(S.str("C:/a/b/../c/./d")));
    try S.expect("\\\\server\\share\\a", __home_rt_path_join(S.arr(&.{ "//server/share", "b", "../a" })));
    try S.expect(".", __home_rt_path_join(S.arr(&.{})));
    try S.expect("file", __home_rt_path_basename(S.str("C:\\a/file.ts"), S.str(".ts")));
    try S.expect("file.ts", __home_rt_path_basename(S.str("C:file.ts"), null));
    try S.expect("C:\\", __home_rt_path_dirname(S.str("C:\\a")));
    try S.expect(".md", __home_rt_path_extname(S.str("a.b\\index.coffee.md")));
    try testing.expectEqual(@as(i64, 1), __home_rt_path_is_absolute(S.str("C:\\x")));
    try testing.expectEqual(@as(i64, 1), __home_rt_path_is_absolute(S.str("/x")));
    try testing.expectEqual(@as(i64, 0), __home_rt_path_is_absolute(S.str("C:x")));

    try S.expect("C:\\a\\b\\d", __home_rt_path_resolve(S.arr(&.{ "C:\\a\\b", "c", "../d" })));
    const cwd = __home_rt_process_cwd().?.slice();
    try testing.expectEqual(@as(i64, 1), __home_rt_path_is_absolute(S.str(cwd)));
    try S.expect(cwd, __home_rt_path_resolve(S.arr(&.{})));
    try S.expect(cwd, __home_rt_path_resolve(null));
    try S.expect(__home_rt_path_join(S.arr(&.{ cwd, "a" })).?.slice(), __home_rt_path_resolve(S.arr(&.{"a"})));
    try S.expect("a", __home_rt_path_relative(S.str(""), S.str("a")));
    if (std.ascii.isAlphabetic(cwd[0])) {
        // The root of the drive of the current directory, and `a` on that drive.
        try S.expect(cwd[0..3], __home_rt_path_resolve(S.arr(&.{"/"})));
        try S.expect(__home_rt_path_join(S.arr(&.{ cwd, "a" })).?.slice(), __home_rt_path_resolve(S.arr(&.{&.{ cwd[0], ':', 'a' }})));
    }

    try S.expect("..\\..\\impl\\bbb", __home_rt_path_relative(S.str("C:\\orandea\\test\\aaa"), S.str("c:/orandea/impl/bbb")));
    try S.expect("D:\\b", __home_rt_path_relative(S.str("C:\\a"), S.str("D:\\b")));
    // The case of letters outside ASCII, some of which change their length in bytes.
    try S.expect("x", __home_rt_path_relative(S.str("C:\\\u{c9}\u{23a}"), S.str("C:\\\u{e9}\u{2c65}\\x")));

    const file = S.str("\\\\server\\share\\dir\\file.txt");
    for ([_][]const u8{ "\\\\server\\share\\", "\\\\server\\share\\dir", "file.txt", ".txt", "file", "" }, 0..) |part, kind| {
        try S.expect(part, __home_rt_path_parse_part(file, @intCast(kind)));
    }
    try S.expect("C:\\a\\idx.ts", __home_rt_path_format(S.str("C:\\a"), null, null, S.str("idx"), S.str("ts")));
    try S.expect("C:\\idx.ts", __home_rt_path_format(null, S.str("C:\\"), S.str("idx.ts"), null, null));
}

/// The program and the client of the test of the HTTP server.
const HttpTest = struct {
    var server: *AotHttpServer = undefined;
    var listening = false;
    var closed = false;
    var big: []u8 = &.{};
    /// Responses that end in a timer, and the last one that did.
    var late: [8]struct { res: AotHttpResHandle, req: u64 } = undefined;
    var late_first: usize = 0;
    var late_end: usize = 0;
    var ended: AotHttpResHandle = 0;
    var closed_before_last_response = false;

    fn onTimer() callconv(.c) void {
        const next = late[late_first];
        const url = reqField(next.req, "url");
        late_first += 1;
        closed_before_last_response = closed;
        _ = __home_rt_http_res_write_head(next.res, 201, Value.undefinedVal().bits());
        __home_rt_http_res_end(next.res, url);
        __home_rt_http_res_end(next.res, url);
        ended = next.res;
    }

    fn onListening() callconv(.c) void {
        listening = true;
    }

    fn onClosed() callconv(.c) void {
        closed = true;
    }

    fn reqField(req: u64, name: []const u8) *const SimpleStr {
        return compiledStr(Value.fromBits(__home_rt_get_prop_dyn(req, name.ptr, name.len))).?;
    }

    fn onRequest(req: u64, res: AotHttpResHandle) callconv(.c) void {
        const method = reqField(req, "method");
        const url_str = reqField(req, "url");
        const url = url_str.slice();
        // The response of an earlier request on this connection must not be mixed up with this one.
        __home_rt_http_res_end(ended, __home_rt_str_from_lit("stale", 5));
        if (std.mem.eql(u8, url, "/big")) {
            const body: SimpleStr = .{ .ptr = big.ptr, .len = big.len };
            __home_rt_http_res_end(res, &body);
        } else if (std.mem.startsWith(u8, url, "/late")) {
            late[late_end] = .{ .res = res, .req = req };
            @atomicStore(usize, &late_end, late_end + 1, .release);
            _ = __home_rt_set_timeout(&.{ .fn_ptr = @ptrCast(&onTimer), .env = null }, 100);
        } else if (std.mem.eql(u8, url, "/stop")) {
            __home_rt_http_res_end(res, __home_rt_str_from_lit("bye", 3));
            __home_rt_http_server_close(server, &.{ .fn_ptr = @ptrCast(&onClosed), .env = null });
        } else if (std.mem.eql(u8, url, "/own-length")) {
            httpHeaderAppend(&HttpConn.of(res).?.res, "content-length", Value.fromI64(3));
            __home_rt_http_res_end(res, __home_rt_str_from_lit("own", 3));
        } else if (std.mem.eql(u8, url, "/own-chunks")) {
            httpHeaderAppend(&HttpConn.of(res).?.res, "Transfer-Encoding", Value.fromBits(__home_rt_str_new(getDefaultRuntime().?, "chunked", 7)));
            const body: SimpleStr = .{ .ptr = big.ptr, .len = if (method.len == 3) 5000 else 0 };
            __home_rt_http_res_end(res, &body);
        } else if (std.mem.eql(u8, url, "/none")) {
            _ = __home_rt_http_res_write_head(res, 204, Value.undefinedVal().bits());
            __home_rt_http_res_end(res, __home_rt_str_from_lit("none", 4));
        } else {
            _ = __home_rt_http_res_write_head(res, 404, Value.undefinedVal().bits());
            httpHeaderAppend(&HttpConn.of(res).?.res, "X-Method", Value.fromBits(__home_rt_str_new(getDefaultRuntime().?, method.ptr, @intCast(method.len))));
            __home_rt_http_res_end(res, url_str);
        }
    }

    fn client(result: *anyerror!void) void {
        result.* = requests();
        // Without this a failure above would leave the server waiting for `/stop`.
        if (std.meta.isError(result.*)) @atomicStore(bool, &server.running, false, .seq_cst);
    }

    fn connect() !std.Io.net.Stream {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(@intCast(server.port)) };
        return address.connect(std.testing.io, .{ .mode = .stream });
    }

    fn send(stream: std.Io.net.Stream, text: []const u8) !void {
        var writer = stream.writer(std.testing.io, &.{});
        try writer.interface.writeAll(text);
    }

    fn expect(reader: *std.Io.Reader, expected: []const u8) !void {
        const actual = try reader.readAlloc(std.testing.allocator, expected.len);
        defer std.testing.allocator.free(actual);
        // Not `expectEqualStrings`, which would print all of a big body.
        if (!std.mem.eql(u8, expected, actual)) return error.UnexpectedResponse;
    }

    /// Waits until the handler has seen `count` requests for a late response.
    fn waitForLate(count: usize) !void {
        for (0..10_000) |_| {
            if (@atomicLoad(usize, &late_end, .acquire) >= count) return;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.RequestNotHandled;
    }

    fn requests() !void {
        const io = std.testing.io;
        const first = try connect();
        defer first.close(io);
        const second = try connect();
        defer second.close(io);
        var first_buf: [4096]u8 = undefined;
        var second_buf: [4096]u8 = undefined;
        var first_reader = first.reader(io, &first_buf);
        var second_reader = second.reader(io, &second_buf);

        // Two connections at once, with more than one request on the same one.
        try send(first, "GET /a HTTP/1.1\r\nHost: x\r\n\r\n");
        try expect(&first_reader.interface, "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 2\r\n\r\n/a");
        try send(second, "POST /b?c=1 HTTP/1.1\r\nHost: x\r\n\r\n");
        try expect(&second_reader.interface, "HTTP/1.1 404 Not Found\r\nX-Method: POST\r\nContent-Length: 6\r\n\r\n/b?c=1");
        try send(first, "GET /d HTTP/1.1\r\nHost: x\r\n\r\n");
        try expect(&first_reader.interface, "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 2\r\n\r\n/d");

        // `Connection: close` ends the connection after the response.
        const third = try connect();
        defer third.close(io);
        var third_buf: [64]u8 = undefined;
        var third_reader = third.reader(io, &third_buf);
        try send(third, "GET /e HTTP/1.1\r\nConnection: close\r\n\r\n");
        try expect(&third_reader.interface, "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 2\r\n\r\n/e");
        try std.testing.expectError(error.EndOfStream, third_reader.interface.takeByte());

        // The second response starts while the first is still unread, so the socket is full.
        try send(second, "GET /big HTTP/1.1\r\n\r\n");
        try io.sleep(.fromMilliseconds(200), .awake);
        try send(second, "GET /big HTTP/1.1\r\n\r\n");
        try io.sleep(.fromMilliseconds(200), .awake);
        for (0..2) |_| {
            try expect(&second_reader.interface, "HTTP/1.1 200 OK\r\nContent-Length: 8388608\r\n\r\n");
            try expect(&second_reader.interface, big);
        }

        // A request that arrives in pieces.
        for ([_][]const u8{ "GET /spl", "it HTTP/1.1\r\nHo", "st: x\r\n\r", "\n" }) |piece| {
            try send(first, piece);
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        try expect(&first_reader.interface, "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 6\r\n\r\n/split");

        // Headers and bodies bigger than one read, and requests sent without waiting.
        const filler: [40_000]u8 = @splat('x');
        try send(first, "GET /headers HTTP/1.1\r\nCookie: " ++ filler[0..12_000] ++ "\r\n\r\n" ++
            "POST /length HTTP/1.1\r\nContent-Length: 40000\r\n\r\n" ++ filler ++
            "PUT /chunked HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "9c40;a=b\r\n" ++ filler ++ "\r\n5\r\nGET /\r\n0\r\nTrailer: x\r\n\r\n" ++
            "GET /last HTTP/1.1\r\n\r\n");
        try expect(&first_reader.interface, "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 8\r\n\r\n/headers" ++
            "HTTP/1.1 404 Not Found\r\nX-Method: POST\r\nContent-Length: 7\r\n\r\n/length" ++
            "HTTP/1.1 404 Not Found\r\nX-Method: PUT\r\nContent-Length: 8\r\n\r\n/chunked" ++
            "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 5\r\n\r\n/last");

        // Where a response ends, when it is not at the `Content-Length` of the server.
        try send(first, "GET /own-length HTTP/1.1\r\n\r\nGET /own-chunks HTTP/1.1\r\n\r\nPOST /own-chunks HTTP/1.1\r\n\r\n" ++
            "GET /none HTTP/1.1\r\n\r\nHEAD /head HTTP/1.1\r\n\r\nHEAD /own-length HTTP/1.1\r\n\r\nPUT /g HTTP/1.0\r\nConnection: keep-alive\r\n\r\n");
        try expect(&first_reader.interface, "HTTP/1.1 200 OK\r\ncontent-length: 3\r\n\r\nown" ++
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1388\r\n");
        try expect(&first_reader.interface, big[0..5000]);
        try expect(&first_reader.interface, "\r\n0\r\n\r\n" ++
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n" ++
            "HTTP/1.1 204 No Content\r\n\r\n" ++
            "HTTP/1.1 404 Not Found\r\nX-Method: HEAD\r\n\r\n" ++
            "HTTP/1.1 200 OK\r\ncontent-length: 3\r\n\r\n" ++
            "HTTP/1.1 404 Not Found\r\nX-Method: PUT\r\nConnection: keep-alive\r\nContent-Length: 2\r\n\r\n/g");

        // Requests that end the connection: the first only after its body.
        const ending = [_][2][]const u8{
            .{
                "POST /f HTTP/1.1\r\nConnection: close\r\nContent-Length: 40000\r\n\r\n" ++ filler,
                "HTTP/1.1 404 Not Found\r\nX-Method: POST\r\nContent-Length: 2\r\n\r\n/f",
            },
            .{ "GET /h HTTP/1.0\r\n\r\n", "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 2\r\n\r\n/h" },
            .{ "nonsense\r\n\r\n", "HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n" },
            .{ filler[0..16_384], "HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\n\r\n" },
        };
        for (ending) |case| {
            const stream = try connect();
            defer stream.close(io);
            var buf: [256]u8 = undefined;
            var reader = stream.reader(io, &buf);
            try send(stream, case[0]);
            try expect(&reader.interface, case[1]);
            try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
        }

        // Responses that end after the handler returned: they do not hold up other
        // clients, and requests behind them on the same connection wait.
        try send(first, "GET /late1 HTTP/1.1\r\n\r\nGET /i HTTP/1.1\r\n\r\nGET /late2 HTTP/1.1\r\n\r\nGET /j HTTP/1.1\r\n\r\n");
        try send(second, "GET /k HTTP/1.1\r\n\r\n");
        try expect(&second_reader.interface, "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 2\r\n\r\n/k");
        try expect(&first_reader.interface, "HTTP/1.1 201 Created\r\nContent-Length: 6\r\n\r\n/late1" ++
            "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 2\r\n\r\n/i" ++
            "HTTP/1.1 201 Created\r\nContent-Length: 6\r\n\r\n/late2" ++
            "HTTP/1.1 404 Not Found\r\nX-Method: GET\r\nContent-Length: 2\r\n\r\n/j");

        // A client that is gone before its response, and one that only stopped sending.
        const gone = try connect();
        try send(gone, "GET /late3 HTTP/1.1\r\n\r\n");
        try waitForLate(3);
        gone.close(io);
        const half = try connect();
        defer half.close(io);
        var half_buf: [64]u8 = undefined;
        var half_reader = half.reader(io, &half_buf);
        try send(half, "GET /late4 HTTP/1.1\r\n\r\n");
        try half.shutdown(io, .send);
        try expect(&half_reader.interface, "HTTP/1.1 201 Created\r\nContent-Length: 6\r\n\r\n/late4");
        try std.testing.expectError(error.EndOfStream, half_reader.interface.takeByte());

        // A closed server still sends the responses it owes.
        try send(second, "GET /late5 HTTP/1.1\r\n\r\n");
        try waitForLate(5);
        try send(first, "GET /stop HTTP/1.1\r\n\r\n");
        try expect(&first_reader.interface, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nbye");
        try expect(&second_reader.interface, "HTTP/1.1 201 Created\r\nContent-Length: 6\r\n\r\n/late5");
    }
};

test "AOT runtime http: a server answers requests until it is closed" {
    const testing = std.testing;
    const T = HttpTest;
    T.big = try testing.allocator.alloc(u8, 8 << 20);
    defer testing.allocator.free(T.big);
    for (T.big, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% (i >> 8));

    T.server = __home_rt_http_create_server(&.{ .fn_ptr = @ptrCast(&T.onRequest), .env = null }).?;
    defer std.heap.c_allocator.destroy(T.server);
    try testing.expectEqual(T.server, __home_rt_http_server_listen(T.server, 0, null, &.{ .fn_ptr = @ptrCast(&T.onListening), .env = null }).?);
    try testing.expect(T.listening and T.server.running);
    const port = __home_rt_http_server_address_port(T.server);
    try testing.expect(port > 0 and port <= 65535);

    // The port is taken now, so a second server does not start.
    const other = __home_rt_http_create_server(&T.server.handler).?;
    defer std.heap.c_allocator.destroy(other);
    _ = __home_rt_http_server_listen(other, port, null, null);
    try testing.expect(!other.running);

    var result: anyerror!void = {};
    const thread = try std.Thread.spawn(.{}, T.client, .{&result});
    __home_rt_drain_event_loop();
    thread.join();
    try result;
    try testing.expect(T.closed and !T.server.running);
    try testing.expect(!T.closed_before_last_response);
    // `req` outlives its connection.
    for (T.late[0..T.late_first], 1..) |late, n| {
        try testing.expectEqual('0' + n, T.reqField(late.req, "url").slice()["/late".len]);
    }
    try testing.expectEqual(@as(usize, 5), T.late_first);
}
