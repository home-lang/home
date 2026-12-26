// Home Programming Language - Driver Memory Management
// Memory management utilities for device drivers

const std = @import("std");
const builtin = @import("builtin");

/// Physical memory region
pub const PhysicalRegion = struct {
    base: u64,
    size: usize,
    flags: u32,

    pub fn init(base: u64, size: usize) PhysicalRegion {
        return .{
            .base = base,
            .size = size,
            .flags = 0,
        };
    }

    pub fn contains(self: PhysicalRegion, addr: u64) bool {
        const end_addr = std.math.add(u64, self.base, @as(u64, self.size)) catch std.math.maxInt(u64);
        return addr >= self.base and addr < end_addr;
    }

    pub fn end(self: PhysicalRegion) u64 {
        return std.math.add(u64, self.base, @as(u64, self.size)) catch std.math.maxInt(u64);
    }
};

/// Memory mapping for device I/O
pub const MemoryMapping = struct {
    physical: u64,
    virtual: ?[*]volatile u8,
    size: usize,
    flags: u32,

    pub fn init(phys: u64, virt: ?[*]volatile u8, size: usize) MemoryMapping {
        return .{
            .physical = phys,
            .virtual = virt,
            .size = size,
            .flags = 0,
        };
    }

    pub fn readU8(self: MemoryMapping, offset: usize) u8 {
        if (offset >= self.size) return 0;
        if (self.virtual) |virt| {
            return virt[offset];
        }
        return 0;
    }

    pub fn writeU8(self: MemoryMapping, offset: usize, value: u8) void {
        if (offset >= self.size) return;
        if (self.virtual) |virt| {
            virt[offset] = value;
        }
    }

    pub fn readU32(self: MemoryMapping, offset: usize) u32 {
        if (offset > self.size or self.size - offset < @sizeOf(u32)) return 0;
        if (self.virtual) |virt| {
            const addr = @intFromPtr(&virt[offset]);
            if (addr % @alignOf(u32) != 0) return 0;
            const ptr: *const volatile u32 = @ptrCast(@alignCast(&virt[offset]));
            return ptr.*;
        }
        return 0;
    }

    pub fn writeU32(self: MemoryMapping, offset: usize, value: u32) void {
        if (offset > self.size or self.size - offset < @sizeOf(u32)) return;
        if (self.virtual) |virt| {
            const addr = @intFromPtr(&virt[offset]);
            if (addr % @alignOf(u32) != 0) return;
            const ptr: *volatile u32 = @ptrCast(@alignCast(&virt[offset]));
            ptr.* = value;
        }
    }

    pub fn readU64(self: MemoryMapping, offset: usize) u64 {
        if (offset > self.size or self.size - offset < @sizeOf(u64)) return 0;
        if (self.virtual) |virt| {
            const addr = @intFromPtr(&virt[offset]);
            if (addr % @alignOf(u64) != 0) return 0;
            const ptr: *const volatile u64 = @ptrCast(@alignCast(&virt[offset]));
            return ptr.*;
        }
        return 0;
    }

    pub fn writeU64(self: MemoryMapping, offset: usize, value: u64) void {
        if (offset > self.size or self.size - offset < @sizeOf(u64)) return;
        if (self.virtual) |virt| {
            const addr = @intFromPtr(&virt[offset]);
            if (addr % @alignOf(u64) != 0) return;
            const ptr: *volatile u64 = @ptrCast(@alignCast(&virt[offset]));
            ptr.* = value;
        }
    }
};

/// I/O port access (x86-specific)
pub const IoPort = struct {
    port: u16,

    pub fn init(port: u16) IoPort {
        return .{ .port = port };
    }

    pub fn outb(self: IoPort, value: u8) void {
        _ = self;
        _ = value;
        // Would use inline assembly on x86:
        // asm volatile ("outb %[value], %[port]"
        //     :
        //     : [value] "{al}" (value),
        //       [port] "N{dx}" (self.port)
        // );
    }

    pub fn inb(self: IoPort) u8 {
        _ = self;
        // Would use inline assembly on x86:
        // var value: u8 = undefined;
        // asm volatile ("inb %[port], %[value]"
        //     : [value] "={al}" (value)
        //     : [port] "N{dx}" (self.port)
        // );
        // return value;
        return 0;
    }
};

/// Hardware memory barrier operations
pub fn memoryBarrier() void {
    switch (comptime builtin.cpu.arch) {
        .aarch64, .aarch64_be => asm volatile ("dmb sy" ::: .{ .memory = true }),
        .x86_64, .x86 => asm volatile ("mfence" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
}

pub fn readBarrier() void {
    switch (comptime builtin.cpu.arch) {
        .aarch64, .aarch64_be => asm volatile ("dmb ld" ::: .{ .memory = true }),
        .x86_64, .x86 => asm volatile ("lfence" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
}

pub fn writeBarrier() void {
    switch (comptime builtin.cpu.arch) {
        .aarch64, .aarch64_be => asm volatile ("dmb st" ::: .{ .memory = true }),
        .x86_64, .x86 => asm volatile ("sfence" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
}

/// Allocate physically contiguous memory honoring power-of-two alignment
pub fn allocatePhysical(allocator: std.mem.Allocator, size: usize, alignment: usize) !PhysicalRegion {
    const eff_align: usize = if (alignment == 0) 1 else alignment;
    if (!std.math.isPowerOfTwo(eff_align) or eff_align > std.math.maxInt(u32)) {
        return error.InvalidAlignment;
    }
    const mem_align = std.mem.Alignment.fromByteUnits(eff_align);
    const ptr = allocator.rawAlloc(size, mem_align, @returnAddress()) orelse return error.OutOfMemory;
    return PhysicalRegion{
        .base = @intFromPtr(ptr),
        .size = size,
        .flags = @intCast(eff_align),
    };
}

/// Free physically contiguous memory
pub fn freePhysical(allocator: std.mem.Allocator, region: PhysicalRegion) void {
    if (region.size == 0) return;
    const eff_align: usize = if (region.flags != 0 and std.math.isPowerOfTwo(region.flags)) region.flags else 1;
    const mem_align = std.mem.Alignment.fromByteUnits(eff_align);
    const ptr: [*]u8 = @ptrFromInt(region.base);
    allocator.rawFree(ptr[0..region.size], mem_align, @returnAddress());
}

test "physical region operations" {
    const region = PhysicalRegion.init(0x1000, 4096);

    try std.testing.expect(region.contains(0x1000));
    try std.testing.expect(region.contains(0x1FFF));
    try std.testing.expect(!region.contains(0x2000));
    try std.testing.expectEqual(@as(u64, 0x2000), region.end());
}

test "memory mapping read/write" {
    const allocator = std.testing.allocator;
    const memory = try allocator.alloc(u8, 16);
    defer allocator.free(memory);

    const mapping = MemoryMapping.init(
        @intFromPtr(memory.ptr),
        @ptrCast(memory.ptr),
        memory.len,
    );

    mapping.writeU8(0, 0x42);
    try std.testing.expectEqual(@as(u8, 0x42), mapping.readU8(0));
}
