//! Static `.rodata` `CompiledShape` and fixed-offset `AotObject` fast-path layout (#1075, D017).
//!
//! Matches and extends Bun's `AOT::Object` + `CompiledStructure` design while remaining
//! 100% native to `zig-js`'s NaN-boxing (`Tag.object`) and precise generational GC:
//! - Every statically known class or object-literal shape lives in `.rodata` (zero heap allocs).
//! - Proven property reads compile to single fixed-offset loads `[base + 0x18 + slot*8]`.
//! - `unboxed_bitmap` tells GC which inline slots hold raw `i64`/`f64`/`i32` scalars so
//!   unboxed numeric fields incur zero write barriers and zero GC pointer scanning.
//! - Full JS interoperability (`Object.keys`, `JSON.stringify`, prototype chain, dynamic
//!   overflow map promotion for non-sealed expando mutations).

const std = @import("std");
const nb = @import("nanbox.zig");
const Value = nb.Value;
const GcHeader = nb.GcHeader;
const StrCell = nb.StrCell;

pub const FieldKind = enum(u8) {
    nanbox = 0,
    i32_val = 1,
    i64_val = 2,
    f64_val = 3,
    bool_val = 4,
    aot_obj = 5,
    js_string = 6,
    js_array = 7,
};

pub const StaticAtom = extern struct {
    ptr: [*]const u8,
    len: u32,
    hash: u32,

    pub fn fromLit(comptime s: []const u8) StaticAtom {
        return .{
            .ptr = s.ptr,
            .len = @intCast(s.len),
            .hash = comptime nb.fnv1a32(s),
        };
    }

    pub fn fromSlice(s: []const u8) StaticAtom {
        return .{
            .ptr = s.ptr,
            .len = @intCast(s.len),
            .hash = nb.fnv1a32(s),
        };
    }

    pub inline fn slice(self: StaticAtom) []const u8 {
        return self.ptr[0..self.len];
    }
};

pub const FieldDesc = extern struct {
    name: StaticAtom,
    slot_index: u16,
    kind: FieldKind,
    flags: u8 = 0, // bit 0: readonly, bit 1: private
};

pub const VTable = extern struct {
    method_count: u32,
    names: [*]const StaticAtom,
    fn_ptrs: [*]const *const anyopaque,
};

pub const ShapeFlags = packed struct(u32) {
    is_sealed: bool = false,
    is_frozen: bool = false,
    has_unboxed_fields: bool = false,
    is_class_instance: bool = false,
    _pad: u28 = 0,
};

/// Immutable `.rodata`-resident shape descriptor shared by all instances of a class/object layout.
pub const CompiledShape = extern struct {
    shape_id: u32,
    flags: u32,
    slot_count: u16,
    /// Bit `i` == 1 means inline slot `i` stores a raw unboxed scalar (i64/f64/i32/bool)
    /// and MUST NOT be traced as a GC pointer.
    unboxed_bitmap: u64,
    fields: [*]const FieldDesc,
    vtable: ?*const VTable = null,
    proto: ?*const CompiledShape = null,

    pub fn fieldSlice(self: *const CompiledShape) []const FieldDesc {
        return self.fields[0..self.slot_count];
    }

    pub fn findField(self: *const CompiledShape, name: []const u8) ?*const FieldDesc {
        const h = nb.fnv1a32(name);
        for (self.fieldSlice()) |*f| {
            if (f.name.hash == h and f.name.len == name.len and std.mem.eql(u8, f.name.slice(), name)) {
                return f;
            }
        }
        return null;
    }

    pub inline fn isSlotUnboxed(self: *const CompiledShape, slot: u16) bool {
        if (slot < 64) {
            return (self.unboxed_bitmap & (@as(u64, 1) << @intCast(slot))) != 0;
        }
        // For objects with >64 inline slots, inspect the field descriptor so GC never
        // scans unboxed scalar fields >= 64 as heap pointers.
        for (self.fieldSlice()) |f| {
            if (f.slot_index == slot) {
                return switch (f.kind) {
                    .i32_val, .i64_val, .f64_val, .bool_val => true,
                    .nanbox, .aot_obj, .js_string, .js_array => false,
                };
            }
        }
        return false;
    }

    pub inline fn isSealed(self: *const CompiledShape) bool {
        return (self.flags & 1) != 0;
    }

    pub inline fn isFrozen(self: *const CompiledShape) bool {
        return (self.flags & 2) != 0;
    }

    pub fn instanceByteSize(self: *const CompiledShape) u32 {
        return @intCast(@sizeOf(AotObjectHeader) + @as(usize, self.slot_count) * @sizeOf(u64));
    }
};

pub const OverflowEntry = struct {
    key: []u8,
    value: Value,
    deleted: bool = false,
};

/// Dynamic overflow map attached lazily ONLY when a non-sealed `AotObject` gets an
/// unexpected expando property or dynamic `delete`.
/// Uses linear scan for <= 8 entries (cache-line optimal) and upgrades to an O(1)
/// hash index automatically above 8 entries.
pub const OverflowMap = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(OverflowEntry) = .empty,
    /// Optional O(1) key -> entry index table populated once `entries.items.len > 8`.
    index: ?std.StringHashMapUnmanaged(u32) = null,
    /// Bitmask of inline shape slots (0..63) that were dynamically `delete`d.
    deleted_inline_mask: u64 = 0,
    /// Extended set of deleted inline shape slots >= 64.
    deleted_inline_overflow: ?std.AutoHashMapUnmanaged(u16, void) = null,

    pub fn isInlineDeleted(self: *const OverflowMap, slot: u16) bool {
        if (slot < 64) {
            return (self.deleted_inline_mask & (@as(u64, 1) << @intCast(slot))) != 0;
        }
        if (self.deleted_inline_overflow) |*ov| {
            return ov.contains(slot);
        }
        return false;
    }

    pub fn markInlineDeleted(self: *OverflowMap, slot: u16) !void {
        if (slot < 64) {
            self.deleted_inline_mask |= (@as(u64, 1) << @intCast(slot));
            return;
        }
        if (self.deleted_inline_overflow == null) {
            self.deleted_inline_overflow = .empty;
        }
        try self.deleted_inline_overflow.?.put(self.allocator, slot, {});
    }

    pub fn clearInlineDeleted(self: *OverflowMap, slot: u16) void {
        if (slot < 64) {
            self.deleted_inline_mask &= ~(@as(u64, 1) << @intCast(slot));
            return;
        }
        if (self.deleted_inline_overflow) |*ov| {
            _ = ov.remove(slot);
        }
    }

    pub fn create(allocator: std.mem.Allocator) !*OverflowMap {
        const m = try allocator.create(OverflowMap);
        m.* = .{ .allocator = allocator };
        return m;
    }

    pub fn destroy(self: *OverflowMap) void {
        if (self.deleted_inline_overflow) |*ov| ov.deinit(self.allocator);
        if (self.index) |*idx| idx.deinit(self.allocator);
        for (self.entries.items) |e| self.allocator.free(e.key);
        self.entries.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn get(self: *const OverflowMap, key: []const u8) ?Value {
        if (self.index) |*idx| {
            const slot = idx.get(key) orelse return null;
            const e = self.entries.items[slot];
            return if (!e.deleted) e.value else null;
        }
        for (self.entries.items) |e| {
            if (!e.deleted and std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }

    pub fn put(self: *OverflowMap, key: []const u8, val: Value) !void {
        if (self.index) |*idx| {
            if (idx.get(key)) |slot| {
                if (self.entries.items[slot].deleted) {
                    // ECMA-262: re-inserting a deleted key appends at end to preserve insertion order.
                    const old_key = self.entries.items[slot].key;
                    const new_slot: u32 = @intCast(self.entries.items.len);
                    try self.entries.append(self.allocator, .{ .key = old_key, .value = val, .deleted = false });
                    errdefer _ = self.entries.pop();
                    try idx.put(self.allocator, old_key, new_slot);
                    // Clear old key pointer so destroy() doesn't double-free it!
                    self.entries.items[slot].key = &.{};
                    return;
                }
                self.entries.items[slot].value = val;
                return;
            }
            const dup = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(dup);
            const new_slot: u32 = @intCast(self.entries.items.len);
            try self.entries.append(self.allocator, .{ .key = dup, .value = val });
            errdefer _ = self.entries.pop();
            try idx.put(self.allocator, dup, new_slot);
            return;
        }
        for (self.entries.items, 0..) |*e, ei| {
            if (!e.deleted and std.mem.eql(u8, e.key, key)) {
                e.value = val;
                return;
            }
            if (e.deleted and e.key.len > 0 and std.mem.eql(u8, e.key, key)) {
                const reused_key = e.key;
                try self.entries.append(self.allocator, .{ .key = reused_key, .value = val, .deleted = false });
                self.entries.items[ei].key = &.{};
                return;
            }
        }
        const dup = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(dup);
        try self.entries.append(self.allocator, .{ .key = dup, .value = val });
        errdefer _ = self.entries.pop();
        if (self.entries.items.len > 8) {
            var idx: std.StringHashMapUnmanaged(u32) = .empty;
            errdefer idx.deinit(self.allocator);
            try idx.ensureTotalCapacity(self.allocator, @intCast(self.entries.items.len * 2));
            for (self.entries.items, 0..) |e, i| {
                if (!e.deleted) idx.putAssumeCapacity(e.key, @intCast(i));
            }
            self.index = idx;
        }
    }

    pub fn deleteKey(self: *OverflowMap, key: []const u8) bool {
        var did_delete = false;
        if (self.index) |*idx| {
            if (idx.get(key)) |slot| {
                if (!self.entries.items[slot].deleted) {
                    self.entries.items[slot].deleted = true;
                    did_delete = true;
                }
            }
        } else {
            for (self.entries.items) |*e| {
                if (!e.deleted and std.mem.eql(u8, e.key, key)) {
                    e.deleted = true;
                    did_delete = true;
                    break;
                }
            }
        }
        if (did_delete) {
            // Compact tombstones when dead ratio exceeds 50% (prevents unbounded tombstone leaks).
            var dead_cnt: usize = 0;
            for (self.entries.items) |e| {
                if (e.deleted) dead_cnt += 1;
            }
            if (dead_cnt >= 8 and dead_cnt * 2 >= self.entries.items.len) {
                var write_i: usize = 0;
                for (self.entries.items) |e| {
                    if (e.deleted) {
                        if (e.key.len > 0) self.allocator.free(e.key);
                    } else {
                        self.entries.items[write_i] = e;
                        write_i += 1;
                    }
                }
                self.entries.items.len = write_i;
                if (self.index) |*idx| {
                    idx.clearRetainingCapacity();
                    for (self.entries.items, 0..) |e, i| {
                        idx.put(self.allocator, e.key, @intCast(i)) catch {};
                    }
                }
            }
        }
        return did_delete;
    }
};

pub const ObjectFlags = struct {
    pub const sealed: u32 = 1 << 0;
    pub const frozen: u32 = 1 << 1;
    pub const has_overflow: u32 = 1 << 2;
};

/// Fixed 32-byte header for every AOT-compiled object instance; inline slots immediately follow at +0x20.
pub const AotObjectHeader = extern struct {
    gc: GcHeader,
    shape: ?*const CompiledShape = null,
    overflow: ?*OverflowMap = null,
    flags: u32 = 0,
    prop_count: u32 = 0,

    pub const SLOTS_OFFSET: usize = @sizeOf(AotObjectHeader);

    pub inline fn slotsPtr(self: *AotObjectHeader) [*]u64 {
        const base: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + SLOTS_OFFSET));
    }

    pub inline fn constSlotsPtr(self: *const AotObjectHeader) [*]const u64 {
        const base: [*]const u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + SLOTS_OFFSET));
    }

    pub inline fn readRawSlot(self: *const AotObjectHeader, idx: u16) u64 {
        return self.constSlotsPtr()[idx];
    }

    pub inline fn writeRawSlot(self: *AotObjectHeader, idx: u16, raw: u64) void {
        self.slotsPtr()[idx] = raw;
    }

    /// Read a property by name, boxing unboxed inline fields on demand for dynamic JS callers.
    pub fn getProperty(self: *const AotObjectHeader, name: []const u8) Value {
        if (self.shape) |shape| {
            if (shape.findField(name)) |f| {
                if (self.overflow) |ov| {
                    if (ov.isInlineDeleted(f.slot_index)) {
                        return ov.get(name) orelse Value.undefinedVal();
                    }
                }
                const raw = self.readRawSlot(f.slot_index);
                return switch (f.kind) {
                    .nanbox, .aot_obj, .js_string, .js_array => Value.fromBits(raw),
                    .i32_val => Value.fromI32(@bitCast(@as(u32, @truncate(raw)))),
                    .i64_val => Value.fromI64(@bitCast(raw)),
                    .f64_val => Value.fromNumber(@bitCast(raw)),
                    .bool_val => Value.fromBool(raw != 0),
                };
            }
        }
        if (self.overflow) |ov| {
            if (ov.get(name)) |v| return v;
        }
        return Value.undefinedVal();
    }

fn safeFloatToI32(n: f64) i32 {
    if (!std.math.isFinite(n) or n == 0.0) return 0;
    const trunc = @trunc(n);
    const mod_val = @rem(trunc, 4294967296.0);
    var iv: i64 = @intFromFloat(mod_val);
    if (iv >= 2147483648) iv -= 4294967296 else if (iv < -2147483648) iv += 4294967296;
    return @intCast(iv);
}

fn safeFloatToI64(n: f64) i64 {
    if (!std.math.isFinite(n) or n == 0.0) return 0;
    if (n >= 9223372036854774784.0) return std.math.maxInt(i64);
    if (n <= -9223372036854775808.0) return std.math.minInt(i64);
    return @intFromFloat(@trunc(n));
}

    /// Write a property by name, promoting to `OverflowMap` if adding a dynamic key to a non-sealed object.
    pub fn setProperty(self: *AotObjectHeader, allocator: std.mem.Allocator, name: []const u8, val: Value) !bool {
        const shape_frozen = if (self.shape) |s| s.isFrozen() else false;
        const shape_sealed = if (self.shape) |s| s.isSealed() else false;
        if ((self.flags & ObjectFlags.frozen) != 0 or shape_frozen) return false;
        if (self.shape) |shape| {
            if (shape.findField(name)) |f| {
                if (self.overflow) |ov| {
                    ov.clearInlineDeleted(f.slot_index);
                }
                const raw: u64 = switch (f.kind) {
                    .nanbox, .aot_obj, .js_string, .js_array => val.bits(),
                    .i32_val => @as(u32, @bitCast(safeFloatToI32(val.toNumber()))),
                    .i64_val => @bitCast(safeFloatToI64(val.toNumber())),
                    .f64_val => @bitCast(val.toNumber()),
                    .bool_val => @intFromBool(val.toBoolean()),
                };
                self.writeRawSlot(f.slot_index, raw);
                return true;
            }
        }
        if ((self.flags & ObjectFlags.sealed) != 0 or shape_sealed) return false;
        const ov = self.overflow orelse blk: {
            const created = try OverflowMap.create(allocator);
            self.overflow = created;
            self.flags |= ObjectFlags.has_overflow;
            break :blk created;
        };
        try ov.put(name, val);
        return true;
    }

    pub fn deleteProperty(self: *AotObjectHeader, allocator: std.mem.Allocator, name: []const u8) !bool {
        const shape_locked = if (self.shape) |s| (s.isSealed() or s.isFrozen()) else false;
        if ((self.flags & (ObjectFlags.sealed | ObjectFlags.frozen)) != 0 or shape_locked) {
            return false;
        }
        if (self.shape) |shape| {
            if (shape.findField(name)) |f| {
                const ov = self.overflow orelse blk: {
                    const created = try OverflowMap.create(allocator);
                    self.overflow = created;
                    self.flags |= ObjectFlags.has_overflow;
                    break :blk created;
                };
                try ov.markInlineDeleted(f.slot_index);
                return true;
            }
        }
        if (self.overflow) |ov| {
            return ov.deleteKey(name);
        }
        return true;
    }

    /// Collect all live own property keys (matching `Object.keys` declaration + expando order).
    pub fn ownKeys(self: *const AotObjectHeader, allocator: std.mem.Allocator) ![][]const u8 {
        var keys: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer keys.deinit(allocator);
        if (self.shape) |shape| {
            for (shape.fieldSlice()) |f| {
                if (self.overflow) |ov| {
                    if (ov.isInlineDeleted(f.slot_index)) continue;
                }
                try keys.append(allocator, f.name.slice());
            }
        }
        if (self.overflow) |ov| {
            for (ov.entries.items) |e| {
                if (!e.deleted) try keys.append(allocator, e.key);
            }
        }
        return keys.toOwnedSlice(allocator);
    }

    pub const JsonStringifyError = std.mem.Allocator.Error || error{CircularReference};

    /// Append this object's JSON directly into `out` in O(F) with true cycle detection
    /// (returning `error.CircularReference` instead of silently emitting `"null"`).
    pub fn stringifyJsonInto(self: *const AotObjectHeader, allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8)) JsonStringifyError!void {
        var ancestors: std.ArrayListUnmanaged(usize) = .empty;
        defer ancestors.deinit(allocator);
        try self.stringifyJsonRec(allocator, out, "", 0, &ancestors);
    }

    /// Serialize to JSON with optional pretty-print `space` indentation (clamped to 10 bytes per ECMA-262)
    /// and true circular-reference detection (`error.CircularReference`).
    pub fn stringifyJsonWithSpace(self: *const AotObjectHeader, allocator: std.mem.Allocator, space: []const u8) JsonStringifyError![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var ancestors: std.ArrayListUnmanaged(usize) = .empty;
        defer ancestors.deinit(allocator);
        const clamped = if (space.len > 10) space[0..10] else space;
        try self.stringifyJsonRec(allocator, &out, clamped, 0, &ancestors);
        return out.toOwnedSlice(allocator);
    }

    fn appendIndent(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), space: []const u8, depth: u32) std.mem.Allocator.Error!void {
        if (space.len == 0) return;
        try out.append(allocator, '\n');
        for (0..depth) |_| {
            try out.appendSlice(allocator, space);
        }
    }

    fn stringifyJsonRec(
        self: *const AotObjectHeader,
        allocator: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(u8),
        space: []const u8,
        depth: u32,
        ancestors: *std.ArrayListUnmanaged(usize),
    ) JsonStringifyError!void {
        const self_addr = @intFromPtr(self);
        for (ancestors.items) |a| {
            if (a == self_addr) return error.CircularReference;
        }
        try ancestors.append(allocator, self_addr);
        defer _ = ancestors.pop();

        try out.append(allocator, '{');
        var first = true;
        const ov_opt = self.overflow;
        if (self.shape) |shape| {
            for (shape.fieldSlice()) |f| {
                if (ov_opt) |ov| {
                    if (ov.isInlineDeleted(f.slot_index)) continue;
                }
                const raw = self.readRawSlot(f.slot_index);
                const v: Value = switch (f.kind) {
                    .nanbox, .aot_obj, .js_string, .js_array => Value.fromBits(raw),
                    .i32_val => Value.fromI32(@bitCast(@as(u32, @truncate(raw)))),
                    .i64_val => Value.fromI64(@bitCast(raw)),
                    .f64_val => Value.fromNumber(@bitCast(raw)),
                    .bool_val => Value.fromBool(raw != 0),
                };
                if (v.tag() == .undefined or v.tag() == .closure) continue;
                if (!first) try out.append(allocator, ',');
                first = false;
                try appendIndent(allocator, out, space, depth + 1);
                try appendJsonString(allocator, out, f.name.slice());
                try out.append(allocator, ':');
                if (space.len > 0) try out.append(allocator, ' ');
                try appendJsonValue(allocator, out, v, space, depth + 1, ancestors);
            }
        }
        if (ov_opt) |ov| {
            for (ov.entries.items) |e| {
                if (e.deleted) continue;
                if (e.value.tag() == .undefined or e.value.tag() == .closure) continue;
                if (!first) try out.append(allocator, ',');
                first = false;
                try appendIndent(allocator, out, space, depth + 1);
                try appendJsonString(allocator, out, e.key);
                try out.append(allocator, ':');
                if (space.len > 0) try out.append(allocator, ' ');
                try appendJsonValue(allocator, out, e.value, space, depth + 1, ancestors);
            }
        }
        if (!first) try appendIndent(allocator, out, space, depth);
        try out.append(allocator, '}');
    }

    /// Serialize to compact JSON matching `JSON.stringify` for AOT objects.
    pub fn stringifyJson(self: *const AotObjectHeader, allocator: std.mem.Allocator) JsonStringifyError![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        try self.stringifyJsonInto(allocator, &out);
        return out.toOwnedSlice(allocator);
    }

    /// Visit every GC-traced `Value` pointer slot in this object (skipping unboxed scalar slots and deleted slots!).
    pub fn visitGcSlots(self: *AotObjectHeader, ctx: anytype, comptime visitor: fn (@TypeOf(ctx), *Value) void) void {
        const slots = self.slotsPtr();
        if (self.shape) |shape| {
            for (0..shape.slot_count) |i| {
                const idx: u16 = @intCast(i);
                if (shape.isSlotUnboxed(idx)) continue;
                if (self.overflow) |ov| {
                    if (ov.isInlineDeleted(idx)) continue;
                }
                visitor(ctx, @ptrCast(&slots[i]));
            }
        }
        if (self.overflow) |ov| {
            for (ov.entries.items) |*e| {
                if (!e.deleted) visitor(ctx, &e.value);
            }
        }
    }
};

const JsonArrayCell = extern struct {
    gc: GcHeader,
    len: u32,
    cap: u32,
    data: ?[*]Value,
};

fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    const hex = "0123456789abcdef";
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0C => try out.appendSlice(allocator, "\\f"),
            0x00...0x07, 0x0B, 0x0E...0x1F => {
                var esc = [6]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
                try out.appendSlice(allocator, &esc);
            },
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

/// Exact ECMA-262 Number::toString(10) formatter for any IEEE-754 f64 (max 25 bytes, never overflows!).
pub fn formatJsF64Into(buf: []u8, v: f64, newline: bool) ?[]const u8 {
    if (std.math.isNan(v)) return if (newline) "NaN\n" else "NaN";
    if (std.math.isPositiveInf(v)) return if (newline) "Infinity\n" else "Infinity";
    if (std.math.isNegativeInf(v)) return if (newline) "-Infinity\n" else "-Infinity";
    if (v == 0.0) return if (newline) "0\n" else "0";

    const neg = std.math.signbit(v);
    const abs_v = @abs(v);

    // Format shortest scientific representation via Zig's Ryu/Dragonbox `{e}` (always <= 26 bytes!).
    var sci_buf: [48]u8 = undefined;
    const sci = std.fmt.bufPrint(&sci_buf, "{e}", .{abs_v}) catch return null;
    const e_pos = std.mem.indexOfScalar(u8, sci, 'e') orelse return null;
    const mant = sci[0..e_pos];
    const exp: i32 = std.fmt.parseInt(i32, sci[e_pos + 1 ..], 10) catch return null;

    // Extract significand digits without '.' and strip trailing zeros.
    var digits: [32]u8 = undefined;
    var k: usize = 0;
    for (mant) |c| {
        if (c >= '0' and c <= '9' and k < digits.len) {
            digits[k] = c;
            k += 1;
        }
    }
    while (k > 1 and digits[k - 1] == '0') : (k -= 1) {}
    if (k == 0) return if (newline) "0\n" else "0";

    const n: i32 = exp + 1; // digits before decimal point
    var pos: usize = 0;
    const pushChar = struct {
        fn f(b: []u8, p: *usize, ch: u8) bool {
            if (p.* >= b.len) return false;
            b[p.*] = ch;
            p.* += 1;
            return true;
        }
    }.f;

    if (neg) {
        if (!pushChar(buf, &pos, '-')) return null;
    }
    if (@as(i32, @intCast(k)) <= n and n <= 21) {
        for (digits[0..k]) |d| {
            if (!pushChar(buf, &pos, d)) return null;
        }
        var z: i32 = n - @as(i32, @intCast(k));
        while (z > 0) : (z -= 1) {
            if (!pushChar(buf, &pos, '0')) return null;
        }
    } else if (n > 0 and n <= 21) {
        const nu: usize = @intCast(n);
        for (digits[0..nu]) |d| {
            if (!pushChar(buf, &pos, d)) return null;
        }
        if (!pushChar(buf, &pos, '.')) return null;
        for (digits[nu..k]) |d| {
            if (!pushChar(buf, &pos, d)) return null;
        }
    } else if (n > -6 and n <= 0) {
        if (!pushChar(buf, &pos, '0')) return null;
        if (!pushChar(buf, &pos, '.')) return null;
        var z: i32 = -n;
        while (z > 0) : (z -= 1) {
            if (!pushChar(buf, &pos, '0')) return null;
        }
        for (digits[0..k]) |d| {
            if (!pushChar(buf, &pos, d)) return null;
        }
    } else {
        if (!pushChar(buf, &pos, digits[0])) return null;
        if (k > 1) {
            if (!pushChar(buf, &pos, '.')) return null;
            for (digits[1..k]) |d| {
                if (!pushChar(buf, &pos, d)) return null;
            }
        }
        if (!pushChar(buf, &pos, 'e')) return null;
        if (!pushChar(buf, &pos, if (exp >= 0) '+' else '-')) return null;
        var abs_exp: u32 = if (exp >= 0) @intCast(exp) else @intCast(-exp);
        var ebuf: [12]u8 = undefined;
        var elen: usize = 0;
        if (abs_exp == 0) {
            ebuf[0] = '0';
            elen = 1;
        } else {
            while (abs_exp > 0) : (abs_exp /= 10) {
                ebuf[elen] = @intCast('0' + (abs_exp % 10));
                elen += 1;
            }
        }
        var ei = elen;
        while (ei > 0) {
            ei -= 1;
            if (!pushChar(buf, &pos, ebuf[ei])) return null;
        }
    }
    if (newline) {
        if (!pushChar(buf, &pos, '\n')) return null;
    }
    return buf[0..pos];
}

fn appendJsonValue(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    v: Value,
    space: []const u8,
    depth: u32,
    ancestors: *std.ArrayListUnmanaged(usize),
) AotObjectHeader.JsonStringifyError!void {
    if (v.isNumber()) {
        const n = v.asNumber();
        if (std.math.isNan(n) or std.math.isInf(n)) {
            try out.appendSlice(allocator, "null");
        } else {
            var buf: [64]u8 = undefined;
            const txt = formatJsF64Into(&buf, n, false) orelse "0";
            try out.appendSlice(allocator, txt);
        }
        return;
    }
    switch (v.tag() orelse .null) {
        .null, .undefined => try out.appendSlice(allocator, "null"),
        .boolean => try out.appendSlice(allocator, if (v.asBool()) "true" else "false"),
        .string => try appendJsonString(allocator, out, v.asPtr(StrCell).slice()),
        .object => try v.asPtr(AotObjectHeader).stringifyJsonRec(allocator, out, space, depth, ancestors),
        .array => {
            const arr = v.asPtr(JsonArrayCell);
            const addr = @intFromPtr(arr);
            for (ancestors.items) |a| {
                if (a == addr) return error.CircularReference;
            }
            try ancestors.append(allocator, addr);
            defer _ = ancestors.pop();
            try out.append(allocator, '[');
            for (0..arr.len) |i| {
                if (i > 0) try out.append(allocator, ',');
                try AotObjectHeader.appendIndent(allocator, out, space, depth + 1);
                try appendJsonValue(allocator, out, arr.data.?[i], space, depth + 1, ancestors);
            }
            if (arr.len > 0) try AotObjectHeader.appendIndent(allocator, out, space, depth);
            try out.append(allocator, ']');
        },
        .closure => try out.appendSlice(allocator, "null"),
    }
}

test "CompiledShape + AotObject fixed-offset access, unboxed_bitmap GC skipping, Object.keys, JSON.stringify, and overflow promotion (#1075)" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const fields = [_]FieldDesc{
        .{ .name = StaticAtom.fromLit("x"), .slot_index = 0, .kind = .i64_val },
        .{ .name = StaticAtom.fromLit("label"), .slot_index = 1, .kind = .nanbox },
        .{ .name = StaticAtom.fromLit("score"), .slot_index = 2, .kind = .f64_val },
    };
    // Slots 0 (i64) and 2 (f64) are unboxed -> bitmap = 0b101 = 5.
    const point_shape = CompiledShape{
        .shape_id = 101,
        .flags = 0, // extensible
        .slot_count = fields.len,
        .unboxed_bitmap = 0b101,
        .fields = &fields,
    };

    const raw_mem = try allocator.alignedAlloc(u8, .@"8", point_shape.instanceByteSize());
    defer allocator.free(raw_mem);
    const obj: *AotObjectHeader = @ptrCast(raw_mem.ptr);
    obj.* = .{
        .gc = GcHeader.init(.aot_object, point_shape.instanceByteSize(), false),
        .shape = &point_shape,
        .prop_count = point_shape.slot_count,
    };
    defer if (obj.overflow) |ov| ov.destroy();

    var label_str = StrCell.initStatic("vec2");
    obj.writeRawSlot(0, @bitCast(@as(i64, 42)));
    obj.writeRawSlot(1, Value.fromStringPtr(&label_str).bits());
    obj.writeRawSlot(2, @bitCast(@as(f64, 3.5)));

    // 1. Direct property access boxes unboxed fields seamlessly.
    try testing.expectEqual(@as(f64, 42.0), obj.getProperty("x").asNumber());
    try testing.expectEqualStrings("vec2", obj.getProperty("label").asPtr(StrCell).slice());
    try testing.expectEqual(@as(f64, 3.5), obj.getProperty("score").asNumber());

    // 2. GC slot visitor MUST skip slots 0 & 2 (unboxed_bitmap = 0b101) and visit ONLY slot 1!
    var visited_count: usize = 0;
    const Counter = struct {
        count: *usize,
        fn visit(self: @This(), slot: *Value) void {
            _ = slot;
            self.count.* += 1;
        }
    };
    obj.visitGcSlots(Counter{ .count = &visited_count }, Counter.visit);
    try testing.expectEqual(@as(usize, 1), visited_count);

    // 3. Dynamic overflow promotion adds expando property without mutating static CompiledShape.
    try testing.expect(try obj.setProperty(allocator, "extra", Value.fromBool(true)));
    try testing.expect(obj.getProperty("extra").asBool());

    const keys = try obj.ownKeys(allocator);
    defer allocator.free(keys);
    try testing.expectEqual(@as(usize, 4), keys.len);
    try testing.expectEqualStrings("extra", keys[3]);

    // 4. JSON.stringify produces valid JS JSON across mixed unboxed + string + overflow + array + control chars.
    const json = try obj.stringifyJson(allocator);
    defer allocator.free(json);
    try testing.expectEqualStrings("{\"x\":42,\"label\":\"vec2\",\"score\":3.5,\"extra\":true}", json);

    var arr_elems = [_]Value{ Value.fromI64(1), Value.fromI64(2) };
    var arr_cell = JsonArrayCell{
        .gc = GcHeader.init(.array, @sizeOf(JsonArrayCell), true),
        .len = 2,
        .cap = 2,
        .data = &arr_elems,
    };
    var ctrl_str = StrCell.initStatic("a\x01\x08b");
    try testing.expect(try obj.setProperty(allocator, "nums", Value.fromArrayPtr(&arr_cell)));
    try testing.expect(try obj.setProperty(allocator, "ctrl", Value.fromStringPtr(&ctrl_str)));
    const json2 = try obj.stringifyJson(allocator);
    defer allocator.free(json2);
    try testing.expect(std.mem.indexOf(u8, json2, "\"nums\":[1,2]") != null);
    try testing.expect(std.mem.indexOf(u8, json2, "\"ctrl\":\"a\\u0001\\bb\"") != null);

    // 5. Wave 12C: pretty-print `space` indentation and true CircularReference detection!
    const pretty = try obj.stringifyJsonWithSpace(allocator, "  ");
    defer allocator.free(pretty);
    try testing.expect(std.mem.indexOf(u8, pretty, "\n  \"x\": 42,") != null);
    try testing.expect(std.mem.indexOf(u8, pretty, "\n    1,\n    2\n  ]") != null);

    try testing.expect(try obj.setProperty(allocator, "self", Value.fromObjectPtr(obj)));
    try testing.expectError(error.CircularReference, obj.stringifyJson(allocator));
}
