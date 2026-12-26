// Home Programming Language - Shared Heap Allocator
// Unified heap that can be shared between user and kernel space

const std = @import("std");
const AllocatorError = @import("memory_types.zig").AllocatorError;
const MemStats = @import("memory_types.zig").MemStats;

/// Shared heap configuration
pub const SharedHeapConfig = struct {
    /// Initial heap size
    initial_size: usize = 1024 * 1024, // 1MB default
    /// Maximum heap size (0 = unlimited)
    max_size: usize = 0,
    /// Enable automatic growth
    auto_grow: bool = true,
    /// Growth factor when expanding
    growth_factor: f64 = 2.0,
    /// Minimum growth size
    min_growth: usize = 4096,
};

/// Memory region type
pub const RegionType = enum {
    user,
    kernel,
    shared,
};

/// Memory region descriptor
pub const MemoryRegion = struct {
    start: usize,
    size: usize,
    region_type: RegionType,
    readable: bool,
    writable: bool,
    executable: bool,

    pub fn contains(self: MemoryRegion, addr: usize) bool {
        return addr >= self.start and addr < self.start + self.size;
    }

    pub fn overlaps(self: MemoryRegion, other: MemoryRegion) bool {
        return self.start < other.start + other.size and
            other.start < self.start + self.size;
    }
};

/// Shared heap allocator that works in both user and kernel space
pub const SharedHeap = struct {
    config: SharedHeapConfig,
    regions: std.ArrayList(MemoryRegion),
    stats: MemStats,
    parent_allocator: std.mem.Allocator,
    free_list: ?*FreeBlock,
    total_allocated: usize,
    /// Track dynamically allocated regions for proper cleanup
    allocated_regions: std.ArrayList([]align(@alignOf(FreeBlock)) u8),

    const FreeBlock = struct {
        size: usize,
        next: ?*FreeBlock,
    };

    const BLOCK_HEADER_SIZE = @sizeOf(usize); // Store block size before data

    pub fn init(parent: std.mem.Allocator, config: SharedHeapConfig) AllocatorError!SharedHeap {
        return .{
            .config = config,
            .regions = std.ArrayList(MemoryRegion).empty,
            .stats = MemStats.init(),
            .parent_allocator = parent,
            .free_list = null,
            .total_allocated = 0,
            .allocated_regions = std.ArrayList([]align(@alignOf(FreeBlock)) u8).empty,
        };
    }

    pub fn deinit(self: *SharedHeap) void {
        // Free all dynamically allocated regions with matching FreeBlock alignment
        for (self.allocated_regions.items) |slice| {
            self.parent_allocator.free(slice);
        }
        self.allocated_regions.deinit(self.parent_allocator);
        self.regions.deinit(self.parent_allocator);
    }

    /// Register a memory region (user, kernel, or shared)
    pub fn registerRegion(self: *SharedHeap, region: MemoryRegion) !void {
        // Validate region bounds and alignment before mutating state
        const region_end = std.math.add(usize, region.start, region.size) catch return AllocatorError.OutOfMemory;
        var aligned_start: usize = region.start;
        var usable_size: usize = region.size;
        if (region.writable) {
            aligned_start = std.mem.alignForward(usize, region.start, @alignOf(FreeBlock));
            if (aligned_start >= region_end or region_end - aligned_start < @sizeOf(FreeBlock)) {
                return AllocatorError.OutOfMemory;
            }
            usable_size = region_end - aligned_start;
        }

        // Check for overlaps with existing regions
        for (self.regions.items) |existing| {
            if (existing.overlaps(region)) {
                return AllocatorError.OutOfMemory;
            }
        }

        try self.regions.append(self.parent_allocator, region);

        // Add region to free list if it's allocatable
        if (region.writable) {
            const block: *FreeBlock = @ptrFromInt(aligned_start);
            block.size = usable_size;
            block.next = self.free_list;
            self.free_list = block;
        }
    }

    /// Check if address is accessible from given context
    pub fn isAccessible(self: *SharedHeap, addr: usize, region_type: RegionType) bool {
        for (self.regions.items) |region| {
            if (region.contains(addr)) {
                return switch (region_type) {
                    .kernel => true, // Kernel can access everything
                    .user => region.region_type == .user or region.region_type == .shared,
                    .shared => region.region_type == .shared,
                };
            }
        }
        return false;
    }

    pub fn allocator(self: *SharedHeap) std.mem.Allocator {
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
        const self: *SharedHeap = @ptrCast(@alignCast(ctx));
        _ = ret_addr;

        if (len == 0) return null;

        const alignment = @max(ptr_align.toByteUnits(), @alignOf(FreeBlock));
        const min_payload = if (@sizeOf(FreeBlock) > BLOCK_HEADER_SIZE) @sizeOf(FreeBlock) - BLOCK_HEADER_SIZE else 0;
        const alloc_len = @max(len, min_payload);
        const total_size = std.math.add(usize, alloc_len, BLOCK_HEADER_SIZE) catch return null;

        // Try up to 2 passes: initial free-list search, then at most one heap growth
        // (eliminating unbounded recursive retry on large alignments).
        var attempt: u8 = 0;
        while (attempt < 2) : (attempt += 1) {
            var current = &self.free_list;
            while (current.*) |block| {
                const block_addr = @intFromPtr(block);
                const min_data = std.math.add(usize, block_addr, BLOCK_HEADER_SIZE) catch {
                    current = &block.next;
                    continue;
                };
                const aligned_addr = std.mem.alignForward(usize, min_data, alignment);
                const aligned_size = std.math.add(usize, aligned_addr - block_addr, alloc_len) catch {
                    current = &block.next;
                    continue;
                };

                if (block.size >= aligned_size) {
                    // Remove from free list
                    current.* = block.next;

                    // Split block only if the aligned remainder can hold a FreeBlock
                    const split_addr = std.mem.alignForward(usize, block_addr + aligned_size, @alignOf(FreeBlock));
                    const block_end = block_addr + block.size;
                    var consumed_total = block.size;
                    if (split_addr < block_end and block_end - split_addr >= @sizeOf(FreeBlock)) {
                        const new_block: *FreeBlock = @ptrFromInt(split_addr);
                        new_block.size = block_end - split_addr;
                        new_block.next = self.free_list;
                        self.free_list = new_block;
                        consumed_total = split_addr - block_addr;
                    }

                    // Store actual reclaimable payload size from (aligned_addr - BLOCK_HEADER_SIZE)
                    const reclaimable_payload = (block_addr + consumed_total) - aligned_addr;
                    const size_ptr: *usize = @ptrFromInt(aligned_addr - BLOCK_HEADER_SIZE);
                    size_ptr.* = reclaimable_payload;

                    self.stats.recordAlloc(len);
                    self.total_allocated += reclaimable_payload + BLOCK_HEADER_SIZE;

                    return @ptrFromInt(aligned_addr);
                }

                current = &block.next;
            }

            // Only attempt growth once
            if (attempt > 0 or !self.config.auto_grow) break;

            // Include alignment padding so the newly grown region always satisfies `aligned_size`
            const padded_required = std.math.add(usize, total_size, alignment) catch return null;
            const gf = if (std.math.isNan(self.config.growth_factor) or !std.math.isFinite(self.config.growth_factor) or self.config.growth_factor < 1.0)
                1.0
            else
                self.config.growth_factor;
            const raw_scaled = @as(f64, @floatFromInt(padded_required)) * gf;
            const max_usize_f: f64 = @floatFromInt(std.math.maxInt(usize));
            const scaled: usize = if (!std.math.isFinite(raw_scaled) or raw_scaled >= max_usize_f)
                std.math.maxInt(usize)
            else
                @intFromFloat(raw_scaled);
            const growth_size = @max(self.config.min_growth, @max(padded_required, scaled));

            if (self.config.max_size > 0 and (growth_size > self.config.max_size or self.total_allocated > self.config.max_size - growth_size)) {
                return null;
            }

            // Allocate aligned region from parent so `*FreeBlock` cast is always properly aligned
            const new_memory = self.parent_allocator.alignedAlloc(u8, .fromByteUnits(@alignOf(FreeBlock)), growth_size) catch return null;
            const region = MemoryRegion{
                .start = @intFromPtr(new_memory.ptr),
                .size = growth_size,
                .region_type = .shared,
                .readable = true,
                .writable = true,
                .executable = false,
            };

            self.allocated_regions.append(self.parent_allocator, new_memory) catch {
                self.parent_allocator.free(new_memory);
                return null;
            };

            self.registerRegion(region) catch {
                _ = self.allocated_regions.pop();
                self.parent_allocator.free(new_memory);
                return null;
            };
        }

        return null;
    }

    fn resize(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SharedHeap = @ptrCast(@alignCast(ctx));
        _ = buf_align;
        _ = ret_addr;

        if (buf.len == 0) return new_len == 0;

        // Get current block size
        const size_ptr: *usize = @ptrFromInt(@intFromPtr(buf.ptr) - BLOCK_HEADER_SIZE);
        const old_size = size_ptr.*;

        if (new_len <= old_size) {
            if (new_len > buf.len) {
                self.stats.recordAlloc(new_len - buf.len);
            } else if (new_len < buf.len) {
                self.stats.recordFree(buf.len - new_len);
            }
            return true;
        }

        return false;
    }

    fn free(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, ret_addr: usize) void {
        const self: *SharedHeap = @ptrCast(@alignCast(ctx));
        _ = buf_align;
        _ = ret_addr;

        if (buf.len == 0) return;

        // Get block size (guaranteed >= @sizeOf(FreeBlock) - BLOCK_HEADER_SIZE)
        const header_addr = @intFromPtr(buf.ptr) - BLOCK_HEADER_SIZE;
        const size_ptr: *usize = @ptrFromInt(header_addr);
        const size = size_ptr.*;

        // Add to free list
        const block: *FreeBlock = @ptrFromInt(header_addr);
        block.size = size + BLOCK_HEADER_SIZE;
        block.next = self.free_list;
        self.free_list = block;

        self.stats.recordFree(buf.len);
        self.total_allocated -|= block.size;
    }

    pub fn getStats(self: *const SharedHeap) MemStats {
        return self.stats;
    }

    /// Get total number of registered regions
    pub fn regionCount(self: *const SharedHeap) usize {
        return self.regions.items.len;
    }

    /// Get region by index
    pub fn getRegion(self: *const SharedHeap, index: usize) ?MemoryRegion {
        if (index >= self.regions.items.len) return null;
        return self.regions.items[index];
    }
};

// Tests
test "shared heap basic allocation" {
    const testing = std.testing;

    var heap = try SharedHeap.init(testing.allocator, .{});
    defer heap.deinit();

    // Note: This test is simplified - in real usage, regions would point to actual memory
    try testing.expect(heap.stats.num_allocations == 0);
}

test "shared heap region management" {
    const testing = std.testing;

    var heap = try SharedHeap.init(testing.allocator, .{});
    defer heap.deinit();

    // Allocate actual backing memory for the region
    var backing_memory: [4096]u8 align(16) = undefined;
    const region_start = @intFromPtr(&backing_memory);

    const region1 = MemoryRegion{
        .start = region_start,
        .size = backing_memory.len,
        .region_type = .kernel,
        .readable = true,
        .writable = true,
        .executable = false,
    };

    try heap.registerRegion(region1);
    try testing.expectEqual(@as(usize, 1), heap.regionCount());

    // Test accessibility
    try testing.expect(heap.isAccessible(region_start + 0x500, .kernel));
    try testing.expect(!heap.isAccessible(region_start + 0x500, .user));
}

test "shared heap auto-grow" {
    const testing = std.testing;

    var heap = try SharedHeap.init(testing.allocator, .{
        .auto_grow = true,
        .min_growth = 1024,
    });
    defer heap.deinit();

    // With auto-grow enabled, allocations should trigger region creation
    const allocator_inst = heap.allocator();

    // Allocate some memory - this should trigger auto-grow
    const data = try allocator_inst.alloc(u8, 256);
    defer allocator_inst.free(data);

    // Verify memory is usable
    @memset(data, 0xAB);
    try testing.expectEqual(@as(u8, 0xAB), data[0]);
    try testing.expectEqual(@as(u8, 0xAB), data[255]);

    // Verify region was created
    try testing.expect(heap.regionCount() > 0);
}
