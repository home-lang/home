//! Precise AOT Safepoint Stack-Map Walker & Moving Generational Nursery GC (#1076, D017).
//!
//! Defines the compact read-only `.home_stackmaps` binary table emitted by AOT backends
//! at every call/allocation safepoint, paired with a moving semispace nursery GC (`AotHeap`)
//! that relocates live `NanBox` heap objects in place without conservative scanning.

const std = @import("std");
const nb = @import("nanbox.zig");
const cs = @import("compiled_shape.zig");
const Value = nb.Value;
const GcHeader = nb.GcHeader;
const StrCell = nb.StrCell;
const AotObjectHeader = cs.AotObjectHeader;
const CompiledShape = cs.CompiledShape;

pub const STACKMAP_MAGIC = "HOMESM01";

/// Compact read-only safepoint record keyed by return PC.
pub const StackMapEntry = extern struct {
    /// Return PC address (or relative offset from `.text` base).
    return_pc: u64,
    /// Frame size in bytes (from FP down to SP).
    frame_size: u32,
    /// Bit `i` == 1 means callee-saved register `i` holds a live GC-traced `NanBox` `Value`.
    reg_bitmap: u32,
    /// Bit `j` == 1 means stack slot `[fp - 8 * (j + 1)]` holds a live GC-traced `NanBox` `Value`.
    stack_slot_bitmap: u64,
};

pub const StackMapTable = struct {
    entries: []const StackMapEntry = &.{},

    /// Binary-search `.home_stackmaps` by exact return PC (O(log N), zero heap allocs).
    pub fn lookup(self: *const StackMapTable, return_pc: u64) ?*const StackMapEntry {
        var lo: usize = 0;
        var hi: usize = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const pc = self.entries[mid].return_pc;
            if (pc == return_pc) return &self.entries[mid];
            if (pc < return_pc) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return null;
    }

    /// Serialize sorted stack-map entries into the `.home_stackmaps` binary section format.
    pub fn encode(allocator: std.mem.Allocator, entries: []const StackMapEntry) ![]u8 {
        const total = 8 + 4 + entries.len * @sizeOf(StackMapEntry);
        var buf = try allocator.alloc(u8, total);
        @memcpy(buf[0..8], STACKMAP_MAGIC);
        std.mem.writeInt(u32, buf[8..12], @intCast(entries.len), .little);
        const dst_bytes = buf[12..];
        const src_bytes: []const u8 = std.mem.sliceAsBytes(entries);
        @memcpy(dst_bytes, src_bytes);
        return buf;
    }
};

/// Active native AOT frame link registered when entering managed AOT code (or walked via FP chain).
pub const ActiveAotFrame = struct {
    parent: ?*ActiveAotFrame = null,
    return_pc: u64 = 0,
    saved_regs: []Value = &.{},
    stack_slots: []Value = &.{},
};

/// Heap-allocated mutable captured-variable box (`Cell<T>` for mutable closures / ESM live bindings).
pub const BoxCell = extern struct {
    gc: GcHeader,
    value: Value,
};

/// Heap-allocated JS array cell (`Tag.array`).
pub const ArrayCell = extern struct {
    gc: GcHeader,
    len: u32,
    cap: u32,
    data: ?[*]Value,
};

/// Heap-allocated closure cell (`Tag.closure`).
pub const ClosureCell = extern struct {
    gc: GcHeader,
    fn_ptr: *const anyopaque,
    arity: u16,
    env_len: u16,
    env: ?[*]Value,
};

/// Semispace moving generational nursery + old-gen allocator for `libhome-aot-rt`.
pub const AotHeap = struct {
    allocator: std.mem.Allocator,
    from_space: []align(8) u8,
    to_space: []align(8) u8,
    bump: usize = 0,
    collections: u64 = 0,
    bytes_copied: u64 = 0,
    stackmaps: StackMapTable = .{},
    top_frame: ?*ActiveAotFrame = null,
    pinned_roots: std.ArrayListUnmanaged(*Value) = .empty,
    /// Auxiliary heap buffers (string bytes) tracked for cleanup.
    aux_allocs: std.ArrayListUnmanaged([]u8) = .empty,
    /// Auxiliary 8-byte-aligned `[]Value` backing stores (arrays, closure envs).
    aux_value_allocs: std.ArrayListUnmanaged([]Value) = .empty,
    /// True once any object in this heap may have allocated a dynamic OverflowMap.
    /// Allows `collect()` and `deinit()` to skip scanning all objects when false.
    has_overflow_maps: bool = false,
    /// Optional runtime root-visitor hook (roots `AotRuntime.current_exception`, `microtasks`, `promises`).
    extra_root_ctx: ?*anyopaque = null,
    extra_root_fn: ?*const fn (?*anyopaque, *AotHeap, *usize) void = null,

    pub fn init(allocator: std.mem.Allocator, nursery_bytes: usize) !AotHeap {
        const cap = std.mem.alignForward(usize, @max(nursery_bytes, 64 * 1024), 4096);
        const from = try allocator.alignedAlloc(u8, .@"8", cap);
        errdefer allocator.free(from);
        const to = try allocator.alignedAlloc(u8, .@"8", cap);
        return .{
            .allocator = allocator,
            .from_space = from,
            .to_space = to,
        };
    }

    pub fn deinit(self: *AotHeap) void {
        self.destroyOverflowMapsInFromSpace();
        for (self.aux_allocs.items) |buf| self.allocator.free(buf);
        self.aux_allocs.deinit(self.allocator);
        for (self.aux_value_allocs.items) |vbuf| self.allocator.free(vbuf);
        self.aux_value_allocs.deinit(self.allocator);
        self.pinned_roots.deinit(self.allocator);
        self.allocator.free(self.from_space);
        self.allocator.free(self.to_space);
    }

    fn destroyOverflowMapsInFromSpace(self: *AotHeap) void {
        if (!self.has_overflow_maps) return;
        var off: usize = 0;
        while (off + 16 <= self.bump) {
            const hdr: *const GcHeader = @ptrCast(@alignCast(self.from_space.ptr + off));
            const sz = std.mem.alignForward(usize, @max(hdr.sizeBytes(), 16), 8);
            if (hdr.kind() == .aot_object and !hdr.isForwarded()) {
                const obj: *AotObjectHeader = @ptrCast(@alignCast(self.from_space.ptr + off));
                if (obj.overflow) |ov| {
                    ov.destroy();
                    obj.overflow = null;
                }
            }
            off += sz;
        }
    }

    pub fn registerStackMaps(self: *AotHeap, entries: []const StackMapEntry) void {
        self.stackmaps = .{ .entries = entries };
    }

    pub fn pushFrame(self: *AotHeap, frame: *ActiveAotFrame) void {
        frame.parent = self.top_frame;
        self.top_frame = frame;
    }

    pub fn popFrame(self: *AotHeap, frame: *ActiveAotFrame) void {
        std.debug.assert(self.top_frame == frame);
        self.top_frame = frame.parent;
    }

    pub fn allocRawUninit(self: *AotHeap, size_bytes: usize) ![]align(8) u8 {
        // Minimum cell size is 16 bytes so Cheney forwarding pointers at offset +8 never corrupt adjacent cells!
        const aligned = std.mem.alignForward(usize, @max(size_bytes, 16), 8);
        if (self.bump + aligned > self.from_space.len) {
            self.collect();
            // Proactively grow semispace when post-GC occupancy exceeds 50% (or allocation still doesn't fit)
            // so live heaps never thrash in O(N^2) back-to-back collections.
            if (self.bump + aligned > self.from_space.len or self.bump > self.from_space.len / 2) {
                try self.growSpaces(@max(self.from_space.len * 2, self.bump + aligned * 2));
            }
        }
        const slice = self.from_space[self.bump .. self.bump + aligned];
        self.bump += aligned;
        return @alignCast(slice);
    }

    pub fn allocRaw(self: *AotHeap, size_bytes: usize) ![]align(8) u8 {
        const slice = try self.allocRawUninit(size_bytes);
        @memset(slice, 0);
        return slice;
    }

    pub fn allocAotObject(self: *AotHeap, shape: *const CompiledShape) !*AotObjectHeader {
        const sz = shape.instanceByteSize();
        const mem = try self.allocRawUninit(sz);
        const obj: *AotObjectHeader = @ptrCast(mem.ptr);
        obj.* = .{
            .gc = GcHeader.init(.aot_object, sz, false),
            .shape = shape,
            .prop_count = shape.slot_count,
        };
        if (sz > AotObjectHeader.SLOTS_OFFSET) {
            @memset(mem[AotObjectHeader.SLOTS_OFFSET..sz], 0);
        }
        return obj;
    }

    pub fn allocString(self: *AotHeap, bytes: []const u8) !*StrCell {
        const copy = try self.allocator.dupe(u8, bytes);
        try self.aux_allocs.append(self.allocator, copy);
        const mem = try self.allocRawUninit(@sizeOf(StrCell));
        const cell: *StrCell = @ptrCast(mem.ptr);
        cell.* = .{
            .gc = GcHeader.init(.string, @sizeOf(StrCell), false),
            .ptr = copy.ptr,
            .len = @intCast(copy.len),
            .hash = nb.fnv1a32(copy),
        };
        return cell;
    }

    pub fn allocStringConcat(self: *AotHeap, a: []const u8, b: []const u8) !*StrCell {
        const total = a.len + b.len;
        const copy = try self.allocator.alloc(u8, total);
        @memcpy(copy[0..a.len], a);
        @memcpy(copy[a.len..total], b);
        try self.aux_allocs.append(self.allocator, copy);
        const mem = try self.allocRawUninit(@sizeOf(StrCell));
        const cell: *StrCell = @ptrCast(mem.ptr);
        cell.* = .{
            .gc = GcHeader.init(.string, @sizeOf(StrCell), false),
            .ptr = copy.ptr,
            .len = @intCast(copy.len),
            .hash = nb.fnv1a32(copy),
        };
        return cell;
    }

    pub fn allocBoxCell(self: *AotHeap, initial: Value) !*BoxCell {
        const mem = try self.allocRawUninit(@sizeOf(BoxCell));
        const cell: *BoxCell = @ptrCast(mem.ptr);
        cell.* = .{
            .gc = GcHeader.init(.cell, @sizeOf(BoxCell), false),
            .value = initial,
        };
        return cell;
    }

    fn inFromSpace(self: *const AotHeap, addr: usize) bool {
        const start = @intFromPtr(self.from_space.ptr);
        return addr >= start and addr < start + self.bump;
    }

    fn growSpaces(self: *AotHeap, new_cap: usize) !void {
        const cap = std.mem.alignForward(usize, new_cap, 4096);
        // Allocate BOTH new semispaces up-front so OOM never leaves from_space.len > to_space.len!
        const new_to = try self.allocator.alignedAlloc(u8, .@"8", cap);
        errdefer self.allocator.free(new_to);
        const new_other = try self.allocator.alignedAlloc(u8, .@"8", cap);
        self.allocator.free(self.to_space);
        self.to_space = new_to;
        self.collect();
        self.allocator.free(self.to_space);
        self.to_space = new_other;
    }

    pub fn visitRootSlot(self: *AotHeap, slot: *Value, to_bump: *usize) void {
        self.evacuateSlot(slot, to_bump);
    }

    /// Perform a precise Cheney semispace copying collection using `.home_stackmaps`!
    pub fn collect(self: *AotHeap) void {
        var to_bump: usize = 0;

        // 1. Visit pinned global/handle roots and runtime roots (exceptions, microtasks, promises).
        for (self.pinned_roots.items) |root_slot| {
            self.evacuateSlot(root_slot, &to_bump);
        }
        if (self.extra_root_fn) |rf| {
            rf(self.extra_root_ctx, self, &to_bump);
        }

        // 2. Walk active AOT stack frames using `.home_stackmaps` bitmaps.
        var cur = self.top_frame;
        while (cur) |frame| : (cur = frame.parent) {
            if (self.stackmaps.lookup(frame.return_pc)) |sm| {
                for (frame.saved_regs, 0..) |*reg_slot, ri| {
                    if (ri < 32 and (sm.reg_bitmap & (@as(u32, 1) << @intCast(ri))) != 0) {
                        self.evacuateSlot(reg_slot, &to_bump);
                    }
                }
                for (frame.stack_slots, 0..) |*stk_slot, si| {
                    if (si < 64 and (sm.stack_slot_bitmap & (@as(u64, 1) << @intCast(si))) != 0) {
                        self.evacuateSlot(stk_slot, &to_bump);
                    }
                }
            } else {
                // Frame without explicit stackmap record: conservatively visit declared managed slots.
                for (frame.saved_regs) |*reg_slot| self.evacuateSlot(reg_slot, &to_bump);
                for (frame.stack_slots) |*stk_slot| self.evacuateSlot(stk_slot, &to_bump);
            }
        }

        // 3. Cheney breadth-first scan of evacuated objects in to_space.
        var scan: usize = 0;
        while (scan < to_bump) {
            const hdr: *GcHeader = @ptrCast(@alignCast(self.to_space.ptr + scan));
            const sz = std.mem.alignForward(usize, @max(hdr.sizeBytes(), 16), 8);
            const Ctx = struct {
                heap: *AotHeap,
                to_bump: *usize,
                fn visit(c: @This(), slot: *Value) void {
                    c.heap.evacuateSlot(slot, c.to_bump);
                }
            };
            switch (hdr.kind()) {
                .aot_object => {
                    const obj: *AotObjectHeader = @ptrCast(@alignCast(self.to_space.ptr + scan));
                    obj.visitGcSlots(Ctx{ .heap = self, .to_bump = &to_bump }, Ctx.visit);
                },
                .cell => {
                    const box: *BoxCell = @ptrCast(@alignCast(self.to_space.ptr + scan));
                    self.evacuateSlot(&box.value, &to_bump);
                },
                .array => {
                    const arr: *ArrayCell = @ptrCast(@alignCast(self.to_space.ptr + scan));
                    if (arr.data) |d| {
                        for (0..arr.len) |i| self.evacuateSlot(&d[i], &to_bump);
                    }
                },
                .closure => {
                    const clo: *ClosureCell = @ptrCast(@alignCast(self.to_space.ptr + scan));
                    if (clo.env) |env| {
                        for (0..clo.env_len) |i| self.evacuateSlot(&env[i], &to_bump);
                    }
                },
                .free, .string, .promise, .async_state => {},
            }
            scan += sz;
        }

        // 4. Destroy overflow maps on dead (non-forwarded) objects in from_space before flipping.
        self.destroyOverflowMapsInFromSpace();

        // 5. Flip semispaces.
        const old_from = self.from_space;
        self.from_space = self.to_space;
        self.to_space = old_from;
        self.bump = to_bump;
        self.collections += 1;
        self.bytes_copied += to_bump;
    }

    fn evacuateSlot(self: *AotHeap, slot: *Value, to_bump: *usize) void {
        const val = slot.*;
        if (!val.isHeapPtr()) return;
        const addr: usize = @intCast(val.payload());
        if (!self.inFromSpace(addr)) return;

        const hdr: *GcHeader = @ptrFromInt(addr);
        if (hdr.isStatic()) return;

        if (hdr.isForwarded()) {
            // Forwarding pointer stored right after GcHeader (offset +8).
            const fwd_ptr_loc: *const usize = @ptrFromInt(addr + 8);
            const new_addr = fwd_ptr_loc.*;
            slot.* = retagPtr(val.tag().?, new_addr);
            return;
        }

        const sz = std.mem.alignForward(usize, @max(hdr.sizeBytes(), 16), 8);
        if (to_bump.* + sz > self.to_space.len) return;
        const dst = self.to_space[to_bump.* .. to_bump.* + sz];
        const src: [*]const u8 = @ptrFromInt(addr);
        @memcpy(dst, src[0..sz]);
        const new_addr = @intFromPtr(dst.ptr);
        to_bump.* += sz;

        // Mark forwarded and write forwarding address into old cell (+8).
        hdr.setForwarded(true);
        const fwd_ptr_loc: *usize = @ptrFromInt(addr + 8);
        fwd_ptr_loc.* = new_addr;
        slot.* = retagPtr(val.tag().?, new_addr);
    }

    fn retagPtr(tag: nb.Tag, addr: usize) Value {
        const p: *anyopaque = @ptrFromInt(addr);
        return switch (tag) {
            .object => Value.fromObjectPtr(p),
            .string => Value.fromStringPtr(p),
            .closure => Value.fromClosurePtr(p),
            .array => Value.fromArrayPtr(p),
            else => Value.undefinedVal(),
        };
    }
};

test "AOT stackmap walker + moving generational nursery 100k-iteration compaction stress (#1076)" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var heap = try AotHeap.init(allocator, 64 * 1024);
    defer heap.deinit();

    const node_fields = [_]cs.FieldDesc{
        .{ .name = cs.StaticAtom.fromLit("id"), .slot_index = 0, .kind = .i64_val },
        .{ .name = cs.StaticAtom.fromLit("next"), .slot_index = 1, .kind = .aot_obj },
    };
    // Slot 0 = unboxed i64 (bit 0 = 1), Slot 1 = GC pointer (bit 1 = 0).
    const node_shape = CompiledShape{
        .shape_id = 7,
        .flags = 1,
        .slot_count = 2,
        .unboxed_bitmap = 0b01,
        .fields = &node_fields,
    };

    const maps = [_]StackMapEntry{
        .{ .return_pc = 0x1000, .frame_size = 32, .reg_bitmap = 0b01, .stack_slot_bitmap = 0b01 },
        .{ .return_pc = 0x2000, .frame_size = 48, .reg_bitmap = 0b10, .stack_slot_bitmap = 0b11 },
    };
    heap.registerStackMaps(&maps);
    try testing.expect(heap.stackmaps.lookup(0x2000) != null);
    try testing.expect(heap.stackmaps.lookup(0x1500) == null);

    // Build a live 2-node object graph held across an active AOT stack frame while churning 100,000 allocations!
    const tail = try heap.allocAotObject(&node_shape);
    tail.writeRawSlot(0, 999);
    tail.writeRawSlot(1, Value.nullVal().bits());

    const head = try heap.allocAotObject(&node_shape);
    head.writeRawSlot(0, 123);
    head.writeRawSlot(1, Value.fromObjectPtr(tail).bits());

    var regs = [_]Value{ Value.fromObjectPtr(head), Value.fromI64(777) };
    var slots = [_]Value{ Value.fromObjectPtr(tail), Value.fromI64(888) };
    var frame = ActiveAotFrame{
        .return_pc = 0x1000,
        .saved_regs = &regs,
        .stack_slots = &slots,
    };
    heap.pushFrame(&frame);
    defer heap.popFrame(&frame);

    for (0..100_000) |i| {
        const tmp = try heap.allocAotObject(&node_shape);
        tmp.writeRawSlot(0, @intCast(i));
        tmp.writeRawSlot(1, Value.nullVal().bits());
    }

    // Multiple nursery compactions MUST have fired and relocated `head` & `tail` cleanly!
    try testing.expect(heap.collections > 20);
    const live_head = regs[0].asPtr(AotObjectHeader);
    try testing.expectEqual(@as(f64, 123.0), live_head.getProperty("id").asNumber());
    const live_tail = live_head.getProperty("next").asPtr(AotObjectHeader);
    try testing.expectEqual(@as(f64, 999.0), live_tail.getProperty("id").asNumber());
    try testing.expectEqual(@intFromPtr(live_tail), @intFromPtr(slots[0].asPtr(AotObjectHeader)));
}
