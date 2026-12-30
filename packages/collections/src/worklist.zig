//! L1-hot dense-bitset + sparse-overflow `IdSet` and deduplicating `Worklist`
//! (RFC 0003 Wave 2).
//!
//! IDs `0..4095` live in an inline 512-byte bitset with zero heap allocations.
//! Any ID `>= 4096` transparently spills into a sparse `AutoHashMap`.

const std = @import("std");

pub const DENSE_CAPACITY: usize = 4096;
const DENSE_WORDS: usize = DENSE_CAPACITY / 64;

pub fn IdSet(comptime T: type) type {
    comptime {
        const info = @typeInfo(T);
        if (info != .int or info.int.signedness != .unsigned) {
            @compileError("IdSet requires an unsigned integer ID type (e.g. u32 or u64)");
        }
    }

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        dense: [DENSE_WORDS]u64 = @splat(0),
        dense_count: usize = 0,
        sparse: ?std.AutoHashMap(T, void) = null,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            if (self.sparse) |*s| s.deinit();
        }

        pub fn count(self: *const Self) usize {
            const sparse_len: usize = if (self.sparse) |*s| s.count() else 0;
            return self.dense_count + sparse_len;
        }

        pub fn contains(self: *const Self, id: T) bool {
            if (id < DENSE_CAPACITY) {
                const idx: usize = @intCast(id);
                const word = self.dense[idx >> 6];
                const mask = @as(u64, 1) << @intCast(idx & 63);
                return (word & mask) != 0;
            }
            if (self.sparse) |*s| return s.contains(id);
            return false;
        }

        /// Insert `id`. Returns `true` if `id` was newly added, `false` if already present.
        pub fn insert(self: *Self, id: T) !bool {
            if (id < DENSE_CAPACITY) {
                const idx: usize = @intCast(id);
                const w = idx >> 6;
                const mask = @as(u64, 1) << @intCast(idx & 63);
                if ((self.dense[w] & mask) != 0) return false;
                self.dense[w] |= mask;
                self.dense_count += 1;
                return true;
            }
            if (self.sparse == null) {
                self.sparse = std.AutoHashMap(T, void).init(self.allocator);
            }
            const gop = try self.sparse.?.getOrPut(id);
            return !gop.found_existing;
        }

        /// Remove `id`. Returns `true` if `id` was present.
        pub fn remove(self: *Self, id: T) bool {
            if (id < DENSE_CAPACITY) {
                const idx: usize = @intCast(id);
                const w = idx >> 6;
                const mask = @as(u64, 1) << @intCast(idx & 63);
                if ((self.dense[w] & mask) == 0) return false;
                self.dense[w] &= ~mask;
                self.dense_count -= 1;
                return true;
            }
            if (self.sparse) |*s| return s.remove(id);
            return false;
        }

        pub fn clear(self: *Self) void {
            self.dense = @splat(0);
            self.dense_count = 0;
            if (self.sparse) |*s| s.clearRetainingCapacity();
        }
    };
}

/// Deduplicating LIFO worklist backed by `IdSet(T)`. Pushing an already-queued
/// ID is an O(1) no-op; popping removes it from the membership set so future
/// invalidations can re-enqueue it.
pub fn Worklist(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        in_queue: IdSet(T),
        stack: std.ArrayList(T) = .empty,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{
                .allocator = allocator,
                .in_queue = IdSet(T).init(allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            self.in_queue.deinit();
            self.stack.deinit(self.allocator);
        }

        pub fn push(self: *Self, id: T) !bool {
            if (!try self.in_queue.insert(id)) return false;
            errdefer _ = self.in_queue.remove(id);
            try self.stack.append(self.allocator, id);
            return true;
        }

        pub fn pop(self: *Self) ?T {
            const id = self.stack.pop() orelse return null;
            _ = self.in_queue.remove(id);
            return id;
        }

        pub fn len(self: *const Self) usize {
            return self.stack.items.len;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.stack.items.len == 0;
        }
    };
}

test "worklist: inline dense bitset handles 0..4095 zero-alloc and spills sparse IDs cleanly" {
    const alloc = std.testing.allocator;
    var set = IdSet(u32).init(alloc);
    defer set.deinit();

    // Dense path (no sparse map allocated)
    try std.testing.expect(try set.insert(0));
    try std.testing.expect(!try set.insert(0));
    try std.testing.expect(try set.insert(4095));
    try std.testing.expect(set.sparse == null);
    try std.testing.expectEqual(@as(usize, 2), set.count());

    // Spill path
    try std.testing.expect(try set.insert(4096));
    try std.testing.expect(try set.insert(1_000_000));
    try std.testing.expect(set.sparse != null);
    try std.testing.expect(set.contains(4096));
    try std.testing.expect(set.contains(1_000_000));
    try std.testing.expectEqual(@as(usize, 4), set.count());

    try std.testing.expect(set.remove(4095));
    try std.testing.expect(!set.contains(4095));
    try std.testing.expect(set.remove(1_000_000));
    try std.testing.expectEqual(@as(usize, 2), set.count());

    // Deduplicating worklist
    var wl = Worklist(u64).init(alloc);
    defer wl.deinit();

    try std.testing.expect(try wl.push(10));
    try std.testing.expect(!try wl.push(10)); // deduped!
    try std.testing.expect(try wl.push(99_999));
    try std.testing.expectEqual(@as(usize, 2), wl.len());

    try std.testing.expectEqual(@as(u64, 99_999), wl.pop().?);
    try std.testing.expectEqual(@as(u64, 10), wl.pop().?);
    try std.testing.expect(wl.pop() == null);

    // Re-enqueue after pop succeeds.
    try std.testing.expect(try wl.push(10));
    try std.testing.expectEqual(@as(u64, 10), wl.pop().?);
}
