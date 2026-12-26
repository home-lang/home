// Home Programming Language - Atomic Operations
// Lock-free programming primitives

const std = @import("std");

/// Atomic counter with common operations
pub fn AtomicCounter(comptime T: type) type {
    return struct {
        const Self = @This();

        value: std.atomic.Value(T),

        pub fn init(initial: T) Self {
            return .{ .value = std.atomic.Value(T).init(initial) };
        }

        pub fn load(self: *const Self) T {
            return self.value.load(.monotonic);
        }

        pub fn store(self: *Self, val: T) void {
            self.value.store(val, .monotonic);
        }

        pub fn increment(self: *Self) T {
            return self.value.fetchAdd(1, .monotonic);
        }

        pub fn decrement(self: *Self) T {
            return self.value.fetchSub(1, .monotonic);
        }

        pub fn add(self: *Self, delta: T) T {
            return self.value.fetchAdd(delta, .monotonic);
        }

        pub fn sub(self: *Self, delta: T) T {
            return self.value.fetchSub(delta, .monotonic);
        }

        pub fn compareAndSwap(self: *Self, expected: T, desired: T) ?T {
            return self.value.cmpxchgStrong(expected, desired, .monotonic, .monotonic);
        }
    };
}

/// Atomic flag for simple boolean synchronization
pub const AtomicFlag = struct {
    value: std.atomic.Value(bool),

    pub fn init() AtomicFlag {
        return .{ .value = std.atomic.Value(bool).init(false) };
    }

    pub fn testAndSet(self: *AtomicFlag) bool {
        return self.value.swap(true, .acquire);
    }

    pub fn clear(self: *AtomicFlag) void {
        self.value.store(false, .release);
    }

    pub fn isSet(self: *const AtomicFlag) bool {
        return self.value.load(.acquire);
    }
};

/// Atomic pointer with ABA protection (tagged pointer)
pub fn AtomicTaggedPtr(comptime T: type) type {
    return struct {
        const Self = @This();
        const ADDR_MASK: u64 = 0x0000_FFFF_FFFF_FFFF;
        const SIGN_BIT: u64 = 1 << 47;
        const UPPER_MASK: u64 = 0xFFFF_0000_0000_0000;

        pub const Snapshot = struct {
            ptr: ?*T,
            tag: u16,
        };

        value: std.atomic.Value(u64),

        fn pack(ptr: ?*T, tag: u16) u64 {
            const addr: u64 = if (ptr) |p| @intFromPtr(p) else 0;
            // Verify canonical 48-bit pointer (upper 16 bits all 0 or all 1 matching bit 47).
            const sign_extended_upper: u64 = if ((addr & SIGN_BIT) != 0) UPPER_MASK else 0;
            std.debug.assert((addr & UPPER_MASK) == sign_extended_upper);
            return (@as(u64, tag) << 48) | (addr & ADDR_MASK);
        }

        fn unpack(raw: u64) Snapshot {
            const tag: u16 = @truncate(raw >> 48);
            const low = raw & ADDR_MASK;
            if (low == 0) return .{ .ptr = null, .tag = tag };
            // Sign-extend bit 47 so canonical high-half kernel pointers survive unpacking.
            const canonical = if ((low & SIGN_BIT) != 0) (low | UPPER_MASK) else low;
            return .{ .ptr = @ptrFromInt(@as(usize, @intCast(canonical))), .tag = tag };
        }

        pub fn init(ptr: ?*T) Self {
            return .{ .value = std.atomic.Value(u64).init(pack(ptr, 0)) };
        }

        pub fn loadTagged(self: *const Self) Snapshot {
            return unpack(self.value.load(.acquire));
        }

        pub fn load(self: *const Self) ?*T {
            return self.loadTagged().ptr;
        }

        pub fn store(self: *Self, ptr: ?*T) void {
            var old = self.value.load(.monotonic);
            while (true) {
                const old_tag: u16 = @truncate(old >> 48);
                const new_val = pack(ptr, old_tag +% 1);
                if (self.value.cmpxchgWeak(old, new_val, .acq_rel, .monotonic)) |actual| {
                    old = actual;
                } else {
                    return;
                }
            }
        }

        /// True ABA-safe compare-and-swap matching BOTH pointer address and 16-bit tag.
        pub fn compareAndSwapTagged(self: *Self, expected: Snapshot, desired: ?*T) bool {
            const expected_raw = pack(expected.ptr, expected.tag);
            const desired_raw = pack(desired, expected.tag +% 1);
            return self.value.cmpxchgStrong(expected_raw, desired_raw, .acq_rel, .acquire) == null;
        }

        pub fn compareAndSwap(self: *Self, expected: ?*T, desired: ?*T) bool {
            const snap = self.loadTagged();
            if (snap.ptr != expected) return false;
            return self.compareAndSwapTagged(snap, desired);
        }
    };
}

test "atomic counter" {
    const testing = std.testing;

    var counter = AtomicCounter(u32).init(0);

    _ = counter.increment();
    _ = counter.increment();
    try testing.expectEqual(@as(u32, 2), counter.load());

    _ = counter.decrement();
    try testing.expectEqual(@as(u32, 1), counter.load());
}

test "atomic flag" {
    const testing = std.testing;

    var flag = AtomicFlag.init();

    try testing.expect(!flag.isSet());

    const was_set = flag.testAndSet();
    try testing.expect(!was_set);
    try testing.expect(flag.isSet());

    flag.clear();
    try testing.expect(!flag.isSet());
}

test "atomic tagged pointer" {
    const testing = std.testing;

    var value: u32 = 42;
    var ptr = AtomicTaggedPtr(u32).init(&value);

    const loaded = ptr.load();
    try testing.expect(loaded != null);
    try testing.expectEqual(@as(u32, 42), loaded.?.*);

    var new_value: u32 = 100;
    const swapped = ptr.compareAndSwap(&value, &new_value);
    try testing.expect(swapped);

    const loaded2 = ptr.load();
    try testing.expectEqual(@as(u32, 100), loaded2.?.*);
}
