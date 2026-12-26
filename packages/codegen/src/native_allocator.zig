// Home Programming Language - Native Size-Class Slab Allocator
//
// Replaces mmap-per-object allocation in native binaries with a segregated
// size-class slab allocator:
//   - Small classes: 16, 32, 64, 128, 256, 512, 1024, 2048 bytes (payload + 8-byte header)
//   - Slabs: 64 KiB anonymous mmap chunks carved into fixed-size slots with O(1)
//     intrusive freelists (zero syscalls in steady-state alloc/drop loops)
//   - Large allocations (> 2048 bytes): page-rounded mmap with exact munmap on free
//
// Exports C ABI symbols (`home_alloc`, `home_free`, `home_realloc`) and a Zig
// `NativeAllocator` struct for direct unit testing and benchmarking.

const std = @import("std");
const builtin = @import("builtin");

pub const NUM_CLASSES: usize = 8;
pub const CLASS_SIZES = [NUM_CLASSES]usize{ 16, 32, 64, 128, 256, 512, 1024, 2048 };
pub const SLAB_SIZE: usize = 64 * 1024;
pub const HEADER_SIZE: usize = 8;

/// Header written 8 bytes before every returned user pointer.
///   - Small slab block: `tag = class_index` (`0 .. NUM_CLASSES - 1`)
///   - Large mmap block: `tag = LARGE_FLAG | page_aligned_total_bytes`
const LARGE_FLAG: u64 = 1 << 63;

const FreeNode = struct {
    next: ?*FreeNode,
};

const PageSyscall = if (builtin.os.tag == .windows) VirtualAllocSyscall else MmapSyscall;

const VirtualAllocSyscall = struct {
    extern "kernel32" fn VirtualAlloc(addr: ?*anyopaque, len: usize, kind: u32, protect: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualFree(addr: *anyopaque, len: usize, kind: u32) callconv(.winapi) c_int;

    const MEM_COMMIT_RESERVE: u32 = 0x3000;
    const MEM_RELEASE: u32 = 0x8000;
    const PAGE_READWRITE: u32 = 0x04;

    fn mapPages(len: usize) ?[*]u8 {
        return @ptrCast(VirtualAlloc(null, len, MEM_COMMIT_RESERVE, PAGE_READWRITE) orelse return null);
    }

    /// Windows releases a whole reservation at once and wants a length of 0.
    fn unmapPages(ptr: [*]u8, _: usize) void {
        _ = VirtualFree(@ptrCast(ptr), 0, MEM_RELEASE);
    }
};

const MmapSyscall = struct {
    extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) ?*anyopaque;
    extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;

    const PROT_READ: c_int = 0x01;
    const PROT_WRITE: c_int = 0x02;
    const MAP_PRIVATE: c_int = 0x0002;
    const MAP_ANON: c_int = if (builtin.os.tag == .macos) 0x1000 else 0x0020;

    fn mapPages(len: usize) ?[*]u8 {
        const ptr = mmap(null, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0) orelse return null;
        if (@intFromPtr(ptr) == std.math.maxInt(usize)) return null;
        return @ptrCast(ptr);
    }

    fn unmapPages(ptr: [*]u8, len: usize) void {
        _ = munmap(@ptrCast(ptr), len);
    }
};

pub const NativeAllocator = struct {
    freelists: [NUM_CLASSES]?*FreeNode = @splat(null),
    slabs: std.ArrayListUnmanaged([*]u8) = .empty,
    slab_bytes_mapped: usize = 0,
    large_bytes_live: usize = 0,
    total_allocs: u64 = 0,
    total_frees: u64 = 0,
    lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init() NativeAllocator {
        return .{};
    }

    fn acquireLock(self: *NativeAllocator) void {
        while (self.lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn releaseLock(self: *NativeAllocator) void {
        self.lock.store(0, .release);
    }

    /// Release all mapped slabs (used by tests / teardown).
    pub fn deinit(self: *NativeAllocator) void {
        self.acquireLock();
        for (self.slabs.items) |slab| {
            PageSyscall.unmapPages(slab, SLAB_SIZE);
        }
        self.slabs.deinit(std.heap.page_allocator);
        self.freelists = @splat(null);
        self.slab_bytes_mapped = 0;
        self.releaseLock();
    }

    pub fn classForTotal(total_bytes: usize) ?usize {
        inline for (CLASS_SIZES, 0..) |sz, idx| {
            if (total_bytes <= sz) return idx;
        }
        return null;
    }

    fn refillClassLocked(self: *NativeAllocator, class_idx: usize) bool {
        const slab = PageSyscall.mapPages(SLAB_SIZE) orelse return false;
        self.slabs.append(std.heap.page_allocator, slab) catch {
            PageSyscall.unmapPages(slab, SLAB_SIZE);
            return false;
        };
        self.slab_bytes_mapped += SLAB_SIZE;

        const block_size = CLASS_SIZES[class_idx];
        const count = SLAB_SIZE / block_size;
        var head: ?*FreeNode = self.freelists[class_idx];
        var i: usize = count;
        while (i > 0) {
            i -= 1;
            const node: *FreeNode = @ptrCast(@alignCast(slab + i * block_size));
            node.next = head;
            head = node;
        }
        self.freelists[class_idx] = head;
        return true;
    }

    pub fn alloc(self: *NativeAllocator, size: usize) ?[*]u8 {
        const req = if (size == 0) 1 else size;
        const total = req + HEADER_SIZE;

        if (classForTotal(total)) |class_idx| {
            self.acquireLock();
            defer self.releaseLock();

            if (self.freelists[class_idx] == null) {
                if (!self.refillClassLocked(class_idx)) return null;
            }
            const node = self.freelists[class_idx].?;
            self.freelists[class_idx] = node.next;
            self.total_allocs += 1;

            const header: *u64 = @ptrCast(@alignCast(node));
            header.* = @intCast(class_idx);
            const raw: [*]u8 = @ptrCast(node);
            return raw + HEADER_SIZE;
        }

        // Large allocation: page-rounded mmap, unmapped directly on free().
        const page_size: usize = std.heap.page_size_min;
        const mapped_len = std.mem.alignForward(usize, total, page_size);
        const base = PageSyscall.mapPages(mapped_len) orelse return null;

        self.acquireLock();
        self.large_bytes_live += mapped_len;
        self.total_allocs += 1;
        self.releaseLock();

        const header: *u64 = @ptrCast(@alignCast(base));
        header.* = LARGE_FLAG | @as(u64, @intCast(mapped_len));
        return base + HEADER_SIZE;
    }

    pub fn free(self: *NativeAllocator, ptr: ?[*]u8) void {
        const user_ptr = ptr orelse return;
        const base = user_ptr - HEADER_SIZE;
        const header: *const u64 = @ptrCast(@alignCast(base));
        const tag = header.*;

        if ((tag & LARGE_FLAG) != 0) {
            const mapped_len: usize = @intCast(tag & ~LARGE_FLAG);
            PageSyscall.unmapPages(base, mapped_len);
            self.acquireLock();
            self.large_bytes_live -|= mapped_len;
            self.total_frees += 1;
            self.releaseLock();
            return;
        }

        const class_idx: usize = @intCast(tag);
        if (class_idx >= NUM_CLASSES) return;

        self.acquireLock();
        const node: *FreeNode = @ptrCast(@alignCast(base));
        node.next = self.freelists[class_idx];
        self.freelists[class_idx] = node;
        self.total_frees += 1;
        self.releaseLock();
    }

    pub fn realloc(self: *NativeAllocator, ptr: ?[*]u8, new_size: usize) ?[*]u8 {
        const old_ptr = ptr orelse return self.alloc(new_size);
        const base = old_ptr - HEADER_SIZE;
        const tag = @as(*const u64, @ptrCast(@alignCast(base))).*;
        const old_cap: usize = if ((tag & LARGE_FLAG) != 0)
            @as(usize, @intCast(tag & ~LARGE_FLAG)) - HEADER_SIZE
        else
            CLASS_SIZES[@intCast(tag)] - HEADER_SIZE;

        if (new_size <= old_cap) return old_ptr;

        const next = self.alloc(new_size) orelse return null;
        @memcpy(next[0..old_cap], old_ptr[0..old_cap]);
        self.free(old_ptr);
        return next;
    }
};

var g_allocator: NativeAllocator = NativeAllocator.init();

pub export fn home_alloc(size: usize) callconv(.c) ?[*]u8 {
    return g_allocator.alloc(size);
}

pub export fn home_free(ptr: ?[*]u8) callconv(.c) void {
    g_allocator.free(ptr);
}

pub export fn home_realloc(ptr: ?[*]u8, new_size: usize) callconv(.c) ?[*]u8 {
    return g_allocator.realloc(ptr, new_size);
}

test "native_allocator #797: 10M alloc/drop loop stays within a single 64 KiB slab and beats mmap-per-object" {
    const testing = std.testing;

    var alloc = NativeAllocator.init();
    defer alloc.deinit();

    // Verify large allocation + munmap round-trip.
    const big = alloc.alloc(16384) orelse return error.OutOfMemory;
    big[0] = 0xAB;
    big[16383] = 0xCD;
    try testing.expect(alloc.large_bytes_live >= 16384);
    alloc.free(big);
    try testing.expectEqual(@as(usize, 0), alloc.large_bytes_live);

    // Benchmark 10,000,000 small-object alloc + drop iterations.
    const iterations: usize = 10_000_000;
    var t0: std.c.timespec = undefined;
    var t1: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t0);
    var checksum: u64 = 0;
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const p = alloc.alloc(48) orelse return error.OutOfMemory;
        p[0] = @truncate(i);
        checksum +%= p[0];
        alloc.free(p);
    }
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t1);
    try testing.expect(checksum > 0);
    // All 10M sequential small allocations must reuse a SINGLE 64 KiB slab!
    try testing.expectEqual(SLAB_SIZE, alloc.slab_bytes_mapped);
    try testing.expectEqual(@as(u64, iterations + 1), alloc.total_allocs);
    try testing.expectEqual(@as(u64, iterations + 1), alloc.total_frees);

    // Compare against raw mmap+munmap baseline (10,000 iterations extrapolated to 10M).
    const mmap_iters: usize = 10_000;
    var m0: std.c.timespec = undefined;
    var m1: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &m0);
    var j: usize = 0;
    while (j < mmap_iters) : (j += 1) {
        const page = PageSyscall.mapPages(std.heap.page_size_min) orelse return error.OutOfMemory;
        page[0] = @truncate(j);
        checksum +%= page[0];
        PageSyscall.unmapPages(page, std.heap.page_size_min);
    }
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &m1);

    const slab_ns = @max(@as(i128, 1), (@as(i128, t1.sec) - @as(i128, t0.sec)) * 1_000_000_000 + (@as(i128, t1.nsec) - @as(i128, t0.nsec)));
    const mmap_ns = @max(@as(i128, 1), (@as(i128, m1.sec) - @as(i128, m0.sec)) * 1_000_000_000 + (@as(i128, m1.nsec) - @as(i128, m0.nsec)));
    const slab_ns_per_op = @as(f64, @floatFromInt(slab_ns)) / @as(f64, @floatFromInt(iterations));
    const mmap_ns_per_op = @as(f64, @floatFromInt(mmap_ns)) / @as(f64, @floatFromInt(mmap_iters));
    const speedup = mmap_ns_per_op / slab_ns_per_op;

    std.debug.print("\n[allocator #797] 10M small alloc/free: slab={d:.1}ns/op ({d}ms total, mapped={d} KiB) vs mmap={d:.1}ns/op -> {d:.1}x faster\n", .{
        slab_ns_per_op,
        @divTrunc(slab_ns, 1_000_000),
        alloc.slab_bytes_mapped / 1024,
        mmap_ns_per_op,
        speedup,
    });
    try testing.expect(speedup >= 10.0);
}
