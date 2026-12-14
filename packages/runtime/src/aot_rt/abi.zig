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
                .nanbox, .aot_obj => raw,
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
    const key = key_ptr[0..key_len];
    _ = obj.setProperty(rt.allocator, key, Value.fromBits(val_bits)) catch false;
    if (ic) |slot| {
        if (obj.shape.findField(key)) |f| {
            slot.cached_shape = obj.shape;
            slot.slot_index = f.slot_index;
            slot.kind = f.kind;
        }
    }
    return val_bits;
}

pub export fn __home_rt_alloc_array(rt: *AotRuntime, initial_cap: u32) callconv(.c) u64 {
    const cap = @max(initial_cap, 4);
    const mem = rt.heap.allocRaw(@sizeOf(sm.ArrayCell)) catch return Value.undefinedVal().bits();
    const arr: *sm.ArrayCell = @ptrCast(mem.ptr);
    const backing = rt.allocator.alloc(Value, cap) catch return Value.undefinedVal().bits();
    @memset(backing, Value.undefinedVal());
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
        }
        rt.heap.aux_value_allocs.append(rt.allocator, new_buf) catch {};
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
    const a_txt = formatValueAlloc(rt.allocator, Value.fromBits(a_bits)) catch return Value.undefinedVal().bits();
    defer rt.allocator.free(a_txt);
    const b_txt = formatValueAlloc(rt.allocator, Value.fromBits(b_bits)) catch return Value.undefinedVal().bits();
    defer rt.allocator.free(b_txt);
    const joined = std.mem.concat(rt.allocator, u8, &.{ a_txt, b_txt }) catch return Value.undefinedVal().bits();
    defer rt.allocator.free(joined);
    const s = rt.heap.allocString(joined) catch return Value.undefinedVal().bits();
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
    return Value.fromNumber(Value.fromBits(a_bits).toNumber() - Value.fromBits(b_bits).toNumber()).bits();
}

pub export fn __home_rt_mul(a_bits: u64, b_bits: u64) callconv(.c) u64 {
    return Value.fromNumber(Value.fromBits(a_bits).toNumber() * Value.fromBits(b_bits).toNumber()).bits();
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

/// Direct runtime-free stdout print helpers for unboxed AOT-compiled `console.log`.
pub export fn __home_rt_console_log_i64(n: i64) callconv(.c) void {
    var buf: [32]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "{d}\n", .{n}) catch return;
    _ = std.c.write(1, txt.ptr, txt.len);
}

pub export fn __home_rt_console_log_f64(v: f64) callconv(.c) void {
    var buf: [64]u8 = undefined;
    const txt = if (std.math.isNan(v))
        "NaN\n"
    else if (std.math.isPositiveInf(v))
        "Infinity\n"
    else if (std.math.isNegativeInf(v))
        "-Infinity\n"
    else if (@floor(v) == v and @abs(v) < 9007199254740992.0)
        std.fmt.bufPrint(&buf, "{d}\n", .{@as(i64, @intFromFloat(v))}) catch return
    else
        std.fmt.bufPrint(&buf, "{d}\n", .{v}) catch return;
    _ = std.c.write(1, txt.ptr, txt.len);
}

pub export fn __home_rt_console_log_val(val_bits: u64) callconv(.c) void {
    const txt = formatValueAlloc(std.heap.c_allocator, Value.fromBits(val_bits)) catch return;
    defer std.heap.c_allocator.free(txt);
    _ = std.c.write(1, txt.ptr, txt.len);
    const nl = "\n";
    _ = std.c.write(1, nl.ptr, 1);
}

/// Lightweight zero-initialized AotObject allocator for closed-world fixed-offset classes.
pub export fn __home_rt_obj_alloc_simple(slot_count: u32) callconv(.c) ?*anyopaque {
    const slots = @max(@as(usize, slot_count), 1);
    const total = cs.AotObjectHeader.SLOTS_OFFSET + slots * @sizeOf(u64);
    const mem = std.heap.c_allocator.alloc(u8, total) catch return null;
    @memset(mem, 0);
    return @ptrCast(mem.ptr);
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
}
