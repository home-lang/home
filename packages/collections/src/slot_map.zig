//! Dense storage with stable, generation-checked keys (`SlotMap<T>`) and
//! niche-friendly integer wrappers (`NonZeroU64`, `NonMaxU32`), inspired by
//! Blood's `std/slot_map.blood` and layout conventions (RFC 0003).

const std = @import("std");

/// Non-zero 64-bit unsigned integer (`0` is reserved as the sentinel/niche).
pub const NonZeroU64 = struct {
    raw: u64,

    pub fn new(v: u64) ?NonZeroU64 {
        if (v == 0) return null;
        return .{ .raw = v };
    }

    pub fn get(self: NonZeroU64) u64 {
        return self.raw;
    }
};

/// 32-bit unsigned integer strictly below `u32.MAX` (`u32.MAX` is reserved as the niche).
pub const NonMaxU32 = struct {
    raw: u32,

    pub const SENTINEL: u32 = std.math.maxInt(u32);

    pub fn new(v: u32) ?NonMaxU32 {
        if (v == SENTINEL) return null;
        return .{ .raw = v };
    }

    pub fn get(self: NonMaxU32) u32 {
        return self.raw;
    }
};

/// Dense arena with O(1) insert, lookup, and swap-remove using 64-bit
/// generation-checked keys `(gen32 << 32) | slot32`.
///
/// Odd generations mark occupied slots; even generations mark free slots.
/// Stale keys from removed entries never match values later placed in the same slot.
pub fn SlotMap(comptime T: type) type {
    return struct {
        const Self = @This();
        const NO_SLOT: u32 = std.math.maxInt(u32);

        pub const Key = struct {
            /// High 32 bits = odd generation; low 32 bits = slot index.
            word: u64,

            pub fn raw(self: Key) u64 {
                return self.word;
            }

            pub fn fromRaw(w: u64) ?Key {
                if (((w >> 32) & 1) == 1 and (w & 0xffff_ffff) != NO_SLOT) {
                    return .{ .word = w };
                }
                return null;
            }

            pub fn slotIndex(self: Key) u32 {
                return @truncate(self.word);
            }

            pub fn generation(self: Key) u32 {
                return @truncate(self.word >> 32);
            }

            pub fn eql(a: Key, b: Key) bool {
                return a.word == b.word;
            }
        };

        const Slot = struct {
            gen: u32,
            /// When `gen` is odd, `at` indexes `values`/`keys`; when even, `at` is next free slot.
            at: u32,
        };

        allocator: std.mem.Allocator,
        values: std.ArrayList(T) = .empty,
        keys: std.ArrayList(Key) = .empty,
        slots: std.ArrayList(Slot) = .empty,
        free_head: u32 = NO_SLOT,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.values.deinit(self.allocator);
            self.keys.deinit(self.allocator);
            self.slots.deinit(self.allocator);
        }

        pub fn len(self: *const Self) usize {
            return self.values.items.len;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.values.items.len == 0;
        }

        pub fn valuesSlice(self: *const Self) []const T {
            return self.values.items;
        }

        pub fn valuesSliceMut(self: *Self) []T {
            return self.values.items;
        }

        pub fn insert(self: *Self, value: T) !Key {
            const at: u32 = @intCast(self.values.items.len);
            var slot_idx: u32 = self.free_head;
            var gen: u32 = 1;

            if (slot_idx == NO_SLOT) {
                if (self.slots.items.len >= NO_SLOT) return error.SlotMapFull;
                slot_idx = @intCast(self.slots.items.len);
                try self.slots.append(self.allocator, .{ .gen = gen, .at = at });
            } else {
                const s = self.slots.items[slot_idx];
                gen = s.gen +% 1;
                self.free_head = s.at;
                self.slots.items[slot_idx] = .{ .gen = gen, .at = at };
            }

            const key = Key{ .word = (@as(u64, gen) << 32) | @as(u64, slot_idx) };
            errdefer {
                self.slots.items[slot_idx] = .{ .gen = gen +% 1, .at = self.free_head };
                self.free_head = slot_idx;
            }
            try self.keys.append(self.allocator, key);
            errdefer _ = self.keys.pop();
            try self.values.append(self.allocator, value);
            return key;
        }

        pub fn indexOf(self: *const Self, key: Key) ?usize {
            const idx = key.slotIndex();
            if (idx >= self.slots.items.len) return null;
            const s = self.slots.items[idx];
            if (s.gen != key.generation() or (s.gen & 1) == 0) return null;
            return s.at;
        }

        pub fn get(self: *const Self, key: Key) ?*const T {
            const at = self.indexOf(key) orelse return null;
            return &self.values.items[at];
        }

        pub fn getMut(self: *Self, key: Key) ?*T {
            const at = self.indexOf(key) orelse return null;
            return &self.values.items[at];
        }

        pub fn remove(self: *Self, key: Key) ?T {
            const at = self.indexOf(key) orelse return null;
            const slot_idx = key.slotIndex();
            const removed = self.values.swapRemove(at);
            _ = self.keys.swapRemove(at);

            // If another item moved into `at`, update its slot backpointer.
            if (at < self.keys.items.len) {
                const moved_key = self.keys.items[at];
                self.slots.items[moved_key.slotIndex()].at = @intCast(at);
            }

            // Bump generation to even (free) and push onto freelist.
            const prev_gen = self.slots.items[slot_idx].gen;
            self.slots.items[slot_idx] = .{ .gen = prev_gen +% 1, .at = self.free_head };
            self.free_head = slot_idx;
            return removed;
        }
    };
}

test "SlotMap: O(1) insert, lookup, swap-remove, and stale-key rejection" {
    var sm = SlotMap(u32).init(std.testing.allocator);
    defer sm.deinit();

    const k1 = try sm.insert(10);
    const k2 = try sm.insert(20);
    const k3 = try sm.insert(30);

    try std.testing.expectEqual(@as(usize, 3), sm.len());
    try std.testing.expectEqual(@as(u32, 20), sm.get(k2).?.*);

    // Removing k2 moves k3's value into slot 1, keeping k3 valid and invalidating k2.
    try std.testing.expectEqual(@as(?u32, 20), sm.remove(k2));
    try std.testing.expect(sm.get(k2) == null);
    try std.testing.expectEqual(@as(u32, 30), sm.get(k3).?.*);
    try std.testing.expectEqual(@as(u32, 10), sm.get(k1).?.*);

    // Reusing the freed slot produces a higher odd generation; old k2 stays stale!
    const k4 = try sm.insert(40);
    try std.testing.expectEqual(k2.slotIndex(), k4.slotIndex());
    try std.testing.expect(!k2.eql(k4));
    try std.testing.expect(sm.get(k2) == null);
    try std.testing.expectEqual(@as(u32, 40), sm.get(k4).?.*);

    // Raw key round-trip rejects even generations and NO_SLOT.
    try std.testing.expect(SlotMap(u32).Key.fromRaw(k4.raw()).?.eql(k4));
    try std.testing.expect(SlotMap(u32).Key.fromRaw(0) == null);
}

test "NonZeroU64 and NonMaxU32 validate sentinel boundaries" {
    try std.testing.expect(NonZeroU64.new(0) == null);
    try std.testing.expectEqual(@as(u64, 42), NonZeroU64.new(42).?.get());
    try std.testing.expect(NonMaxU32.new(std.math.maxInt(u32)) == null);
    try std.testing.expectEqual(@as(u32, 7), NonMaxU32.new(7).?.get());
}
