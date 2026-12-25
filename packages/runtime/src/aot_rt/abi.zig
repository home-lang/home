//! Stable C/Zig Runtime ABI (`libhome-aot-rt`) called directly by AOT-compiled native code (#1077, D017).
//!
//! All values cross in 64-bit registers as NaN-boxed `u64` (`nanbox.Value`). Zero FFI marshalling,
//! zero JIT threads, zero parser/bytecode VM unless explicitly enabled.

const std = @import("std");
const nb = @import("nanbox.zig");
const cs = @import("compiled_shape.zig");
const sm = @import("stackmap.zig");
const fm = @import("feature_mask.zig");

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
    promises: std.ArrayListUnmanaged(*PromiseCell) = .empty,
    pc_table: []const PcLocation = &.{},
    /// Optional captured stdout buffer for deterministic in-process testing.
    test_stdout: ?*std.ArrayListUnmanaged(u8) = null,

    pub fn create(allocator: std.mem.Allocator, features: fm.RuntimeFeatureMask) !*AotRuntime {
        const rt = try allocator.create(AotRuntime);
        errdefer allocator.destroy(rt);
        rt.* = .{
            .allocator = allocator,
            .heap = try AotHeap.init(allocator, 256 * 1024),
            .features = features,
        };
        return rt;
    }

    pub fn destroy(self: *AotRuntime) void {
        for (self.promises.items) |p| {
            p.waiters.deinit(self.allocator);
            self.allocator.destroy(p);
        }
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
        _ = std.c.write(1, bytes.ptr, bytes.len);
    }
};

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
            return Value.fromI64(v.asPtr(StrCell).len).bits();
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
    if (ic) |slot| {
        if (slot.cached_shape == obj.shape and obj.overflow == null) {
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
        if (obj.shape.findField(key)) |f| {
            slot.cached_shape = obj.shape;
            slot.slot_index = f.slot_index;
            slot.kind = f.kind;
        }
    }
    return obj.getProperty(key).bits();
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
    if ((obj.flags & cs.ObjectFlags.frozen) != 0 or obj.shape.isFrozen()) return val_bits;

    // Monomorphic IC fast path: O(1) inline slot write without key hash/search.
    if (ic) |slot| {
        if (slot.cached_shape == obj.shape and obj.overflow == null) {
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

    const key = key_ptr[0..key_len];
    const val = Value.fromBits(val_bits);
    if (obj.shape.findField(key)) |f| {
        if (ic) |slot| {
            slot.cached_shape = obj.shape;
            slot.slot_index = f.slot_index;
            slot.kind = f.kind;
        }
        if (obj.overflow) |ov| {
            if (f.slot_index < 64) {
                ov.deleted_inline_mask &= ~(@as(u64, 1) << @intCast(f.slot_index));
            }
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

    _ = obj.setProperty(rt.allocator, key, val) catch false;
    if (obj.overflow != null) rt.heap.has_overflow_maps = true;
    return val_bits;
}

pub export fn __home_rt_alloc_array(rt: *AotRuntime, initial_cap: u32) callconv(.c) u64 {
    const cap = @max(initial_cap, 4);
    const mem = rt.heap.allocRawUninit(@sizeOf(sm.ArrayCell)) catch return Value.undefinedVal().bits();
    const arr: *sm.ArrayCell = @ptrCast(mem.ptr);
    const backing = rt.allocator.alloc(Value, cap) catch return Value.undefinedVal().bits();
    rt.heap.aux_value_allocs.append(rt.allocator, backing) catch {};
    arr.* = .{
        .gc = nb.GcHeader.init(.array, @sizeOf(sm.ArrayCell), false),
        .len = 0,
        .cap = cap,
        .data = backing.ptr,
    };
    return Value.fromArrayPtr(arr).bits();
}

pub export fn __home_rt_array_push(rt: *AotRuntime, arr_bits: u64, val_bits: u64) callconv(.c) u64 {
    const v = Value.fromBits(arr_bits);
    if (v.tag() != .array) return Value.fromI64(0).bits();
    const arr = v.asPtr(sm.ArrayCell);
    if (arr.len >= arr.cap) {
        const new_cap = @max(arr.cap * 2, 8);
        const new_buf = rt.allocator.alloc(Value, new_cap) catch return Value.fromI64(arr.len).bits();
        if (arr.data) |old| {
            @memcpy(new_buf[0..arr.len], old[0..arr.len]);
            // Replace the old backing slice entry in aux_value_allocs and free it immediately
            // so repeated array growth never leaks O(N) dead backing buffers.
            var replaced = false;
            for (rt.heap.aux_value_allocs.items) |*slot| {
                if (slot.ptr == old) {
                    rt.allocator.free(slot.*);
                    slot.* = new_buf;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) {
                rt.heap.aux_value_allocs.append(rt.allocator, new_buf) catch {};
            }
        } else {
            rt.heap.aux_value_allocs.append(rt.allocator, new_buf) catch {};
        }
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
    const mem = rt.heap.allocRaw(@sizeOf(sm.ClosureCell)) catch return Value.undefinedVal().bits();
    const clo: *sm.ClosureCell = @ptrCast(mem.ptr);
    var env_ptr: ?[*]Value = null;
    if (env_len > 0) {
        const env = rt.allocator.alloc(Value, env_len) catch return Value.undefinedVal().bits();
        @memset(env, Value.undefinedVal());
        rt.heap.aux_value_allocs.append(rt.allocator, env) catch {};
        env_ptr = env.ptr;
    }
    clo.* = .{
        .gc = nb.GcHeader.init(.closure, @sizeOf(sm.ClosureCell), false),
        .fn_ptr = fn_ptr,
        .arity = arity,
        .env_len = env_len,
        .env = env_ptr,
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
        const sa = av.asPtr(StrCell);
        const sb = bv.asPtr(StrCell);
        if (sa.len == 0) return b_bits;
        if (sb.len == 0) return a_bits;
        const s = rt.heap.allocStringConcat(sa.ptr[0..sa.len], sb.ptr[0..sb.len]) catch return Value.undefinedVal().bits();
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
    return Value.fromBool(Value.fromBits(a_bits).toNumber() < Value.fromBits(b_bits).toNumber()).bits();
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
    rt.promises.append(rt.allocator, p) catch {};
    return p;
}

pub export fn __home_rt_promise_resolve(rt: *AotRuntime, p: *PromiseCell, val_bits: u64) callconv(.c) void {
    if (p.state != .pending) return;
    p.state = .fulfilled;
    p.result_bits = val_bits;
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

pub export fn __home_rt_promise_reject(rt: *AotRuntime, p: *PromiseCell, err_bits: u64) callconv(.c) void {
    if (p.state != .pending) return;
    p.state = .rejected;
    p.result_bits = err_bits;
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
    rt: *AotRuntime,
    p: *PromiseCell,
    resume_fn: *const fn (*AotRuntime, *anyopaque, u64, bool) callconv(.c) void,
    state_ptr: *anyopaque,
) callconv(.c) void {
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

pub export fn __home_rt_run_microtasks(rt: *AotRuntime) callconv(.c) void {
    var cursor: usize = 0;
    while (cursor < rt.microtasks.items.len) : (cursor += 1) {
        const task = rt.microtasks.items[cursor];
        task.resume_fn(rt, task.state_ptr, task.value_bits, task.is_throw);
    }
    rt.microtasks.clearRetainingCapacity();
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
/// Layout: `ptr` at +0, `len` at +8 (16 bytes total).
pub const SimpleStr = extern struct {
    ptr: [*]const u8,
    len: u64,

    pub fn slice(self: *const SimpleStr) []const u8 {
        return self.ptr[0..self.len];
    }
};

/// Unboxed contiguous 64-bit element array (`i64` or `f64` bit patterns) for Tier-A AOT code.
/// Fixed ABI layout allows inline bounds-checked loads/stores and NEON/SSE2 SIMD loops:
/// `data` at +0, `len` at +8, `cap` at +16.
pub const PackedArray = extern struct {
    data: ?[*]u64,
    len: u64,
    cap: u64,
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

    fn allocUninit(self: *BumpNursery, bytes: usize) ?[*]align(8) u8 {
        const aligned = std.mem.alignForward(usize, @max(bytes, 8), 8);
        if (self.cur) |p| {
            const addr = @intFromPtr(p);
            if (addr + aligned <= self.end) {
                const next_addr = addr + aligned;
                self.cur = @ptrFromInt(next_addr);
                return p;
            }
        }
        const slab_cap = std.mem.alignForward(usize, @max(aligned * 2, 256 * 1024), 4096);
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
        const aligned = std.mem.alignForward(usize, @max(bytes, 8), 8);
        const p = self.allocUninit(aligned) orelse return null;
        @memset(p[0..aligned], 0);
        return p;
    }
};

threadlocal var g_nursery: BumpNursery = .{};
threadlocal var g_simple_exc_active: bool = false;
threadlocal var g_simple_exc_bits: u64 = Value.undefinedVal().bits();

fn formatF64Into(buf: []u8, v: f64, newline: bool) ?[]const u8 {
    if (std.math.isNan(v)) return if (newline) "NaN\n" else "NaN";
    if (std.math.isPositiveInf(v)) return if (newline) "Infinity\n" else "Infinity";
    if (std.math.isNegativeInf(v)) return if (newline) "-Infinity\n" else "-Infinity";
    if (@floor(v) == v and @abs(v) < 9007199254740992.0) {
        const iv: i64 = @intFromFloat(v);
        return if (newline)
            std.fmt.bufPrint(buf, "{d}\n", .{iv}) catch null
        else
            std.fmt.bufPrint(buf, "{d}", .{iv}) catch null;
    }
    return if (newline)
        std.fmt.bufPrint(buf, "{d}\n", .{v}) catch null
    else
        std.fmt.bufPrint(buf, "{d}", .{v}) catch null;
}

/// Direct runtime-free stdout print helpers for unboxed AOT-compiled `console.log`.
pub export fn __home_rt_console_log_i64(n: i64) callconv(.c) void {
    var buf: [32]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "{d}\n", .{n}) catch return;
    _ = std.c.write(1, txt.ptr, txt.len);
}

pub export fn __home_rt_console_log_f64(v: f64) callconv(.c) void {
    var buf: [64]u8 = undefined;
    const txt = formatF64Into(&buf, v, true) orelse return;
    _ = std.c.write(1, txt.ptr, txt.len);
}

pub export fn __home_rt_console_write_i64(n: i64) callconv(.c) void {
    var buf: [32]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return;
    _ = std.c.write(1, txt.ptr, txt.len);
}

pub export fn __home_rt_console_write_f64(v: f64) callconv(.c) void {
    var buf: [64]u8 = undefined;
    const txt = formatF64Into(&buf, v, false) orelse return;
    _ = std.c.write(1, txt.ptr, txt.len);
}

pub export fn __home_rt_console_write_str(s: ?*const SimpleStr) callconv(.c) void {
    const str = s orelse {
        const u = "undefined";
        _ = std.c.write(1, u.ptr, u.len);
        return;
    };
    const bytes = str.slice();
    if (bytes.len > 0) _ = std.c.write(1, bytes.ptr, bytes.len);
}

pub export fn __home_rt_console_write_val(val_bits: u64) callconv(.c) void {
    const v = Value.fromBits(val_bits);
    if (v.isNumber()) {
        __home_rt_console_write_f64(v.asNumber());
        return;
    }
    switch (v.tag() orelse .undefined) {
        .undefined => {
            const s = "undefined";
            _ = std.c.write(1, s.ptr, s.len);
            return;
        },
        .null => {
            const s = "null";
            _ = std.c.write(1, s.ptr, s.len);
            return;
        },
        .boolean => {
            const s = if (v.asBool()) "true" else "false";
            _ = std.c.write(1, s.ptr, s.len);
            return;
        },
        .closure => {
            const s = "[Function]";
            _ = std.c.write(1, s.ptr, s.len);
            return;
        },
        .string => {
            const sc = v.asPtr(StrCell);
            if (sc.len > 0) _ = std.c.write(1, sc.ptr, sc.len);
            return;
        },
        else => {},
    }
    const txt = formatValueAlloc(std.heap.c_allocator, v) catch return;
    defer std.heap.c_allocator.free(txt);
    if (txt.len > 0) _ = std.c.write(1, txt.ptr, txt.len);
}

pub export fn __home_rt_console_write_space() callconv(.c) void {
    const sp = " ";
    _ = std.c.write(1, sp.ptr, 1);
}

pub export fn __home_rt_console_write_nl() callconv(.c) void {
    const nl = "\n";
    _ = std.c.write(1, nl.ptr, 1);
}

pub export fn __home_rt_console_log_str(s: ?*const SimpleStr) callconv(.c) void {
    const str = s orelse {
        const u = "undefined\n";
        _ = std.c.write(1, u.ptr, u.len);
        return;
    };
    const bytes = str.slice();
    // Single-syscall stack buffer fast path for strings <= 4095 bytes (zero malloc!).
    if (bytes.len < 4096) {
        var stack_buf: [4096]u8 = undefined;
        @memcpy(stack_buf[0..bytes.len], bytes);
        stack_buf[bytes.len] = '\n';
        _ = std.c.write(1, &stack_buf, bytes.len + 1);
        return;
    }
    _ = std.c.write(1, bytes.ptr, bytes.len);
    const nl = "\n";
    _ = std.c.write(1, nl.ptr, 1);
}

pub export fn __home_rt_console_log_val(val_bits: u64) callconv(.c) void {
    const v = Value.fromBits(val_bits);
    if (v.isNumber()) {
        __home_rt_console_log_f64(v.asNumber());
        return;
    }
    switch (v.tag() orelse .undefined) {
        .undefined => {
            const s = "undefined\n";
            _ = std.c.write(1, s.ptr, s.len);
            return;
        },
        .null => {
            const s = "null\n";
            _ = std.c.write(1, s.ptr, s.len);
            return;
        },
        .boolean => {
            const s = if (v.asBool()) "true\n" else "false\n";
            _ = std.c.write(1, s.ptr, s.len);
            return;
        },
        .closure => {
            const s = "[Function]\n";
            _ = std.c.write(1, s.ptr, s.len);
            return;
        },
        .string => {
            const sc = v.asPtr(StrCell);
            const ss = SimpleStr{ .ptr = sc.ptr, .len = sc.len };
            __home_rt_console_log_str(&ss);
            return;
        },
        else => {},
    }
    const txt = formatValueAlloc(std.heap.c_allocator, v) catch return;
    defer std.heap.c_allocator.free(txt);
    if (txt.len < 4096) {
        var stack_buf: [4096]u8 = undefined;
        @memcpy(stack_buf[0..txt.len], txt);
        stack_buf[txt.len] = '\n';
        _ = std.c.write(1, &stack_buf, txt.len + 1);
    } else {
        _ = std.c.write(1, txt.ptr, txt.len);
        const nl = "\n";
        _ = std.c.write(1, nl.ptr, 1);
    }
}

/// Fast bump-nursery zero-initialized AotObject allocator for closed-world fixed-offset classes.
pub export fn __home_rt_obj_alloc_simple(slot_count: u32) callconv(.c) ?*anyopaque {
    const slots = @max(@as(usize, slot_count), 1);
    const total = cs.AotObjectHeader.SLOTS_OFFSET + slots * @sizeOf(u64);
    const ptr = g_nursery.alloc(total) orelse return null;
    return @ptrCast(ptr);
}

/// Zero-copy string wrapper pointing into `.rodata` or bump-allocated byte slice.
pub export fn __home_rt_str_from_lit(ptr: [*]const u8, len: u64) callconv(.c) ?*SimpleStr {
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr)) orelse return null;
    const s: *SimpleStr = @ptrCast(mem);
    s.* = .{ .ptr = ptr, .len = len };
    return s;
}

pub export fn __home_rt_str_len(s: ?*const SimpleStr) callconv(.c) i64 {
    const str = s orelse return 0;
    return @intCast(str.len);
}

/// Fast content equality for AOT `SimpleStr` values (pointer eq -> len eq -> memcmp).
pub export fn __home_rt_str_eq(a: ?*const SimpleStr, b: ?*const SimpleStr) callconv(.c) i64 {
    if (a == b) return 1;
    const sa = (a orelse return 0).slice();
    const sb = (b orelse return 0).slice();
    return if (std.mem.eql(u8, sa, sb)) 1 else 0;
}

/// Lexicographical UTF-8 comparison for AOT `SimpleStr` values (`<`, `<=`, `>`, `>=`, `localeCompare`).
pub export fn __home_rt_str_cmp(a: ?*const SimpleStr, b: ?*const SimpleStr) callconv(.c) i64 {
    if (a == b) return 0;
    const sa = if (a) |p| p.slice() else "";
    const sb = if (b) |p| p.slice() else "";
    return switch (std.mem.order(u8, sa, sb)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

pub export fn __home_rt_str_char_code_at(s: ?*const SimpleStr, idx: i64) callconv(.c) i64 {
    const str = s orelse return -1;
    if (idx < 0 or @as(u64, @intCast(idx)) >= str.len) return -1;
    return str.ptr[@intCast(idx)];
}

pub export fn __home_rt_str_index_of(hay_opt: ?*const SimpleStr, needle_opt: ?*const SimpleStr) callconv(.c) i64 {
    const hay = (hay_opt orelse return -1).slice();
    const needle = (needle_opt orelse return -1).slice();
    if (std.mem.indexOf(u8, hay, needle)) |pos| return @intCast(pos);
    return -1;
}

pub export fn __home_rt_str_slice(s_opt: ?*const SimpleStr, start_raw: i64, end_raw: i64) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    const len_i: i64 = @intCast(src.len);
    const s_clamped: usize = @intCast(std.math.clamp(if (start_raw < 0) len_i + start_raw else start_raw, 0, len_i));
    const e_clamped: usize = @intCast(std.math.clamp(if (end_raw < 0) len_i + end_raw else end_raw, 0, len_i));
    if (e_clamped <= s_clamped) return __home_rt_str_from_lit("", 0);
    // Zero-copy slice into the immutable backing bytes!
    return __home_rt_str_from_lit(src.ptr + s_clamped, e_clamped - s_clamped);
}

pub export fn __home_rt_str_substring(s_opt: ?*const SimpleStr, start_raw: i64, end_raw: i64) callconv(.c) ?*SimpleStr {
    const src = (s_opt orelse return __home_rt_str_from_lit("", 0)).slice();
    const len_i: i64 = @intCast(src.len);
    var a: usize = @intCast(std.math.clamp(start_raw, 0, len_i));
    var b: usize = @intCast(std.math.clamp(end_raw, 0, len_i));
    if (a > b) std.mem.swap(usize, &a, &b);
    if (b <= a) return __home_rt_str_from_lit("", 0);
    return __home_rt_str_from_lit(src.ptr + a, b - a);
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
    if (std.mem.lastIndexOf(u8, hay, needle)) |pos| return @intCast(pos);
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
        return @constCast(s_opt.?);
    }
    if (replace_all == 0) {
        const pos = std.mem.indexOf(u8, src, from) orelse return @constCast(s_opt.?);
        const total = src.len - from.len + to.len;
        const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + total) orelse return null;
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
    const total = src.len - count * from.len + count * to.len;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + total) orelse return null;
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
        for (0..src.len) |i| {
            const ch = __home_rt_str_from_lit(src.ptr + i, 1) orelse break;
            _ = __home_rt_packed_arr_push(out, @intFromPtr(ch));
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
    const target_len: usize = @intCast(target_len_raw);
    if (target_len <= src.len) return @constCast(s_opt.?);
    const pad = if (pad_opt) |p| p.slice() else " ";
    if (pad.len == 0) return @constCast(s_opt.?);
    const need = target_len - src.len;
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + target_len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    if (is_start != 0) {
        for (0..need) |i| dst[i] = pad[i % pad.len];
        @memcpy(dst[need..target_len], src);
    } else {
        @memcpy(dst[0..src.len], src);
        for (0..need) |i| dst[src.len + i] = pad[i % pad.len];
    }
    out.* = .{ .ptr = dst, .len = target_len };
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
    var off: usize = 0;
    for (0..count) |_| {
        @memcpy(dst[off .. off + src.len], src);
        off += src.len;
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
    return std.fmt.parseFloat(f64, s) catch std.math.nan(f64);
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
    return std.fmt.parseFloat(f64, s[0..end]) catch std.math.nan(f64);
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

/// Unboxed packed 64-bit array (`i64` / `f64`) runtime helpers.
pub export fn __home_rt_packed_arr_new(initial_cap: u64) callconv(.c) ?*PackedArray {
    const cap = @max(initial_cap, 8);
    const hdr_mem = g_nursery.allocUninit(@sizeOf(PackedArray)) orelse return null;
    const arr: *PackedArray = @ptrCast(hdr_mem);
    // Use calloc so large allocations receive OS demand-paged zero pages without eager memset faults.
    const raw = std.c.calloc(@intCast(cap), @sizeOf(u64)) orelse return null;
    arr.* = .{ .data = @ptrCast(@alignCast(raw)), .len = 0, .cap = cap };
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
        // 2x growth for small arrays, 1.5x growth above 64K elements; use realloc for in-place VM growth!
        const new_cap = if (arr.cap >= 65536) arr.cap + (arr.cap >> 1) else @max(arr.cap * 2, 16);
        const new_bytes = @as(usize, @intCast(new_cap)) * @sizeOf(u64);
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
    if (uidx >= arr.cap) {
        const old_cap = arr.cap;
        const new_cap = @max(uidx + 1, if (old_cap >= 65536) old_cap + (old_cap >> 1) else @max(old_cap * 2, 16));
        const new_bytes = @as(usize, @intCast(new_cap)) * @sizeOf(u64);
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

    var total: usize = sep.len * (n - 1);
    var tmp: [64]u8 = undefined;
    for (0..n) |i| {
        const piece: []const u8 = if (elem_kind == 2)
            (if (ptr[i] != 0) @as(*const SimpleStr, @ptrFromInt(@as(usize, @intCast(ptr[i])))).slice() else "")
        else if (elem_kind == 1)
            (formatF64Into(&tmp, @as(f64, @bitCast(ptr[i])), false) orelse "")
        else
            (std.fmt.bufPrint(&tmp, "{d}", .{@as(i64, @bitCast(ptr[i]))}) catch "");
        total += piece.len;
    }
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + total) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    var off: usize = 0;
    for (0..n) |i| {
        if (i > 0 and sep.len > 0) {
            @memcpy(dst[off .. off + sep.len], sep);
            off += sep.len;
        }
        const piece: []const u8 = if (elem_kind == 2)
            (if (ptr[i] != 0) @as(*const SimpleStr, @ptrFromInt(@as(usize, @intCast(ptr[i])))).slice() else "")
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

pub export fn __home_rt_packed_arr_sort_i64(arr_opt: ?*PackedArray, desc: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const ptr = arr.data orelse return arr;
    const slice = ptr[0..@intCast(arr.len)];
    std.mem.sort(u64, slice, desc != 0, struct {
        fn lessThan(is_desc: bool, a_bits: u64, b_bits: u64) bool {
            const a: i64 = @bitCast(a_bits);
            const b: i64 = @bitCast(b_bits);
            return if (is_desc) a > b else a < b;
        }
    }.lessThan);
    return arr;
}

pub export fn __home_rt_packed_arr_sort_f64(arr_opt: ?*PackedArray, desc: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const ptr = arr.data orelse return arr;
    const slice = ptr[0..@intCast(arr.len)];
    std.mem.sort(u64, slice, desc != 0, struct {
        fn lessThan(is_desc: bool, a_bits: u64, b_bits: u64) bool {
            const a: f64 = @bitCast(a_bits);
            const b: f64 = @bitCast(b_bits);
            if (std.math.isNan(a)) return false;
            if (std.math.isNan(b)) return true;
            return if (is_desc) a > b else a < b;
        }
    }.lessThan);
    return arr;
}

pub export fn __home_rt_packed_arr_sort_str(arr_opt: ?*PackedArray, desc: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const ptr = arr.data orelse return arr;
    const slice = ptr[0..@intCast(arr.len)];
    std.mem.sort(u64, slice, desc != 0, struct {
        fn lessThan(is_desc: bool, a_bits: u64, b_bits: u64) bool {
            const sa = if (a_bits != 0) @as(*const SimpleStr, @ptrFromInt(@as(usize, @intCast(a_bits)))).slice() else "";
            const sb = if (b_bits != 0) @as(*const SimpleStr, @ptrFromInt(@as(usize, @intCast(b_bits)))).slice() else "";
            const ord = std.mem.order(u8, sa, sb);
            return if (is_desc) ord == .gt else ord == .lt;
        }
    }.lessThan);
    return arr;
}

pub export fn __home_rt_packed_arr_sort_cmp_i64(arr_opt: ?*PackedArray, clo_opt: ?*const SimpleClosure) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return null;
    const clo = clo_opt orelse return __home_rt_packed_arr_sort_i64(arr, 0);
    const fn_raw = clo.fn_ptr;
    const ptr = arr.data orelse return arr;
    const slice = ptr[0..@intCast(arr.len)];
    const CmpFn = *const fn (i64, i64) callconv(.c) i64;
    const cmp_fn: CmpFn = @ptrCast(@alignCast(fn_raw));
    std.mem.sort(u64, slice, cmp_fn, struct {
        fn lessThan(cf: CmpFn, a_bits: u64, b_bits: u64) bool {
            return cf(@bitCast(a_bits), @bitCast(b_bits)) < 0;
        }
    }.lessThan);
    return arr;
}

pub export fn __home_rt_packed_arr_splice(arr_opt: ?*PackedArray, start_raw: i64, delete_raw: i64) callconv(.c) ?*PackedArray {
    const arr = arr_opt orelse return __home_rt_packed_arr_new(8);
    const len_i: i64 = @intCast(arr.len);
    const s: usize = @intCast(std.math.clamp(if (start_raw < 0) len_i + start_raw else start_raw, 0, len_i));
    const max_del: usize = @as(usize, @intCast(len_i)) - s;
    const del: usize = if (delete_raw <= 0) 0 else @min(@as(usize, @intCast(delete_raw)), max_del);
    const removed = __home_rt_packed_arr_new(@max(del, 8)) orelse return null;
    if (del > 0 and arr.data != null) {
        const ptr = arr.data.?;
        @memcpy(removed.data.?[0..del], ptr[s .. s + del]);
        removed.len = del;
        const tail_start = s + del;
        const tail_len = @as(usize, @intCast(arr.len)) - tail_start;
        for (0..tail_len) |i| ptr[s + i] = ptr[tail_start + i];
        arr.len -= del;
    }
    return removed;
}

pub export fn __home_rt_packed_arr_concat(a_opt: ?*const PackedArray, b_opt: ?*const PackedArray) callconv(.c) ?*PackedArray {
    const la: usize = if (a_opt) |a| @intCast(a.len) else 0;
    const lb: usize = if (b_opt) |b| @intCast(b.len) else 0;
    const out = __home_rt_packed_arr_new(@max(la + lb, 8)) orelse return null;
    if (a_opt) |a| {
        if (la > 0) @memcpy(out.data.?[0..la], a.data.?[0..la]);
    }
    if (b_opt) |b| {
        if (lb > 0) @memcpy(out.data.?[la .. la + lb], b.data.?[0..lb]);
    }
    out.len = la + lb;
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
    // Grow capacity via push(0) first, then shift right by 1 and write slot 0.
    _ = __home_rt_packed_arr_push(arr, 0);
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
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

pub export fn __home_rt_perf_now() callconv(.c) f64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0.0;
    return @as(f64, @floatFromInt(ts.sec)) * 1000.0 + @as(f64, @floatFromInt(ts.nsec)) / 1_000_000.0;
}

var g_rng_state: u64 = 0;

/// Fast xorshift64* PRNG returning uniform IEEE-754 double in `[0.0, 1.0)`.
pub export fn __home_rt_math_random() callconv(.c) f64 {
    if (g_rng_state == 0) {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        var seed: u64 = (@as(u64, @bitCast(@as(i64, @intCast(ts.sec)))) << 32) ^ @as(u64, @bitCast(@as(i64, @intCast(ts.nsec))));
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
// Native AOT Open-Addressed Hash Map & Set (`new Map()`, `new Set()`)
// ============================================================================

const SimpleMapEntry = extern struct {
    state: u8, // 0 = empty, 1 = occupied, 2 = tombstone
    key: u64,
    val: u64,
    order: u64,
};

pub const SimpleMap = extern struct {
    entries: ?[*]SimpleMapEntry,
    cap: u64,
    len: u64,
    used: u64,
    next_order: u64,
};

fn simpleMapHashKey(key: u64, is_str: bool) u64 {
    if (is_str) {
        if (key == 0) return 0x9E3779B97F4A7C15;
        const s: *const SimpleStr = @ptrFromInt(@as(usize, @intCast(key)));
        var h: u64 = 0xcbf29ce484222325;
        for (s.slice()) |b| {
            h ^= b;
            h *%= 0x100000001b3;
        }
        return h;
    }
    var x = key;
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}

fn simpleMapKeysEq(a: u64, b: u64, is_str: bool) bool {
    if (a == b) return true;
    if (!is_str or a == 0 or b == 0) return false;
    const sa: *const SimpleStr = @ptrFromInt(@as(usize, @intCast(a)));
    const sb: *const SimpleStr = @ptrFromInt(@as(usize, @intCast(b)));
    return std.mem.eql(u8, sa.slice(), sb.slice());
}

fn simpleMapRehash(m: *SimpleMap, new_cap: u64, is_str: bool) void {
    const raw = std.c.calloc(@intCast(new_cap), @sizeOf(SimpleMapEntry)) orelse return;
    const next: [*]SimpleMapEntry = @ptrCast(@alignCast(raw));
    const mask = new_cap - 1;
    if (m.entries) |old| {
        const old_cap: usize = @intCast(m.cap);
        for (0..old_cap) |i| {
            if (old[i].state == 1) {
                var idx: usize = @intCast(simpleMapHashKey(old[i].key, is_str) & mask);
                while (next[idx].state == 1) idx = @intCast((idx + 1) & mask);
                next[idx] = old[i];
            }
        }
        std.c.free(@ptrCast(old));
    }
    m.entries = next;
    m.cap = new_cap;
    m.used = m.len;
}

pub export fn __home_rt_map_new() callconv(.c) ?*SimpleMap {
    const mem = g_nursery.allocUninit(@sizeOf(SimpleMap)) orelse return null;
    const m: *SimpleMap = @ptrCast(mem);
    const init_cap: u64 = 16;
    const raw = std.c.calloc(@intCast(init_cap), @sizeOf(SimpleMapEntry)) orelse return null;
    m.* = .{ .entries = @ptrCast(@alignCast(raw)), .cap = init_cap, .len = 0, .used = 0, .next_order = 0 };
    return m;
}

pub export fn __home_rt_map_set(m_opt: ?*SimpleMap, key: u64, val: u64, is_str_i: i64) callconv(.c) ?*SimpleMap {
    const m = m_opt orelse return null;
    const is_str = (is_str_i != 0);
    if ((m.used + 1) * 10 >= m.cap * 7) {
        const next_cap = if (m.len * 2 >= m.cap) m.cap * 2 else m.cap;
        simpleMapRehash(m, @max(next_cap, 16), is_str);
    }
    const entries = m.entries orelse return m;
    const mask = m.cap - 1;
    var idx: usize = @intCast(simpleMapHashKey(key, is_str) & mask);
    var first_tomb: ?usize = null;
    while (true) {
        const st = entries[idx].state;
        if (st == 0) {
            const dst = first_tomb orelse idx;
            if (first_tomb == null) m.used += 1;
            m.next_order += 1;
            entries[dst] = .{ .state = 1, .key = key, .val = val, .order = m.next_order };
            m.len += 1;
            return m;
        }
        if (st == 1 and simpleMapKeysEq(entries[idx].key, key, is_str)) {
            entries[idx].val = val;
            return m;
        }
        if (st == 2 and first_tomb == null) first_tomb = idx;
        idx = @intCast((idx + 1) & mask);
    }
}

pub export fn __home_rt_map_get(m_opt: ?*const SimpleMap, key: u64, is_str_i: i64) callconv(.c) u64 {
    const m = m_opt orelse return 0;
    const entries = m.entries orelse return 0;
    const is_str = (is_str_i != 0);
    const mask = m.cap - 1;
    var idx: usize = @intCast(simpleMapHashKey(key, is_str) & mask);
    var probed: u64 = 0;
    while (probed < m.cap) : (probed += 1) {
        const st = entries[idx].state;
        if (st == 0) return 0;
        if (st == 1 and simpleMapKeysEq(entries[idx].key, key, is_str)) return entries[idx].val;
        idx = @intCast((idx + 1) & mask);
    }
    return 0;
}

pub export fn __home_rt_map_has(m_opt: ?*const SimpleMap, key: u64, is_str_i: i64) callconv(.c) i64 {
    const m = m_opt orelse return 0;
    const entries = m.entries orelse return 0;
    const is_str = (is_str_i != 0);
    const mask = m.cap - 1;
    var idx: usize = @intCast(simpleMapHashKey(key, is_str) & mask);
    var probed: u64 = 0;
    while (probed < m.cap) : (probed += 1) {
        const st = entries[idx].state;
        if (st == 0) return 0;
        if (st == 1 and simpleMapKeysEq(entries[idx].key, key, is_str)) return 1;
        idx = @intCast((idx + 1) & mask);
    }
    return 0;
}

pub export fn __home_rt_map_delete(m_opt: ?*SimpleMap, key: u64, is_str_i: i64) callconv(.c) i64 {
    const m = m_opt orelse return 0;
    const entries = m.entries orelse return 0;
    const is_str = (is_str_i != 0);
    const mask = m.cap - 1;
    var idx: usize = @intCast(simpleMapHashKey(key, is_str) & mask);
    var probed: u64 = 0;
    while (probed < m.cap) : (probed += 1) {
        const st = entries[idx].state;
        if (st == 0) return 0;
        if (st == 1 and simpleMapKeysEq(entries[idx].key, key, is_str)) {
            entries[idx].state = 2;
            m.len -= 1;
            return 1;
        }
        idx = @intCast((idx + 1) & mask);
    }
    return 0;
}

pub export fn __home_rt_map_clear(m_opt: ?*SimpleMap) callconv(.c) void {
    const m = m_opt orelse return;
    if (m.entries) |entries| {
        const bytes: [*]u8 = @ptrCast(entries);
        @memset(bytes[0 .. @as(usize, @intCast(m.cap)) * @sizeOf(SimpleMapEntry)], 0);
    }
    m.len = 0;
    m.used = 0;
}

pub export fn __home_rt_map_size(m_opt: ?*const SimpleMap) callconv(.c) i64 {
    const m = m_opt orelse return 0;
    return @intCast(m.len);
}

fn mapCollectOrdered(m_opt: ?*const SimpleMap, take_vals: bool) ?*PackedArray {
    const m = m_opt orelse return __home_rt_packed_arr_new(0);
    const n: usize = @intCast(m.len);
    const out = __home_rt_packed_arr_new(@intCast(@max(n, 4))) orelse return null;
    if (n == 0) return out;
    const entries = m.entries orelse return out;
    const cap: usize = @intCast(m.cap);
    const tmp_raw = std.c.malloc(n * @sizeOf(SimpleMapEntry)) orelse return out;
    defer std.c.free(tmp_raw);
    const tmp: [*]SimpleMapEntry = @ptrCast(@alignCast(tmp_raw));
    var count: usize = 0;
    for (0..cap) |i| {
        if (entries[i].state == 1 and count < n) {
            tmp[count] = entries[i];
            count += 1;
        }
    }
    // Insertion-sort by insertion `order` (exact ECMAScript Map/Set iteration order!)
    for (1..count) |i| {
        const key_e = tmp[i];
        var j = i;
        while (j > 0 and tmp[j - 1].order > key_e.order) : (j -= 1) {
            tmp[j] = tmp[j - 1];
        }
        tmp[j] = key_e;
    }
    for (0..count) |i| {
        _ = __home_rt_packed_arr_push(out, if (take_vals) tmp[i].val else tmp[i].key);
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

extern "c" fn snprintf(buf: [*]u8, size: usize, fmt: [*:0]const u8, ...) c_int;

pub export fn __home_rt_f64_to_fixed(v: f64, digits_raw: i64) callconv(.c) ?*SimpleStr {
    if (std.math.isNan(v)) return __home_rt_str_from_lit("NaN", 3);
    if (std.math.isPositiveInf(v)) return __home_rt_str_from_lit("Infinity", 8);
    if (std.math.isNegativeInf(v)) return __home_rt_str_from_lit("-Infinity", 9);
    const d: c_int = @intCast(@max(@as(i64, 0), @min(digits_raw, 20)));
    const clean_v: f64 = if (v == 0.0) 0.0 else v;
    var buf: [128]u8 = undefined;
    const n_c = snprintf(&buf, buf.len, "%.*f", d, clean_v);
    if (n_c <= 0) return __home_rt_str_from_lit("0", 1);
    const n: usize = @min(@as(usize, @intCast(n_c)), buf.len - 1);
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + n) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    @memcpy(dst[0..n], buf[0..n]);
    out.* = .{ .ptr = dst, .len = n };
    return out;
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

fn formatNormalizedExp(buf: []u8, len_in: usize) []const u8 {
    // Normalize C `e+05` / `e-05` to JS `e+5` / `e-5` (strip single leading '0' on 2-digit exponent).
    var n = len_in;
    for (0..n) |i| {
        if (buf[i] == 'e' and i + 3 < n and (buf[i + 1] == '+' or buf[i + 1] == '-') and buf[i + 2] == '0' and i + 4 == n) {
            buf[i + 2] = buf[i + 3];
            n -= 1;
            break;
        }
    }
    return buf[0..n];
}

pub export fn __home_rt_f64_to_exponential(v: f64, digits_raw: i64) callconv(.c) ?*SimpleStr {
    if (std.math.isNan(v)) return __home_rt_str_from_lit("NaN", 3);
    if (std.math.isPositiveInf(v)) return __home_rt_str_from_lit("Infinity", 8);
    if (std.math.isNegativeInf(v)) return __home_rt_str_from_lit("-Infinity", 9);
    const d: c_int = @intCast(@max(@as(i64, 0), @min(digits_raw, 20)));
    const clean_v: f64 = if (v == 0.0) 0.0 else v;
    var buf: [128]u8 = undefined;
    const n_c = snprintf(&buf, buf.len, "%.*e", d, clean_v);
    if (n_c <= 0) return __home_rt_str_from_lit("0e+0", 4);
    const sl = formatNormalizedExp(&buf, @min(@as(usize, @intCast(n_c)), buf.len - 1));
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + sl.len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    @memcpy(dst[0..sl.len], sl);
    out.* = .{ .ptr = dst, .len = sl.len };
    return out;
}

pub export fn __home_rt_f64_to_precision(v: f64, prec_raw: i64) callconv(.c) ?*SimpleStr {
    if (std.math.isNan(v)) return __home_rt_str_from_lit("NaN", 3);
    if (std.math.isPositiveInf(v)) return __home_rt_str_from_lit("Infinity", 8);
    if (std.math.isNegativeInf(v)) return __home_rt_str_from_lit("-Infinity", 9);
    const p: c_int = @intCast(@max(@as(i64, 1), @min(prec_raw, 21)));
    const clean_v: f64 = if (v == 0.0) 0.0 else v;
    var buf: [128]u8 = undefined;
    const n_c = snprintf(&buf, buf.len, "%#.*g", p, clean_v);
    if (n_c <= 0) return __home_rt_str_from_lit("0", 1);
    var n: usize = @min(@as(usize, @intCast(n_c)), buf.len - 1);
    // Strip trailing '.' if `%#g` emitted e.g. `"123."`
    if (n > 0 and buf[n - 1] == '.') n -= 1;
    const sl = formatNormalizedExp(&buf, n);
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + sl.len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    @memcpy(dst[0..sl.len], sl);
    out.* = .{ .ptr = dst, .len = sl.len };
    return out;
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
    var tmp: [2048]u8 = undefined;
    var out_len: usize = 0;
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
                const cp: u21 = (h0 << 12) | (h1 << 8) | (h2 << 4) | h3;
                var ubuf: [4]u8 = undefined;
                const un = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                if (out_len + un <= tmp.len) {
                    @memcpy(tmp[out_len .. out_len + un], ubuf[0..un]);
                    out_len += un;
                }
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
            if (out_len < tmp.len) {
                tmp[out_len] = mapped;
                out_len += 1;
            }
        } else if (out_len < tmp.len) {
            tmp[out_len] = c;
            out_len += 1;
        }
    }
    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + out_len) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    if (out_len > 0) @memcpy(dst[0..out_len], tmp[0..out_len]);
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
    return std.fmt.parseFloat(f64, rem) catch std.math.nan(f64);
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
                const fv = std.fmt.parseFloat(f64, s[start..pos]) catch 0.0;
                break :blk if (std.math.isFinite(fv)) @intFromFloat(fv) else 0;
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
            const fv = std.fmt.parseFloat(f64, s[start..pos]) catch 0.0;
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

pub export fn __home_rt_json_stringify_f64(v: f64) callconv(.c) ?*const SimpleStr {
    if (!std.math.isFinite(v)) return &JSON_NULL_STR;
    return __home_rt_f64_to_str(v);
}

pub export fn __home_rt_json_stringify_arr(arr_opt: ?*const PackedArray, elem_kind: i64) callconv(.c) ?*SimpleStr {
    const arr = arr_opt orelse return __home_rt_str_from_lit("[]", 2);
    const n: usize = @intCast(arr.len);
    if (n == 0) return __home_rt_str_from_lit("[]", 2);
    const ptr = arr.data orelse return __home_rt_str_from_lit("[]", 2);

    var total: usize = 2 + (n - 1); // '[' + ']' + commas
    var tmp: [64]u8 = undefined;
    for (0..n) |i| {
        if (elem_kind == 2) {
            const s = if (ptr[i] != 0) @as(*const SimpleStr, @ptrFromInt(@as(usize, @intCast(ptr[i])))).slice() else "";
            total += jsonEscapedLen(s);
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
            const s = if (ptr[i] != 0) @as(*const SimpleStr, @ptrFromInt(@as(usize, @intCast(ptr[i])))).slice() else "";
            off += writeJsonEscaped(dst + off, s);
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
    const c_cmp = if (icase) std.ascii.toLower(ch) else ch;
    var hit = false;
    var off = pc + 3;
    while (off + 1 < end_pc) : (off += 2) {
        const lo = if (icase) std.ascii.toLower(bc[off]) else bc[off];
        const hi = if (icase) std.ascii.toLower(bc[off + 1]) else bc[off + 1];
        if (c_cmp >= @min(lo, hi) and c_cmp <= @max(lo, hi)) {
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
    gen: []u32,
    cur_gen: u32,
    start_pc: usize,
) bool {
    var stack: [256]usize = undefined;
    var sp: usize = 0;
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
            RxOp.MATCH => return true,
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
    return false;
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
    var gen: [MAX_STATES]u32 = @splat(0);
    var cur_gen: u32 = 1;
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

/// Anchored Thompson NFA match starting at `start_pos`: returns greedy longest match end offset or `null`.
fn rxMatchAt(bc: []const u8, input: []const u8, start_pos: usize, icase: bool, multiline: bool, dot_all: bool) ?usize {
    const MAX_STATES = 1024;
    if (bc.len == 0 or bc.len > MAX_STATES) return null;

    var cur_list: [MAX_STATES]u16 = undefined;
    var nxt_list: [MAX_STATES]u16 = undefined;
    var gen: [MAX_STATES]u32 = @splat(0);
    var cur_gen: u32 = 1;
    var cur_len: usize = 0;
    var best_end: ?usize = null;

    if (rxAddState(bc, input, start_pos, multiline, &cur_list, &cur_len, gen[0..bc.len], cur_gen, 0)) {
        best_end = start_pos;
    }

    var pos = start_pos;
    while (pos < input.len and cur_len > 0) : (pos += 1) {
        const ch = input[pos];
        cur_gen +%= 1;
        if (cur_gen == 0) {
            @memset(gen[0..bc.len], 0);
            cur_gen = 1;
        }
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

pub export fn __home_rt_regex_search(bc_opt: ?*const SimpleStr, flags_bits: i64, anchored_zero: i64, input_opt: ?*const SimpleStr) callconv(.c) i64 {
    const bc = (bc_opt orelse return -1).slice();
    const input = if (input_opt) |p| p.slice() else "";
    const icase = (flags_bits & 1) != 0;
    const multiline = (flags_bits & 2) != 0;
    const dot_all = (flags_bits & 4) != 0;
    const limit: usize = if (anchored_zero != 0) 0 else input.len;
    var s: usize = 0;
    while (s <= limit) : (s += 1) {
        if (rxMatchAt(bc, input, s, icase, multiline, dot_all) != null) return @intCast(s);
    }
    return -1;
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

    // Two-pass zero-realloc assembly: collect match spans on stack (up to 128) or compute total length cleanly.
    const Span = struct { s: usize, e: usize };
    var spans: [128]Span = undefined;
    var scount: usize = 0;
    const limit: usize = if (anchored_zero != 0) 0 else input.len;
    var pos: usize = 0;
    while (pos <= limit and scount < spans.len) {
        if (rxMatchAt(bc, input, pos, icase, multiline, dot_all)) |end_p| {
            spans[scount] = .{ .s = pos, .e = end_p };
            scount += 1;
            if (!do_all) break;
            pos = if (end_p > pos) end_p else pos + 1;
        } else {
            pos += 1;
        }
    }
    if (scount == 0) {
        const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + input.len) orelse return null;
        const out: *SimpleStr = @ptrCast(mem);
        const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
        if (input.len > 0) @memcpy(dst[0..input.len], input);
        out.* = .{ .ptr = dst, .len = input.len };
        return out;
    }
    var total: usize = 0;
    var prev: usize = 0;
    for (spans[0..scount]) |sp| {
        total += (sp.s - prev) + rep.len;
        prev = sp.e;
    }
    total += input.len - prev;

    const mem = g_nursery.allocUninit(@sizeOf(SimpleStr) + total) orelse return null;
    const out: *SimpleStr = @ptrCast(mem);
    const dst: [*]u8 = @as([*]u8, @ptrCast(mem)) + @sizeOf(SimpleStr);
    var off: usize = 0;
    prev = 0;
    for (spans[0..scount]) |sp| {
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
    var pos: usize = 0;
    while (pos <= limit) {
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

/// Runtime-free module-level mutable global slots (shared across `main()`, `__mod_init_*`, and all functions/methods).
var g_module_globals: [1024]u64 = @splat(0);

pub export fn __home_rt_global_get(slot: i64) callconv(.c) u64 {
    if (slot < 0 or slot >= @as(i64, @intCast(g_module_globals.len))) return 0;
    return g_module_globals[@intCast(slot)];
}

pub export fn __home_rt_global_set(slot: i64, val: u64) callconv(.c) void {
    if (slot < 0 or slot >= @as(i64, @intCast(g_module_globals.len))) return;
    g_module_globals[@intCast(slot)] = val;
}

pub export fn __home_rt_global_get_f64(slot: i64) callconv(.c) f64 {
    if (slot < 0 or slot >= @as(i64, @intCast(g_module_globals.len))) return 0.0;
    return @bitCast(g_module_globals[@intCast(slot)]);
}

pub export fn __home_rt_global_set_f64(slot: i64, val: f64) callconv(.c) void {
    if (slot < 0 or slot >= @as(i64, @intCast(g_module_globals.len))) return;
    g_module_globals[@intCast(slot)] = @bitCast(val);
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
    if (v.isNumber()) {
        const n = v.asNumber();
        if (std.math.isNan(n)) return allocator.dupe(u8, "NaN");
        if (std.math.isPositiveInf(n)) return allocator.dupe(u8, "Infinity");
        if (std.math.isNegativeInf(n)) return allocator.dupe(u8, "-Infinity");
        if (@floor(n) == n and @abs(n) < 9007199254740991.0) {
            const iv: i64 = @intFromFloat(n);
            return std.fmt.allocPrint(allocator, "{d}", .{iv});
        }
        return std.fmt.allocPrint(allocator, "{d}", .{n});
    }
    return switch (v.tag() orelse .undefined) {
        .undefined => allocator.dupe(u8, "undefined"),
        .null => allocator.dupe(u8, "null"),
        .boolean => allocator.dupe(u8, if (v.asBool()) "true" else "false"),
        .string => allocator.dupe(u8, v.asPtr(StrCell).slice()),
        .object => v.asPtr(AotObjectHeader).stringifyJson(allocator),
        .closure => allocator.dupe(u8, "[Function]"),
        .array => blk: {
            const arr = v.asPtr(sm.ArrayCell);
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.append(allocator, '[');
            for (0..arr.len) |i| {
                if (i > 0) try out.appendSlice(allocator, ", ");
                const elem = try formatValueAlloc(allocator, arr.data.?[i]);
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
