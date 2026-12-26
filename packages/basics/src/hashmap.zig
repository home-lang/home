const std = @import("std");

/// HashMap similar to Rust's HashMap<K, V>
pub fn HashMap(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();

        const Entry = struct {
            key: K,
            value: V,
            occupied: bool,
        };

        entries: []Entry,
        len: usize,
        capacity: usize,
        allocator: std.mem.Allocator,

        const INITIAL_CAPACITY = 16;
        const LOAD_FACTOR = 0.75;

        pub fn init(allocator: std.mem.Allocator) !Self {
            const entries = try allocator.alloc(Entry, INITIAL_CAPACITY);
            for (entries) |*entry| {
                entry.occupied = false;
            }

            return .{
                .entries = entries,
                .len = 0,
                .capacity = INITIAL_CAPACITY,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.entries);
        }

        /// Insert or update a key-value pair
        pub fn insert(self: *Self, key: K, value: V) !void {
            // Check load factor and resize if needed. Resize before probing so
            // that findSlot always has at least one empty slot available.
            const load = @as(f64, @floatFromInt(self.len + 1)) / @as(f64, @floatFromInt(self.capacity));
            if (load > LOAD_FACTOR) {
                try self.resize();
            }

            const index = self.findSlot(key);
            // If the slot is occupied by a different key the table is full —
            // resize and retry so we don't clobber an unrelated entry.
            if (self.entries[index].occupied and !self.keysEqual(self.entries[index].key, key)) {
                try self.resize();
                return self.insert(key, value);
            }
            if (!self.entries[index].occupied) {
                self.len += 1;
            }

            self.entries[index] = .{
                .key = key,
                .value = value,
                .occupied = true,
            };
        }

        /// Get value by key
        pub fn get(self: *Self, key: K) ?V {
            const index = self.findSlot(key);
            if (self.entries[index].occupied and self.keysEqual(self.entries[index].key, key)) {
                return self.entries[index].value;
            }
            return null;
        }

        /// Remove a key-value pair using backward-shift deletion so open-addressing
        /// linear-probing chains for colliding live keys remain intact.
        pub fn remove(self: *Self, key: K) ?V {
            const index = self.findSlot(key);
            if (!self.entries[index].occupied or !self.keysEqual(self.entries[index].key, key)) {
                return null;
            }
            const value = self.entries[index].value;
            self.entries[index].occupied = false;
            self.len -= 1;

            // Backward-shift subsequent entries in the same cluster whose home
            // bucket precedes or equals the newly vacated slot.
            var hole = index;
            var cur = (hole + 1) % self.capacity;
            while (self.entries[cur].occupied) {
                const home = self.hashKey(self.entries[cur].key) % self.capacity;
                const should_shift = if (hole <= cur)
                    (home <= hole or home > cur)
                else
                    (home <= hole and home > cur);
                if (should_shift) {
                    self.entries[hole] = self.entries[cur];
                    self.entries[cur].occupied = false;
                    hole = cur;
                }
                cur = (cur + 1) % self.capacity;
            }
            return value;
        }

        /// Check if key exists
        pub fn contains(self: *Self, key: K) bool {
            const index = self.findSlot(key);
            return self.entries[index].occupied and self.keysEqual(self.entries[index].key, key);
        }

        /// Get the number of entries
        pub fn length(self: *Self) usize {
            return self.len;
        }

        /// Check if empty
        pub fn isEmpty(self: *Self) bool {
            return self.len == 0;
        }

        /// Clear all entries
        pub fn clear(self: *Self) void {
            for (self.entries) |*entry| {
                entry.occupied = false;
            }
            self.len = 0;
        }

        /// Iterate over key-value pairs
        pub fn iter(self: *Self) Iterator {
            return Iterator{
                .entries = self.entries,
                .index = 0,
            };
        }

        pub const Iterator = struct {
            entries: []Entry,
            index: usize,

            pub fn next(it: *Iterator) ?struct { key: K, value: V } {
                while (it.index < it.entries.len) {
                    const entry = it.entries[it.index];
                    it.index += 1;
                    if (entry.occupied) {
                        return .{ .key = entry.key, .value = entry.value };
                    }
                }
                return null;
            }
        };

        fn findSlot(self: *Self, key: K) usize {
            const hash = self.hashKey(key);
            var index = hash % self.capacity;
            var probe: usize = 0;

            while (probe < self.capacity) : (probe += 1) {
                if (!self.entries[index].occupied or self.keysEqual(self.entries[index].key, key)) {
                    return index;
                }
                index = (index + 1) % self.capacity;
            }

            return index;
        }

        fn hashKey(self: *Self, key: K) usize {
            _ = self;
            return switch (@typeInfo(K)) {
                .int => blk: {
                    const U = std.meta.Int(.unsigned, @bitSizeOf(K));
                    const u: U = @bitCast(key);
                    if (@bitSizeOf(U) > @bitSizeOf(usize)) {
                        break :blk @as(usize, @truncate(u));
                    }
                    break :blk @as(usize, u);
                },
                .pointer => |ptr_info| {
                    if (ptr_info.size == .slice and ptr_info.child == u8) {
                        return @truncate(std.hash.Wyhash.hash(0, key));
                    }
                    return @intFromPtr(key);
                },
                else => blk: {
                    var hasher = std.hash.Wyhash.init(0);
                    std.hash.autoHashStrat(&hasher, key, .Shallow);
                    break :blk @truncate(hasher.final());
                },
            };
        }

        fn keysEqual(self: *Self, a: K, b: K) bool {
            _ = self;
            return switch (@typeInfo(K)) {
                .int, .float, .bool => a == b,
                .pointer => |ptr_info| {
                    if (ptr_info.size == .slice and ptr_info.child == u8) {
                        return std.mem.eql(u8, a, b);
                    }
                    return a == b;
                },
                else => std.meta.eql(a, b),
            };
        }

        fn resize(self: *Self) !void {
            const new_capacity = std.math.mul(usize, self.capacity, 2) catch return error.OutOfMemory;
            const new_entries = try self.allocator.alloc(Entry, new_capacity);
            errdefer self.allocator.free(new_entries);

            for (new_entries) |*entry| {
                entry.occupied = false;
            }

            // Rehash all existing entries into `new_entries` before swapping so
            // OOM never leaves `self` in a corrupted state.
            var new_len: usize = 0;
            for (self.entries[0..self.capacity]) |entry| {
                if (entry.occupied) {
                    const hash = self.hashKey(entry.key);
                    var index = hash % new_capacity;
                    while (new_entries[index].occupied) {
                        index = (index + 1) % new_capacity;
                    }
                    new_entries[index] = .{
                        .key = entry.key,
                        .value = entry.value,
                        .occupied = true,
                    };
                    new_len += 1;
                }
            }

            const old_entries = self.entries;
            self.entries = new_entries;
            self.capacity = new_capacity;
            self.len = new_len;
            self.allocator.free(old_entries);
        }
    };
}
