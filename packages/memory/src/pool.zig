// Home Programming Language - Pool Allocator
// Fixed-size block allocator for objects

const std = @import("std");
const AllocatorError = @import("memory_types.zig").AllocatorError;
const MemStats = @import("memory_types.zig").MemStats;

pub const Pool = struct {
    block_size: usize,
    block_count: usize,
    free_list: ?*FreeNode,
    buffer: []align(@alignOf(FreeNode)) u8,
    occupied_bits: []u64,
    stats: MemStats,
    parent_allocator: std.mem.Allocator,

    const FreeNode = struct {
        next: ?*FreeNode,
    };

    pub fn init(parent: std.mem.Allocator, block_size: usize, block_count: usize) AllocatorError!Pool {
        const alignment = @alignOf(FreeNode);
        const min_block_size = @max(block_size, @sizeOf(FreeNode));
        const padded_size = std.math.add(usize, min_block_size, alignment - 1) catch return AllocatorError.OutOfMemory;
        const actual_block_size = padded_size & ~@as(usize, alignment - 1);
        const buffer_size = std.math.mul(usize, actual_block_size, block_count) catch return AllocatorError.OutOfMemory;
        const buffer = parent.alignedAlloc(u8, .fromByteUnits(alignment), buffer_size) catch return AllocatorError.OutOfMemory;
        errdefer parent.free(buffer);

        const bit_words = (block_count + 63) / 64;
        const occupied_bits = parent.alloc(u64, bit_words) catch return AllocatorError.OutOfMemory;
        @memset(occupied_bits, 0);

        var pool = Pool{
            .block_size = actual_block_size,
            .block_count = block_count,
            .free_list = null,
            .buffer = buffer,
            .occupied_bits = occupied_bits,
            .stats = MemStats.init(),
            .parent_allocator = parent,
        };

        // Initialize free list
        var i: usize = 0;
        while (i < block_count) : (i += 1) {
            const block_ptr = @as(*FreeNode, @ptrCast(@alignCast(buffer.ptr + (i * actual_block_size))));
            block_ptr.next = pool.free_list;
            pool.free_list = block_ptr;
        }

        return pool;
    }

    pub fn deinit(self: *Pool) void {
        self.parent_allocator.free(self.occupied_bits);
        self.parent_allocator.free(self.buffer);
    }

    pub fn allocator(self: *Pool) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .free = free,
                .remap = std.mem.Allocator.noRemap,
            },
        };
    }

    fn blockIndex(self: *const Pool, ptr: [*]u8) ?usize {
        if (self.block_count == 0) return null;
        const start = @intFromPtr(self.buffer.ptr);
        const end = start + self.buffer.len;
        const addr = @intFromPtr(ptr);
        if (addr < start or addr >= end) return null;
        const offset = addr - start;
        if (offset % self.block_size != 0) return null;
        const idx = offset / self.block_size;
        if (idx >= self.block_count) return null;
        return idx;
    }

    fn alloc(ctx: *anyopaque, len: usize, ptr_align: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Pool = @ptrCast(@alignCast(ctx));
        _ = ret_addr;

        if (len > self.block_size or ptr_align.toByteUnits() > @alignOf(FreeNode)) {
            return null; // Block too large
        }

        const node = self.free_list orelse return null; // Pool exhausted
        self.free_list = node.next;
        const ptr: [*]u8 = @ptrCast(node);
        if (self.blockIndex(ptr)) |idx| {
            self.occupied_bits[idx / 64] |= (@as(u64, 1) << @intCast(idx % 64));
        }
        self.stats.recordAlloc(self.block_size);

        return ptr;
    }

    fn resize(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Pool = @ptrCast(@alignCast(ctx));
        _ = buf;
        _ = buf_align;
        _ = ret_addr;
        return new_len <= self.block_size;
    }

    fn free(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, ret_addr: usize) void {
        const self: *Pool = @ptrCast(@alignCast(ctx));
        _ = buf_align;
        _ = ret_addr;

        const idx = self.blockIndex(buf.ptr) orelse return;
        const mask = @as(u64, 1) << @intCast(idx % 64);
        // Guard against double-free creating a cycle in `free_list`.
        if ((self.occupied_bits[idx / 64] & mask) == 0) return;
        self.occupied_bits[idx / 64] &= ~mask;

        const node: *FreeNode = @ptrCast(@alignCast(buf.ptr));
        node.next = self.free_list;
        self.free_list = node;
        self.stats.recordFree(self.block_size);
    }

    pub fn getStats(self: *const Pool) MemStats {
        return self.stats;
    }
};

test "pool allocator" {
    const testing = std.testing;

    var pool = try Pool.init(testing.allocator, 64, 10);
    defer pool.deinit();

    const allocator = pool.allocator();

    // Allocate blocks
    const block1 = try allocator.alloc(u8, 32);
    const block2 = try allocator.alloc(u8, 64);
    try testing.expectEqual(@as(usize, 32), block1.len);
    try testing.expectEqual(@as(usize, 64), block2.len);

    // Free and reuse
    allocator.free(block1);
    const block3 = try allocator.alloc(u8, 16);
    try testing.expectEqual(@as(usize, 16), block3.len);
}

test "pool rounds odd blocks to free-list node alignment" {
    var pool = try Pool.init(std.testing.allocator, 9, 3);
    defer pool.deinit();
    const a = pool.allocator();
    const one = try a.alloc(u8, 9);
    const two = try a.alloc(u8, 9);
    const three = try a.alloc(u8, 9);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(one.ptr) % @alignOf(usize));
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(two.ptr) % @alignOf(usize));
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(three.ptr) % @alignOf(usize));
    a.free(two);
    const reused = try a.alloc(u8, 9);
    try std.testing.expectEqual(two.ptr, reused.ptr);
}

test "pool refuses alignment beyond its backing allocation" {
    var pool = try Pool.init(std.testing.allocator, 64, 2);
    defer pool.deinit();
    try std.testing.expectError(error.OutOfMemory, pool.allocator().alignedAlloc(u8, .@"64", 1));
}

test "pool checks stride rounding and total size overflow" {
    try std.testing.expectError(error.OutOfMemory, Pool.init(std.testing.allocator, std.math.maxInt(usize), 1));
    try std.testing.expectError(error.OutOfMemory, Pool.init(std.testing.allocator, 16, std.math.maxInt(usize)));
    var empty = try Pool.init(std.testing.allocator, 9, 0);
    defer empty.deinit();
    try std.testing.expectError(error.OutOfMemory, empty.allocator().alloc(u8, 1));
}
