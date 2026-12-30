//! Generational opaque handle table for typed hot-reload (`--emit dylib --state-type`)
//! and stateful C-ABI callbacks, inspired by Blood's `std/hot.blood` (RFC 0003).
//!
//! Handle layout (64 bits):
//!   `(image_tag28 << 36) | (slot_gen20 << 16) | slot16`
//!
//! Every access validates:
//! 1. `image_tag28` matches this table (disjoint across independent `cdylib`s; shared across hot-reload dylibs).
//! 2. `slot16 < capacity` and `slot_gen20 != 0` matches the live slot's generation.
//! 3. 4-state atomic lifecycle (`free` / `idle` / `taken` / `busy`).
//! 4. Thread ownership (`owner_tid` for thread-pinned handles, exclusive claim for shared handles).
//! 5. `(size, alignment)` and 128-bit nominal+structural ABI tag preventing type confusion.
//! 6. Non-wrapping retirement: once a slot reaches `HOT_SLOT_GEN_MAX`, it retires off the freelist forever.

const std = @import("std");

pub const HOT_SLOT_GEN_MAX: u32 = (@as(u32, 1) << 20) - 1;

pub const SlotLifecycle = enum(u8) {
    free = 0,
    idle = 1,
    taken = 2,
    busy = 3,
    retired = 4,
};

pub const BoxClaim = enum {
    claimed,
    busy,
    invalid,
};

pub const TypeAbiTag = struct {
    size: usize,
    alignment: usize,
    hash_lo: u64,
    hash_hi: u64,

    pub fn of(comptime T: type) TypeAbiTag {
        const name = @typeName(T);
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(name, &digest, .{});
        return .{
            .size = @sizeOf(T),
            .alignment = @alignOf(T),
            .hash_lo = std.mem.readInt(u64, digest[0..8], .little),
            .hash_hi = std.mem.readInt(u64, digest[8..16], .little),
        };
    }

    pub fn eql(a: TypeAbiTag, b: TypeAbiTag) bool {
        return a.size == b.size and
            a.alignment == b.alignment and
            a.hash_lo == b.hash_lo and
            a.hash_hi == b.hash_hi;
    }
};

pub const HotHandleTable = struct {
    const Slot = struct {
        lifecycle: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(SlotLifecycle.free)),
        gen: u32 = 0,
        shared: bool = false,
        owner_tid: u64 = 0,
        abi: TypeAbiTag = .{ .size = 0, .alignment = 1, .hash_lo = 0, .hash_hi = 0 },
        payload: ?*anyopaque = null,
    };

    allocator: std.mem.Allocator,
    image_tag28: u32,
    slots: []Slot,

    pub fn init(allocator: std.mem.Allocator, capacity: u16, seed_addr: usize) !HotHandleTable {
        const cap: usize = @max(@as(usize, 1), @as(usize, capacity));
        const slots = try allocator.alloc(Slot, cap);
        for (slots) |*s| s.* = .{};

        // SplitMix64 fold producing a non-zero 28-bit image tag.
        var z: u64 = @as(u64, seed_addr) ^ 0x9e3779b97f4a7c15;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        z = z ^ (z >> 31);
        const tag28: u32 = @as(u32, @truncate(z & 0x0fff_ffff)) | 1;

        return .{
            .allocator = allocator,
            .image_tag28 = tag28,
            .slots = slots,
        };
    }

    pub fn deinit(self: *HotHandleTable) void {
        self.allocator.free(self.slots);
    }

    fn packHandle(self: *const HotHandleTable, slot_idx: u16, gen20: u32) u64 {
        return (@as(u64, self.image_tag28) << 36) | (@as(u64, gen20) << 16) | @as(u64, slot_idx);
    }

    fn decodeHandle(self: *const HotHandleTable, handle: u64) ?struct { slot: u16, gen: u32 } {
        if (handle == 0) return null;
        const tag28: u32 = @truncate((handle >> 36) & 0x0fff_ffff);
        if (tag28 != self.image_tag28) return null;
        const gen20: u32 = @truncate((handle >> 16) & 0x000f_ffff);
        if (gen20 == 0) return null;
        const slot_idx: u16 = @truncate(handle & 0xffff);
        if (slot_idx >= self.slots.len) return null;
        return .{ .slot = slot_idx, .gen = gen20 };
    }

    /// Store an owned pointer in a slot, returning a generation-tagged handle or `null` if full.
    pub fn tryBoxNew(
        self: *HotHandleTable,
        comptime T: type,
        ptr: *T,
        shared: bool,
        current_tid: u64,
    ) ?u64 {
        for (self.slots, 0..) |*slot, i| {
            if (slot.lifecycle.cmpxchgStrong(
                @intFromEnum(SlotLifecycle.free),
                @intFromEnum(SlotLifecycle.busy),
                .acq_rel,
                .acquire,
            ) == null) {
                const next_gen = slot.gen + 1;
                if (next_gen > HOT_SLOT_GEN_MAX) {
                    slot.gen = 0;
                    slot.lifecycle.store(@intFromEnum(SlotLifecycle.retired), .release);
                    continue;
                }
                slot.gen = next_gen;
                slot.shared = shared;
                slot.owner_tid = current_tid;
                slot.abi = TypeAbiTag.of(T);
                slot.payload = @ptrCast(ptr);
                slot.lifecycle.store(@intFromEnum(SlotLifecycle.idle), .release);
                return self.packHandle(@intCast(i), next_gen);
            }
        }
        return null;
    }

    /// Tri-state claim (`claimed` / `busy` / `invalid`) for safe C-ABI entry points.
    pub fn tryBoxClaim(
        self: *HotHandleTable,
        comptime T: type,
        handle: u64,
        current_tid: u64,
    ) struct { status: BoxClaim, ptr: ?*T = null } {
        const dec = self.decodeHandle(handle) orelse return .{ .status = .invalid };
        const slot = &self.slots[dec.slot];

        const prev = slot.lifecycle.cmpxchgStrong(
            @intFromEnum(SlotLifecycle.idle),
            @intFromEnum(SlotLifecycle.busy),
            .acq_rel,
            .acquire,
        );
        if (prev) |state_raw| {
            if (state_raw == @intFromEnum(SlotLifecycle.busy) or state_raw == @intFromEnum(SlotLifecycle.taken)) {
                if (slot.gen == dec.gen and slot.abi.eql(TypeAbiTag.of(T))) {
                    return .{ .status = .busy };
                }
            }
            return .{ .status = .invalid };
        }

        if (slot.gen != dec.gen or !slot.abi.eql(TypeAbiTag.of(T)) or (!slot.shared and slot.owner_tid != current_tid)) {
            slot.lifecycle.store(@intFromEnum(SlotLifecycle.idle), .release);
            return .{ .status = .invalid };
        }
        return .{ .status = .claimed, .ptr = @ptrCast(@alignCast(slot.payload.?)) };
    }

    /// Release a previously claimed lease back to `idle`.
    pub fn releaseClaim(self: *HotHandleTable, handle: u64) void {
        const dec = self.decodeHandle(handle) orelse return;
        const slot = &self.slots[dec.slot];
        if (slot.gen == dec.gen) {
            slot.lifecycle.store(@intFromEnum(SlotLifecycle.idle), .release);
        }
    }

    /// Remove and return the boxed pointer, retiring the slot if generation reached `HOT_SLOT_GEN_MAX`.
    pub fn tryBoxDrop(
        self: *HotHandleTable,
        comptime T: type,
        handle: u64,
        current_tid: u64,
    ) ?*T {
        const claim = self.tryBoxClaim(T, handle, current_tid);
        if (claim.status != .claimed) return null;
        const dec = self.decodeHandle(handle).?;
        const slot = &self.slots[dec.slot];
        const ptr = claim.ptr;
        slot.payload = null;
        if (slot.gen >= HOT_SLOT_GEN_MAX) {
            slot.gen = 0;
            slot.lifecycle.store(@intFromEnum(SlotLifecycle.retired), .release);
        } else {
            slot.lifecycle.store(@intFromEnum(SlotLifecycle.free), .release);
        }
        return ptr;
    }
};

test "HotHandleTable: rejects wrong image, wrong type, wrong thread, busy, and stale handles" {
    const StateA = struct { hp: i32 };
    const StateB = struct { mp: i32 };

    var t1 = try HotHandleTable.init(std.testing.allocator, 4, 0x1000);
    defer t1.deinit();
    var t2 = try HotHandleTable.init(std.testing.allocator, 4, 0x2000);
    defer t2.deinit();

    var a = StateA{ .hp = 100 };
    const h = t1.tryBoxNew(StateA, &a, false, 7).?;

    // Disjoint image rejects foreign handle.
    try std.testing.expectEqual(BoxClaim.invalid, t2.tryBoxClaim(StateA, h, 7).status);
    // Same-size different nominal type rejected by 128-bit ABI tag!
    try std.testing.expectEqual(BoxClaim.invalid, t1.tryBoxClaim(StateB, h, 7).status);
    // Non-shared handle rejects another thread!
    try std.testing.expectEqual(BoxClaim.invalid, t1.tryBoxClaim(StateA, h, 8).status);

    // Valid claim succeeds, second concurrent claim reports `.busy`!
    const c1 = t1.tryBoxClaim(StateA, h, 7);
    try std.testing.expectEqual(BoxClaim.claimed, c1.status);
    try std.testing.expectEqual(@as(i32, 100), c1.ptr.?.hp);
    try std.testing.expectEqual(BoxClaim.busy, t1.tryBoxClaim(StateA, h, 7).status);
    t1.releaseClaim(h);

    // Drop invalidates old handle permanently even after slot reuse.
    try std.testing.expect(t1.tryBoxDrop(StateA, h, 7) != null);
    var a2 = StateA{ .hp = 200 };
    const h2 = t1.tryBoxNew(StateA, &a2, false, 7).?;
    try std.testing.expect(h2 != h);
    try std.testing.expectEqual(BoxClaim.invalid, t1.tryBoxClaim(StateA, h, 7).status);
    try std.testing.expect(t1.tryBoxDrop(StateA, h2, 7) != null);
}
