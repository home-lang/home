const std = @import("std");

/// Advanced collection data structures for the Home standard library

/// Persistent Vector (inspired by Clojure)
/// Provides efficient immutable operations
pub fn PersistentVector(comptime T: type) type {
    return struct {
        const Self = @This();
        const BRANCH_FACTOR = 32;
        const SHIFT = 5;

        allocator: std.mem.Allocator,
        root: ?*Node,
        tail: []T,
        len: usize,
        shift: u6,

        const Node = struct {
            ref_count: usize = 1,
            kind: union(enum) {
                Internal: [BRANCH_FACTOR]?*Node,
                Leaf: []T,
            },
        };

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{
                .allocator = allocator,
                .root = null,
                .tail = &[_]T{},
                .len = 0,
                .shift = SHIFT,
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.root) |root| {
                releaseNode(self.allocator, root);
            }
            if (self.tail.len > 0) {
                self.allocator.free(self.tail);
            }
        }

        fn retainNode(node: ?*Node) ?*Node {
            if (node) |n| n.ref_count += 1;
            return node;
        }

        fn releaseNode(allocator: std.mem.Allocator, node: *Node) void {
            std.debug.assert(node.ref_count > 0);
            node.ref_count -= 1;
            if (node.ref_count > 0) return;
            switch (node.kind) {
                .Internal => |children| {
                    for (children) |maybe_child| {
                        if (maybe_child) |child| releaseNode(allocator, child);
                    }
                },
                .Leaf => |vals| {
                    allocator.free(vals);
                },
            }
            allocator.destroy(node);
        }

        pub fn push(self: *Self, value: T) !Self {
            var new = Self{
                .allocator = self.allocator,
                .root = null,
                .tail = &[_]T{},
                .len = self.len + 1,
                .shift = self.shift,
            };

            if (self.tail.len < BRANCH_FACTOR) {
                // Tail has room — copy the tail and append the new element,
                // sharing the existing trie nodes via reference counting.
                const new_tail = try self.allocator.alloc(T, self.tail.len + 1);
                @memcpy(new_tail[0..self.tail.len], self.tail);
                new_tail[self.tail.len] = value;
                new.tail = new_tail;
                new.root = retainNode(self.root);
            } else {
                // Tail is full — store its elements in a real Leaf node and push into trie.
                const leaf_values = try self.allocator.dupe(T, self.tail);
                errdefer self.allocator.free(leaf_values);
                const leaf = try self.allocator.create(Node);
                errdefer self.allocator.destroy(leaf);
                leaf.* = .{ .ref_count = 1, .kind = .{ .Leaf = leaf_values } };

                const new_tail = try self.allocator.alloc(T, 1);
                errdefer self.allocator.free(new_tail);
                new_tail[0] = value;

                // Tree overflow check: when `(tail_idx >> SHIFT) >= (1 << shift)`, add a root level
                // (at `len == 1056`, `tail_idx == 1024`, `tail_idx >> 5 == 32 == 1 << 5`).
                const tail_idx = self.len - self.tail.len;
                if ((tail_idx >> SHIFT) >= (@as(usize, 1) << @intCast(self.shift))) {
                    const new_root = try self.allocator.create(Node);
                    errdefer self.allocator.destroy(new_root);
                    new_root.* = .{ .ref_count = 1, .kind = .{ .Internal = @splat(null) } };
                    new_root.kind.Internal[0] = retainNode(self.root);
                    errdefer if (new_root.kind.Internal[0]) |old| releaseNode(self.allocator, old);
                    new_root.kind.Internal[1] = try self.newPath(self.shift, leaf);
                    new.root = new_root;
                    new.shift = self.shift + SHIFT;
                } else {
                    new.root = try self.pushTail(self.shift, self.root, leaf, tail_idx);
                }

                new.tail = new_tail;
            }

            return new;
        }

        fn pushTail(self: *Self, level: u6, parent: ?*Node, tail_node: *Node, tail_idx: usize) !*Node {
            const new_node = try self.allocator.create(Node);
            errdefer self.allocator.destroy(new_node);

            if (parent) |p| {
                new_node.* = .{ .ref_count = 1, .kind = .{ .Internal = p.kind.Internal } };
                for (new_node.kind.Internal) |child| {
                    _ = retainNode(child);
                }
            } else {
                new_node.* = .{ .ref_count = 1, .kind = .{ .Internal = @splat(null) } };
            }
            errdefer {
                for (new_node.kind.Internal) |child| {
                    if (child) |c| releaseNode(self.allocator, c);
                }
            }

            const subidx = (tail_idx >> @intCast(level)) & (BRANCH_FACTOR - 1);
            const old_child = new_node.kind.Internal[subidx];
            if (level == SHIFT) {
                new_node.kind.Internal[subidx] = tail_node;
            } else {
                new_node.kind.Internal[subidx] = try self.pushTail(level - SHIFT, old_child, tail_node, tail_idx);
            }
            if (old_child) |oc| releaseNode(self.allocator, oc);
            return new_node;
        }

        fn newPath(self: *Self, level: u6, node: *Node) !*Node {
            if (level == 0) return node;
            const new_node = try self.allocator.create(Node);
            errdefer self.allocator.destroy(new_node);
            new_node.* = .{ .ref_count = 1, .kind = .{ .Internal = @splat(null) } };
            new_node.kind.Internal[0] = try self.newPath(level - SHIFT, node);
            return new_node;
        }

        pub fn get(self: *const Self, index: usize) ?T {
            if (index >= self.len) return null;
            const tail_offset = self.len - self.tail.len;
            if (index >= tail_offset) {
                return self.tail[index - tail_offset];
            }
            var node = self.root orelse return null;
            var level = self.shift;
            while (level > 0) : (level -= SHIFT) {
                const subidx = (index >> @intCast(level)) & (BRANCH_FACTOR - 1);
                node = switch (node.kind) {
                    .Internal => |children| children[subidx] orelse return null,
                    .Leaf => return null,
                };
            }
            return switch (node.kind) {
                .Leaf => |vals| blk: {
                    const leaf_idx = index & (BRANCH_FACTOR - 1);
                    break :blk if (leaf_idx < vals.len) vals[leaf_idx] else null;
                },
                .Internal => null,
            };
        }
    };
}

/// Bloom Filter for probabilistic set membership
pub fn BloomFilter(comptime max_items: usize) type {
    if (max_items == 0) @compileError("BloomFilter max_items must be > 0");
    return struct {
        const Self = @This();
        const BITS_PER_ITEM = 10;
        const SIZE = max_items * BITS_PER_ITEM;
        const NUM_HASHES = 7;

        bits: std.bit_set.DynamicBitSet,
        count: usize,

        pub fn init(allocator: std.mem.Allocator) !Self {
            return .{
                .bits = try std.bit_set.DynamicBitSet.initEmpty(allocator, SIZE),
                .count = 0,
            };
        }

        pub fn deinit(self: *Self) void {
            self.bits.deinit();
        }

        pub fn insert(self: *Self, item: []const u8) void {
            var i: usize = 0;
            while (i < NUM_HASHES) : (i += 1) {
                const hash = self.hashItem(item, i);
                self.bits.set(hash % SIZE);
            }
            self.count += 1;
        }

        pub fn contains(self: *Self, item: []const u8) bool {
            var i: usize = 0;
            while (i < NUM_HASHES) : (i += 1) {
                const hash = self.hashItem(item, i);
                if (!self.bits.isSet(hash % SIZE)) {
                    return false;
                }
            }
            return true;
        }

        fn hashItem(self: *Self, item: []const u8, seed: usize) u64 {
            _ = self;
            var hasher = std.hash.Wyhash.init(seed);
            hasher.update(item);
            return hasher.final();
        }

        pub fn estimatedFalsePositiveRate(self: *Self) f64 {
            const k = @as(f64, @floatFromInt(NUM_HASHES));
            const m = @as(f64, @floatFromInt(SIZE));
            const n = @as(f64, @floatFromInt(self.count));
            return std.math.pow(f64, 1.0 - std.math.exp(-k * n / m), k);
        }
    };
}

/// Skip List for O(log n) operations
pub fn SkipList(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();
        const MAX_LEVEL = 16;

        allocator: std.mem.Allocator,
        head: *Node,
        level: usize,
        len: usize,
        rng: std.Random.DefaultPrng,

        const Node = struct {
            key: K,
            value: V,
            forward: [MAX_LEVEL]?*Node,
        };

        pub fn init(allocator: std.mem.Allocator) !Self {
            const ts_bits: u64 = @truncate(@as(u96, @bitCast(std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .real).nanoseconds)));
            return initWithSeed(allocator, ts_bits ^ 0x9e3779b97f4a7c15);
        }

        pub fn initWithSeed(allocator: std.mem.Allocator, seed: u64) !Self {
            const head = try allocator.create(Node);
            head.* = .{
                .key = undefined,
                .value = undefined,
                .forward = @splat(null),
            };

            return .{
                .allocator = allocator,
                .head = head,
                .level = 0,
                .len = 0,
                .rng = std.Random.DefaultPrng.init(seed ^ @as(u64, @intFromPtr(head))),
            };
        }

        pub fn deinit(self: *Self) void {
            var current = self.head.forward[0];
            while (current) |node| {
                const next = node.forward[0];
                self.allocator.destroy(node);
                current = next;
            }
            self.allocator.destroy(self.head);
        }

        pub fn insert(self: *Self, key: K, value: V) !void {
            var update: [MAX_LEVEL]?*Node = @splat(null);
            var current = self.head;

            var i = self.level;
            while (i > 0) : (i -= 1) {
                while (current.forward[i - 1]) |next| {
                    if (std.math.order(next.key, key) == .lt) {
                        current = next;
                    } else {
                        break;
                    }
                }
                update[i - 1] = current;
            }

            // Update existing node in place if key is already present
            if (current.forward[0]) |existing| {
                if (std.math.order(existing.key, key) == .eq) {
                    existing.value = value;
                    return;
                }
            }

            const new_level = self.randomLevel();
            const new_node = try self.allocator.create(Node);
            new_node.* = .{
                .key = key,
                .value = value,
                .forward = @splat(null),
            };

            if (new_level > self.level) {
                var j = self.level;
                while (j < new_level) : (j += 1) {
                    update[j] = self.head;
                }
                self.level = new_level;
            }

            var k: usize = 0;
            while (k < new_level) : (k += 1) {
                if (update[k]) |prev| {
                    new_node.forward[k] = prev.forward[k];
                    prev.forward[k] = new_node;
                }
            }

            self.len += 1;
        }

        pub fn get(self: *Self, key: K) ?V {
            var current = self.head;

            var i = self.level;
            while (i > 0) : (i -= 1) {
                while (current.forward[i - 1]) |next| {
                    if (std.math.order(next.key, key) == .lt) {
                        current = next;
                    } else {
                        break;
                    }
                }
            }

            current = current.forward[0] orelse return null;

            if (std.math.order(current.key, key) == .eq) {
                return current.value;
            }

            return null;
        }

        fn randomLevel(self: *Self) usize {
            var level: usize = 1;
            while (self.rng.random().int(u32) & 1 == 0 and level < MAX_LEVEL) {
                level += 1;
            }
            return level;
        }
    };
}

/// Trie for efficient string operations
pub const Trie = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    root: *Node,
    count: usize,

    const Node = struct {
        children: std.AutoHashMap(u8, *Node),
        is_end: bool,
        value: ?*anyopaque,

        fn init(allocator: std.mem.Allocator) !*Node {
            const node = try allocator.create(Node);
            node.* = .{
                .children = std.AutoHashMap(u8, *Node).init(allocator),
                .is_end = false,
                .value = null,
            };
            return node;
        }

        fn deinit(self: *Node, allocator: std.mem.Allocator) void {
            // Iterative post-order teardown to prevent stack overflow on deep keys.
            var stack = std.ArrayList(*Node).init(allocator);
            defer stack.deinit();
            var it = self.children.valueIterator();
            while (it.next()) |child_ptr| {
                stack.append(child_ptr.*) catch {
                    // Fallback on OOM during teardown
                    child_ptr.*.deinit(allocator);
                    allocator.destroy(child_ptr.*);
                };
            }
            self.children.deinit();

            while (stack.pop()) |curr| {
                var cit = curr.children.valueIterator();
                while (cit.next()) |child_ptr| {
                    stack.append(child_ptr.*) catch {
                        child_ptr.*.deinit(allocator);
                        allocator.destroy(child_ptr.*);
                    };
                }
                curr.children.deinit();
                allocator.destroy(curr);
            }
        }
    };

    pub fn init(allocator: std.mem.Allocator) !Self {
        return .{
            .allocator = allocator,
            .root = try Node.init(allocator),
            .count = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        self.root.deinit(self.allocator);
        self.allocator.destroy(self.root);
    }

    pub fn insert(self: *Self, key: []const u8) !void {
        var current = self.root;

        for (key) |char| {
            const entry = try current.children.getOrPut(char);
            if (!entry.found_existing) {
                // If Node.init fails, back the entry out of the map —
                // otherwise we'd leave an undefined value_ptr that the
                // later traversal / deinit would dereference.
                entry.value_ptr.* = Node.init(self.allocator) catch |err| {
                    _ = current.children.remove(char);
                    return err;
                };
            }
            current = entry.value_ptr.*;
        }

        if (!current.is_end) {
            current.is_end = true;
            self.count += 1;
        }
    }

    pub fn contains(self: *Self, key: []const u8) bool {
        var current = self.root;

        for (key) |char| {
            if (current.children.get(char)) |next| {
                current = next;
            } else {
                return false;
            }
        }

        return current.is_end;
    }

    pub fn startsWith(self: *Self, prefix: []const u8) bool {
        var current = self.root;

        for (prefix) |char| {
            if (current.children.get(char)) |next| {
                current = next;
            } else {
                return false;
            }
        }

        return true;
    }

    pub fn findWithPrefix(self: *Self, prefix: []const u8, results: *std.ArrayList([]const u8)) !void {
        var current = self.root;

        for (prefix) |char| {
            if (current.children.get(char)) |next| {
                current = next;
            } else {
                return;
            }
        }

        try self.collectWords(current, prefix, results);
    }

    fn collectWords(self: *Self, root: *Node, prefix: []const u8, results: *std.ArrayList([]const u8)) !void {
        const Frame = struct {
            node: *Node,
            path: []u8,
        };
        var stack = std.ArrayList(Frame).init(self.allocator);
        defer {
            for (stack.items) |frame| self.allocator.free(frame.path);
            stack.deinit();
        }
        const initial_path = try self.allocator.dupe(u8, prefix);
        errdefer self.allocator.free(initial_path);
        try stack.append(.{ .node = root, .path = initial_path });

        while (stack.pop()) |frame| {
            defer self.allocator.free(frame.path);
            if (frame.node.is_end) {
                const word = try self.allocator.dupe(u8, frame.path);
                errdefer self.allocator.free(word);
                try results.append(word);
            }
            var it = frame.node.children.iterator();
            while (it.next()) |entry| {
                const child_path = try std.mem.concat(self.allocator, u8, &[_][]const u8{ frame.path, &[_]u8{entry.key_ptr.*} });
                errdefer self.allocator.free(child_path);
                try stack.append(.{ .node = entry.value_ptr.*, .path = child_path });
            }
        }
    }
};

/// Rope data structure for efficient string operations
pub const Rope = struct {
    const Self = @This();
    const SPLIT_LENGTH = 1000;
    const JOIN_LENGTH = 500;

    allocator: std.mem.Allocator,
    root: ?*Node,

    const Node = struct {
        ref_count: usize = 1,
        height: u32 = 0,
        kind: union(enum) {
            Leaf: []const u8,
            Branch: struct {
                left: *Node,
                right: *Node,
                weight: usize,
            },
        },
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .root = null,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.root) |root| {
            self.freeNode(root);
        }
    }

    fn retainNode(node: ?*Node) ?*Node {
        if (node) |n| n.ref_count += 1;
        return node;
    }

    fn freeNode(self: *Self, node: *Node) void {
        std.debug.assert(node.ref_count > 0);
        node.ref_count -= 1;
        if (node.ref_count > 0) return;
        switch (node.kind) {
            .Leaf => |data| self.allocator.free(data),
            .Branch => |branch| {
                self.freeNode(branch.left);
                self.freeNode(branch.right);
            },
        }
        self.allocator.destroy(node);
    }

    pub fn fromString(allocator: std.mem.Allocator, str: []const u8) !Self {
        var rope = Self.init(allocator);
        if (str.len > 0) {
            const leaf_data = try allocator.dupe(u8, str);
            errdefer allocator.free(leaf_data);
            const node = try allocator.create(Node);
            node.* = .{ .ref_count = 1, .kind = .{ .Leaf = leaf_data } };
            rope.root = node;
        }
        return rope;
    }

    pub fn length(self: *Self) usize {
        return if (self.root) |root| self.nodeLength(root) else 0;
    }

    fn nodeLength(self: *Self, node: *Node) usize {
        return switch (node.kind) {
            .Leaf => |data| data.len,
            .Branch => |branch| branch.weight + self.nodeLength(branch.right),
        };
    }

    pub fn concat(self: *Self, other: *Self) !Self {
        var new_rope = Self.init(self.allocator);
        const same_alloc = (self.allocator.ptr == other.allocator.ptr and self.allocator.vtable == other.allocator.vtable);

        if (self.root == null) {
            if (same_alloc) {
                new_rope.root = retainNode(other.root);
            } else if (other.root != null) {
                const flat = try other.toString();
                defer other.allocator.free(flat);
                return Self.fromString(self.allocator, flat);
            }
            return new_rope;
        }
        if (other.root == null) {
            new_rope.root = retainNode(self.root);
            return new_rope;
        }

        const self_len = self.length();
        const other_len = other.length();
        const total_len = std.math.add(usize, self_len, other_len) catch return error.OutOfMemory;

        // If allocators differ or total length is small, flatten into a single owned leaf
        // so `new_rope.deinit()` never frees nodes allocated by `other.allocator`.
        if (!same_alloc or total_len <= JOIN_LENGTH) {
            var buffer = std.ArrayList(u8).init(self.allocator);
            errdefer buffer.deinit();
            try self.appendToBuffer(self.root.?, &buffer);
            try other.appendToBuffer(other.root.?, &buffer);
            const leaf_data = try buffer.toOwnedSlice();
            errdefer self.allocator.free(leaf_data);
            const leaf = try self.allocator.create(Node);
            leaf.* = .{ .ref_count = 1, .height = 0, .kind = .{ .Leaf = leaf_data } };
            new_rope.root = leaf;
            return new_rope;
        }

        const left_n = retainNode(self.root).?;
        const right_n = retainNode(other.root).?;
        const branch_node = try self.allocator.create(Node);
        branch_node.* = .{
            .ref_count = 1,
            .height = 1 + @max(left_n.height, right_n.height),
            .kind = .{
                .Branch = .{
                    .left = left_n,
                    .right = right_n,
                    .weight = self_len,
                },
            },
        };

        new_rope.root = branch_node;
        errdefer if (new_rope.root) |r| {
            new_rope.freeNode(r);
            new_rope.root = null;
        };

        // Rebalance if the tree is significantly unbalanced.
        // Release `new_rope`'s reference (caller handles keep their own ref_counts!)
        // and free `flat` once the balanced tree is constructed.
        const depth = new_rope.treeDepth(new_rope.root.?);
        const max_depth: usize = if (total_len <= SPLIT_LENGTH) 1 else @as(usize, @intFromFloat(@log2(@as(f64, @floatFromInt(total_len / SPLIT_LENGTH + 1))))) + 3;
        if (depth > max_depth) {
            const flat = try new_rope.toString();
            defer self.allocator.free(flat);
            const balanced = try new_rope.buildBalanced(flat, 0, flat.len);
            new_rope.freeNode(new_rope.root.?);
            new_rope.root = balanced;
        }

        return new_rope;
    }

    fn treeDepth(self: *Self, node: *Node) usize {
        _ = self;
        return node.height;
    }

    fn buildBalanced(self: *Self, text: []const u8, start: usize, end: usize) !*Node {
        const len = end - start;
        if (len <= SPLIT_LENGTH) {
            // Dupe first so a failed alloc doesn't leave `leaf` dangling.
            const leaf_data = try self.allocator.dupe(u8, text[start..end]);
            errdefer self.allocator.free(leaf_data);
            const leaf = try self.allocator.create(Node);
            leaf.* = .{ .ref_count = 1, .kind = .{ .Leaf = leaf_data } };
            return leaf;
        }
        const mid = start + len / 2;
        const left = try self.buildBalanced(text, start, mid);
        // Free the sub-tree we just built if the right half or the branch
        // node allocation fails.
        errdefer self.freeNode(left);
        const right = try self.buildBalanced(text, mid, end);
        errdefer self.freeNode(right);
        const branch = try self.allocator.create(Node);
        branch.* = .{
            .ref_count = 1,
            .height = 1 + @max(left.height, right.height),
            .kind = .{
                .Branch = .{
                    .left = left,
                    .right = right,
                    .weight = mid - start,
                },
            },
        };
        return branch;
    }

    pub fn toString(self: *Self) ![]const u8 {
        if (self.root == null) {
            return try self.allocator.alloc(u8, 0);
        }

        var buffer = std.ArrayList(u8).init(self.allocator);
        errdefer buffer.deinit();
        try self.appendToBuffer(self.root.?, &buffer);
        return buffer.toOwnedSlice();
    }

    fn appendToBuffer(self: *Self, node: *Node, buffer: *std.ArrayList(u8)) !void {
        switch (node.kind) {
            .Leaf => |data| try buffer.appendSlice(data),
            .Branch => |branch| {
                try self.appendToBuffer(branch.left, buffer);
                try self.appendToBuffer(branch.right, buffer);
            },
        }
    }
};

/// Circular Buffer
pub fn CircularBuffer(comptime T: type) type {
    return struct {
        const Self = @This();

        buffer: []T,
        read_pos: usize,
        write_pos: usize,
        full: bool,
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, capacity: usize) !Self {
            if (capacity == 0) return error.InvalidCapacity;
            return .{
                .buffer = try allocator.alloc(T, capacity),
                .read_pos = 0,
                .write_pos = 0,
                .full = false,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.buffer);
        }

        pub fn push(self: *Self, item: T) !void {
            self.buffer[self.write_pos] = item;
            self.write_pos = (self.write_pos + 1) % self.buffer.len;

            if (self.full) {
                self.read_pos = (self.read_pos + 1) % self.buffer.len;
            }

            self.full = self.write_pos == self.read_pos;
        }

        pub fn pop(self: *Self) ?T {
            if (self.isEmpty()) return null;

            const item = self.buffer[self.read_pos];
            self.read_pos = (self.read_pos + 1) % self.buffer.len;
            self.full = false;

            return item;
        }

        pub fn isEmpty(self: *Self) bool {
            return !self.full and self.read_pos == self.write_pos;
        }

        pub fn isFull(self: *Self) bool {
            return self.full;
        }

        pub fn len(self: *Self) usize {
            if (self.full) return self.buffer.len;
            if (self.write_pos >= self.read_pos) {
                return self.write_pos - self.read_pos;
            }
            return self.buffer.len - self.read_pos + self.write_pos;
        }
    };
}
