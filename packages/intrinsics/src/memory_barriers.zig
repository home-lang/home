// Home Programming Language - Memory Barrier Intrinsics
// Memory ordering and synchronization primitives

const std = @import("std");
const builtin = @import("builtin");

pub const MemoryOrder = enum {
    unordered,
    monotonic,
    acquire,
    release,
    acq_rel,
    seq_cst,

    pub fn toStdOrdering(self: MemoryOrder) std.builtin.AtomicOrder {
        return switch (self) {
            .unordered => .unordered,
            .monotonic => .monotonic,
            .acquire => .acquire,
            .release => .release,
            .acq_rel => .acq_rel,
            .seq_cst => .seq_cst,
        };
    }
};

// Full memory barrier - prevents all memory reordering across this point
pub fn fullBarrier() void {
    switch (builtin.cpu.arch) {
        .x86_64, .x86 => asm volatile ("mfence" ::: .{ .memory = true }),
        .aarch64, .aarch64_be => asm volatile ("dmb ish" ::: .{ .memory = true }),
        .riscv64, .riscv32 => asm volatile ("fence rw, rw" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
}

// Acquire barrier - prevents loads/stores after from moving before
pub fn acquireBarrier() void {
    switch (builtin.cpu.arch) {
        .x86_64, .x86 => asm volatile ("" ::: .{ .memory = true }),
        .aarch64, .aarch64_be => asm volatile ("dmb ishld" ::: .{ .memory = true }),
        .riscv64, .riscv32 => asm volatile ("fence r, rw" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
}

// Release barrier - prevents loads/stores before from moving after
pub fn releaseBarrier() void {
    switch (builtin.cpu.arch) {
        .x86_64, .x86 => asm volatile ("" ::: .{ .memory = true }),
        .aarch64, .aarch64_be => asm volatile ("dmb ish" ::: .{ .memory = true }),
        .riscv64, .riscv32 => asm volatile ("fence rw, w" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
}

// Compiler barrier - prevents compiler reordering but not CPU reordering
pub fn compilerBarrier() void {
    asm volatile ("" ::: .{ .memory = true });
}

// Load barrier - prevents loads from being reordered
pub fn loadBarrier() void {
    switch (builtin.cpu.arch) {
        .x86_64, .x86 => asm volatile ("lfence" ::: .{ .memory = true }),
        .aarch64, .aarch64_be => asm volatile ("dmb ishld" ::: .{ .memory = true }),
        .riscv64, .riscv32 => asm volatile ("fence r, r" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
}

// Store barrier - prevents stores from being reordered
pub fn storeBarrier() void {
    switch (builtin.cpu.arch) {
        .x86_64, .x86 => asm volatile ("sfence" ::: .{ .memory = true }),
        .aarch64, .aarch64_be => asm volatile ("dmb ishst" ::: .{ .memory = true }),
        .riscv64, .riscv32 => asm volatile ("fence w, w" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
}

// Custom fence with specific ordering.
pub fn fence(comptime ordering: MemoryOrder) void {
    switch (ordering) {
        .seq_cst => fullBarrier(),
        .acq_rel => switch (builtin.cpu.arch) {
            .x86_64, .x86 => asm volatile ("" ::: .{ .memory = true }),
            .aarch64, .aarch64_be => asm volatile ("dmb ish" ::: .{ .memory = true }),
            .riscv64, .riscv32 => asm volatile ("fence rw, rw" ::: .{ .memory = true }),
            else => asm volatile ("" ::: .{ .memory = true }),
        },
        .release => releaseBarrier(),
        .acquire => acquireBarrier(),
        .unordered, .monotonic => {},
    }
}

// Compiler-only fence (no CPU instructions)
pub fn compilerFence(comptime ordering: MemoryOrder) void {
    _ = ordering;
    asm volatile ("" ::: .{ .memory = true });
}

// Read-modify-write barrier
pub fn readModifyWriteBarrier() void {
    fullBarrier();
}

test "memory barriers" {
    // These are side-effect operations, just ensure they compile
    fullBarrier();
    acquireBarrier();
    releaseBarrier();
    compilerBarrier();
    loadBarrier();
    storeBarrier();
    fence(.seq_cst);
    compilerFence(.seq_cst);
    readModifyWriteBarrier();
}
