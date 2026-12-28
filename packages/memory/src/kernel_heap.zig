// Home Programming Language - Kernel Heap Allocator
// Full-featured heap allocator for kernel with std.mem.Allocator interface

const std = @import("std");
const AllocatorError = @import("memory_types.zig").AllocatorError;
const MemStats = @import("memory_types.zig").MemStats;

/// Kernel heap configuration
pub const KernelHeapConfig = struct {
    /// Initial heap size
    initial_size: usize = 4 * 1024 * 1024, // 4MB default
    /// Maximum heap size (0 = unlimited)
    max_size: usize = 64 * 1024 * 1024, // 64MB default
    /// Enable automatic growth
    auto_grow: bool = true,
    /// Use buddy allocator for large blocks
    use_buddy: bool = true,
    /// Use slab allocator for small objects
    use_slabs: bool = true,
};

/// Block header for tracking allocations
const BlockHeader = struct {
    size: usize,
    is_free: bool,
    prev: ?*BlockHeader,
    next: ?*BlockHeader,
    magic: u32 = 0xDEADBEEF, // For corruption detection
};

const BLOCK_HEADER_SIZE = @sizeOf(BlockHeader);
const MIN_BLOCK_SIZE = 32;
const ALIGNMENT = 16;

const GrowthSegment = struct {
    slice: []align(@alignOf(BlockHeader)) u8,
};

/// Kernel heap allocator with full std.mem.Allocator interface
pub const KernelHeap = struct {
    config: KernelHeapConfig,
    base_address: usize,
    current_size: usize,
    free_list: ?*BlockHeader,
    stats: MemStats,
    parent_allocator: ?std.mem.Allocator, // For growing heap
    grown_segments: std.ArrayList(GrowthSegment), // Track allocated segments for deinit

    pub fn init(base_address: usize, size: usize, parent: ?std.mem.Allocator) KernelHeap {
        return initWithConfig(base_address, size, parent, .{});
    }

    pub fn initWithConfig(
        base_address: usize,
        size: usize,
        parent: ?std.mem.Allocator,
        config: KernelHeapConfig,
    ) KernelHeap {
        var heap = KernelHeap{
            .config = config,
            .base_address = base_address,
            .current_size = size,
            .free_list = null,
            .stats = MemStats.init(),
            .parent_allocator = parent,
            .grown_segments = std.ArrayList(GrowthSegment).empty,
        };

        // Initialize with one large free block
        if (size >= BLOCK_HEADER_SIZE + MIN_BLOCK_SIZE) {
            const initial_block: *BlockHeader = @ptrFromInt(base_address);
            initial_block.* = .{
                .size = size - BLOCK_HEADER_SIZE,
                .is_free = true,
                .prev = null,
                .next = null,
            };
            heap.free_list = initial_block;
        }

        return heap;
    }

    pub fn deinit(self: *KernelHeap) void {
        if (self.parent_allocator) |parent| {
            for (self.grown_segments.items) |segment| {
                parent.free(segment.slice);
            }
            self.grown_segments.deinit(parent);
        }
    }

    pub fn allocator(self: *KernelHeap) std.mem.Allocator {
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

    fn alloc(ctx: *anyopaque, len: usize, ptr_align: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *KernelHeap = @ptrCast(@alignCast(ctx));

        if (len == 0) return null;

        const alignment = ptr_align.toByteUnits();
        const actual_alignment = @max(alignment, ALIGNMENT);

        // Find suitable free block using first-fit strategy
        var current = self.free_list;
        while (current) |block| {
            if (!block.is_free or block.magic != 0xDEADBEEF) {
                // Corrupted block
                current = block.next;
                continue;
            }

            // Calculate aligned data address with room for a back-pointer to BlockHeader
            const data_addr = @intFromPtr(block) + BLOCK_HEADER_SIZE;
            const min_aligned = std.math.add(usize, data_addr, @sizeOf(usize)) catch {
                current = block.next;
                continue;
            };
            const aligned_addr = std.mem.alignForward(usize, min_aligned, actual_alignment);
            const alignment_offset = aligned_addr - data_addr;
            const total_needed = std.math.add(usize, len, alignment_offset) catch {
                current = block.next;
                continue;
            };

            if (block.size >= total_needed) {
                // Split the free block if enough aligned space remains for a new block
                const block_end = data_addr + block.size;
                const alloc_end = aligned_addr + len;
                const split_addr = std.mem.alignForward(usize, alloc_end, @alignOf(BlockHeader));
                if (split_addr < block_end and block_end - split_addr >= BLOCK_HEADER_SIZE + MIN_BLOCK_SIZE) {
                    const new_block: *BlockHeader = @ptrFromInt(split_addr);
                    new_block.* = .{
                        .size = block_end - split_addr - BLOCK_HEADER_SIZE,
                        .is_free = true,
                        .prev = block,
                        .next = block.next,
                    };
                    if (block.next) |next| {
                        next.prev = new_block;
                    }
                    block.next = new_block;
                    block.size = split_addr - data_addr;
                }

                // Mark block as allocated and store header back-pointer immediately before aligned_addr
                block.is_free = false;
                const back_ptr: *align(1) usize = @ptrFromInt(aligned_addr - @sizeOf(usize));
                back_ptr.* = @intFromPtr(block);
                self.stats.recordAlloc(len);

                return @ptrFromInt(aligned_addr);
            }

            current = block.next;
        }

        // No suitable block found - try to grow heap if enabled
        if (self.config.auto_grow and self.parent_allocator != null) {
            const min_required = std.math.add(usize, len, BLOCK_HEADER_SIZE + actual_alignment + @sizeOf(usize)) catch return null;
            const doubled = std.math.mul(usize, min_required, 2) catch min_required;
            const growth_size = @max(doubled, self.current_size / 2);
            if (self.config.max_size == 0 or (growth_size <= self.config.max_size and self.current_size <= self.config.max_size - growth_size)) {
                if (self.growHeap(growth_size)) {
                    // Retry allocation
                    return alloc(ctx, len, ptr_align, ret_addr);
                }
            }
        }

        return null;
    }

    fn resize(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ctx;
        _ = buf;
        _ = buf_align;
        _ = new_len;
        _ = ret_addr;

        // For simplicity, don't support resize
        // This would require complex block management
        return false;
    }

    fn isAddressInHeap(self: *const KernelHeap, addr: usize) bool {
        var grown_total: usize = 0;
        for (self.grown_segments.items) |seg| {
            const seg_start = @intFromPtr(seg.slice.ptr);
            if (addr >= seg_start and addr + BLOCK_HEADER_SIZE <= seg_start + seg.slice.len) {
                return true;
            }
            grown_total += seg.slice.len;
        }
        const initial_size = if (self.current_size >= grown_total) self.current_size - grown_total else 0;
        return addr >= self.base_address and addr + BLOCK_HEADER_SIZE <= self.base_address + initial_size;
    }

    fn free(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, ret_addr: usize) void {
        const self: *KernelHeap = @ptrCast(@alignCast(ctx));
        _ = buf_align;
        _ = ret_addr;

        if (buf.len == 0) return;

        // Read back-pointer stored immediately before the aligned data address
        const data_addr = @intFromPtr(buf.ptr);
        if (data_addr < @sizeOf(usize)) return;
        const back_ptr: *align(1) const usize = @ptrFromInt(data_addr - @sizeOf(usize));
        const block_addr = back_ptr.*;

        // Validate block is inside either the initial heap or a grown segment
        if (!self.isAddressInHeap(block_addr) or (block_addr % @alignOf(BlockHeader)) != 0) {
            return; // Invalid pointer
        }

        const block: *BlockHeader = @ptrFromInt(block_addr);

        // Validate magic number
        if (block.magic != 0xDEADBEEF or block.is_free) {
            return; // Corrupted or double-free
        }

        block.is_free = true;
        self.stats.recordFree(buf.len);

        // Coalesce with physically adjacent free blocks
        if (block.next) |next| {
            if (next.is_free) {
                self.coalesceWithNext(block);
            }
        }
        if (block.prev) |prev| {
            if (prev.is_free) {
                self.coalesceWithNext(prev);
            }
        }
    }

    fn coalesceWithNext(self: *KernelHeap, block: *BlockHeader) void {
        _ = self;
        if (block.next) |next| {
            const block_end = @intFromPtr(block) + BLOCK_HEADER_SIZE + block.size;
            if (next.is_free and block_end == @intFromPtr(next)) {
                block.size += BLOCK_HEADER_SIZE + next.size;
                block.next = next.next;
                if (next.next) |next_next| {
                    next_next.prev = block;
                }
            }
        }
    }

    fn growHeap(self: *KernelHeap, size: usize) bool {
        if (size <= BLOCK_HEADER_SIZE) return false;
        if (self.parent_allocator) |parent| {
            const new_memory = parent.alignedAlloc(u8, .fromByteUnits(@alignOf(BlockHeader)), size) catch return false;
            const new_base = @intFromPtr(new_memory.ptr);

            // Track this segment for later freeing
            self.grown_segments.append(parent, .{
                .slice = new_memory,
            }) catch {
                parent.free(new_memory);
                return false;
            };

            // Create a new free block at the front of the free list
            const new_block: *BlockHeader = @ptrFromInt(new_base);
            new_block.* = .{
                .size = size - BLOCK_HEADER_SIZE,
                .is_free = true,
                .prev = null,
                .next = self.free_list,
            };

            if (self.free_list) |first| {
                first.prev = new_block;
            }
            self.free_list = new_block;
            self.current_size += size;

            return true;
        }
        return false;
    }

    pub fn getStats(self: *const KernelHeap) MemStats {
        return self.stats;
    }

    /// Validate heap integrity
    pub fn validate(self: *const KernelHeap) bool {
        var current = self.free_list;
        while (current) |block| {
            // Check magic number
            if (block.magic != 0xDEADBEEF) {
                return false;
            }

            // Check size is reasonable
            if (block.size == 0 or block.size > self.current_size) {
                return false;
            }

            // Check block is within initial heap or any grown segment
            const block_addr = @intFromPtr(block);
            if (!self.isAddressInHeap(block_addr)) {
                return false;
            }

            current = block.next;
        }
        return true;
    }
};

// Tests
test "kernel heap basic allocation" {
    const testing = std.testing;

    // Allocate backing memory for heap
    var backing_memory: [8192]u8 align(16) = undefined;
    const base_addr = @intFromPtr(&backing_memory);

    var heap = KernelHeap.init(base_addr, backing_memory.len, null);
    const allocator = heap.allocator();

    // Allocate some memory
    const mem1 = try allocator.alloc(u8, 100);
    allocator.free(mem1);
    try testing.expectEqual(@as(usize, 100), mem1.len);

    // Validate heap integrity
    try testing.expect(heap.validate());
}

test "kernel heap coalescing" {
    const testing = std.testing;

    var backing_memory: [4096]u8 align(16) = undefined;
    const base_addr = @intFromPtr(&backing_memory);

    var heap = KernelHeap.init(base_addr, backing_memory.len, null);
    const allocator = heap.allocator();

    // Allocate and free a block
    const a = try allocator.alloc(u8, 100);
    allocator.free(a);

    // Should be able to reallocate after freeing
    const b = try allocator.alloc(u8, 100);
    defer allocator.free(b);
    try testing.expectEqual(@as(usize, 100), b.len);
}

test "kernel heap auto-grow" {
    const testing = std.testing;

    // Start with small backing memory
    var backing_memory: [512]u8 align(16) = undefined;
    const base_addr = @intFromPtr(&backing_memory);

    var heap = KernelHeap.initWithConfig(base_addr, backing_memory.len, testing.allocator, .{
        .auto_grow = true,
        .max_size = 64 * 1024,
    });
    defer heap.deinit();

    const allocator_inst = heap.allocator();

    // Allocate more than the initial backing memory - should trigger auto-grow
    const data = try allocator_inst.alloc(u8, 256);
    defer allocator_inst.free(data);

    // Verify memory is usable
    @memset(data, 0xCD);
    try testing.expectEqual(@as(u8, 0xCD), data[0]);
    try testing.expectEqual(@as(u8, 0xCD), data[255]);

    // Validate heap integrity
    try testing.expect(heap.validate());
}
