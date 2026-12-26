// Home Programming Language - VaList Implementation
// Platform-specific variadic argument list handling

const std = @import("std");
const builtin = @import("builtin");

// ============================================================================
// VaList - Platform-specific implementation
// ============================================================================

pub const VaList = switch (builtin.cpu.arch) {
    .x86_64 => VaListX86_64,
    .aarch64 => if (builtin.os.tag.isDarwin()) VaListAarch64Darwin else VaListAarch64,
    .riscv64 => VaListRiscV64,
    else => VaListGeneric,
};

// ============================================================================
// x86-64 Implementation (System V AMD64 ABI)
// ============================================================================

const VaListX86_64 = extern struct {
    gp_offset: u32,      // Offset to next general purpose register
    fp_offset: u32,      // Offset to next floating point register
    overflow_arg_area: [*]u8, // Pointer to overflow arguments on stack
    reg_save_area: [*]u8,     // Pointer to register save area

    const GP_MAX_OFFSET = 48;  // 6 GP registers * 8 bytes
    const FP_MAX_OFFSET = 176; // 8 FP registers * 16 bytes + GP area

    pub fn init() VaListX86_64 {
        return .{
            .gp_offset = 0,
            .fp_offset = GP_MAX_OFFSET,
            .overflow_arg_area = undefined,
            .reg_save_area = undefined,
        };
    }

    pub fn arg(self: *VaListX86_64, comptime T: type) T {
        const size = @sizeOf(T);
        const alignment = @alignOf(T);

        // Check if it's a floating point type
        const is_float = switch (@typeInfo(T)) {
            .float => true,
            else => false,
        };

        const gp_slots: u32 = @intCast((@max(size, 1) + 7) / 8);
        const gp_bytes: u32 = gp_slots * 8;

        if (is_float and size <= 16 and self.fp_offset + 16 <= FP_MAX_OFFSET) {
            // Use FP register
            const ptr = @as([*]align(1) T, @ptrCast(@alignCast(self.reg_save_area + self.fp_offset)));
            const value = ptr[0];
            self.fp_offset += 16;
            return value;
        } else if (!is_float and size <= 16 and self.gp_offset + gp_bytes <= GP_MAX_OFFSET) {
            // Use GP register(s), advancing by all eightbytes consumed
            const ptr = @as([*]align(1) T, @ptrCast(@alignCast(self.reg_save_area + self.gp_offset)));
            const value = ptr[0];
            self.gp_offset += gp_bytes;
            return value;
        } else {
            // Use overflow area (stack): System V AMD64 allocates arguments in 8-byte slots
            const slot_align = @max(alignment, 8);
            const slot_stride = std.mem.alignForward(usize, @max(size, 8), 8);
            const aligned_ptr = @as(usize, @intFromPtr(self.overflow_arg_area));
            const aligned = (aligned_ptr + slot_align - 1) & ~(slot_align - 1);
            self.overflow_arg_area = @ptrFromInt(aligned + slot_stride);
            const ptr = @as(*align(1) T, @ptrFromInt(aligned));
            return ptr.*;
        }
    }

    pub fn copy(self: *const VaListX86_64) VaListX86_64 {
        return self.*;
    }
};

// ============================================================================
// ARM64 (AArch64) Implementation — Darwin (stack-pointer va_list) vs AAPCS64
// ============================================================================

const VaListAarch64Darwin = extern struct {
    stack: [*]u8,

    pub fn init() VaListAarch64Darwin {
        return .{ .stack = undefined };
    }

    pub fn arg(self: *VaListAarch64Darwin, comptime T: type) T {
        const size = @max(@sizeOf(T), 8);
        const alignment = @max(@alignOf(T), 8);
        const aligned_ptr = @as(usize, @intFromPtr(self.stack));
        const aligned = (aligned_ptr + alignment - 1) & ~(alignment - 1);
        self.stack = @ptrFromInt(aligned + size);
        const ptr = @as(*align(1) T, @ptrFromInt(aligned));
        return ptr.*;
    }

    pub fn copy(self: *const VaListAarch64Darwin) VaListAarch64Darwin {
        return self.*;
    }
};

const VaListAarch64 = extern struct {
    stack: [*]u8,      // Pointer to next stack argument
    gr_top: [*]u8,     // Top of general register save area
    vr_top: [*]u8,     // Top of vector register save area
    gr_offs: i32,      // Offset from gr_top to next GP register (negative while regs remain)
    vr_offs: i32,      // Offset from vr_top to next FP/SIMD register (negative while regs remain)

    pub fn init() VaListAarch64 {
        return .{
            .stack = undefined,
            .gr_top = undefined,
            .vr_top = undefined,
            .gr_offs = 0,
            .vr_offs = 0,
        };
    }

    pub fn arg(self: *VaListAarch64, comptime T: type) T {
        const is_float = switch (@typeInfo(T)) {
            .float => true,
            else => false,
        };

        if (is_float and @sizeOf(T) <= 16 and self.vr_offs < 0) {
            const offs = self.vr_offs;
            const next_offs = offs + 16;
            self.vr_offs = next_offs;
            if (next_offs <= 0) {
                const base = @intFromPtr(self.vr_top);
                const addr: usize = base +% @as(usize, @bitCast(@as(isize, offs)));
                const ptr = @as(*align(1) T, @ptrFromInt(addr));
                return ptr.*;
            }
        } else if (!is_float and @sizeOf(T) <= 8 and self.gr_offs < 0) {
            const offs = self.gr_offs;
            const next_offs = offs + 8;
            self.gr_offs = next_offs;
            if (next_offs <= 0) {
                const base = @intFromPtr(self.gr_top);
                const addr: usize = base +% @as(usize, @bitCast(@as(isize, offs)));
                const ptr = @as(*align(1) T, @ptrFromInt(addr));
                return ptr.*;
            }
        }

        // Stack overflow area (8-byte minimum slot per AAPCS64)
        const size = std.mem.alignForward(usize, @max(@sizeOf(T), 8), 8);
        const alignment = @max(@alignOf(T), 8);
        const aligned_ptr = @as(usize, @intFromPtr(self.stack));
        const aligned = (aligned_ptr + alignment - 1) & ~(alignment - 1);
        self.stack = @ptrFromInt(aligned + size);
        const ptr = @as(*align(1) T, @ptrFromInt(aligned));
        return ptr.*;
    }

    pub fn copy(self: *const VaListAarch64) VaListAarch64 {
        return self.*;
    }
};

// ============================================================================
// RISC-V 64-bit Implementation
// ============================================================================

const VaListRiscV64 = extern struct {
    arg_ptr: [*]u8,

    pub fn init() VaListRiscV64 {
        return .{
            .arg_ptr = undefined,
        };
    }

    pub fn arg(self: *VaListRiscV64, comptime T: type) T {
        const size = @sizeOf(T);
        const alignment = @alignOf(T);

        const aligned_ptr = @as(usize, @intFromPtr(self.arg_ptr));
        const aligned = (aligned_ptr + alignment - 1) & ~(alignment - 1);
        self.arg_ptr = @ptrFromInt(aligned + size);
        const ptr = @as(*align(1) T, @ptrFromInt(aligned));
        return ptr.*;
    }

    pub fn copy(self: *const VaListRiscV64) VaListRiscV64 {
        return self.*;
    }
};

// ============================================================================
// Generic Implementation (fallback)
// ============================================================================

const VaListGeneric = struct {
    arg_ptr: [*]u8,

    pub fn init() VaListGeneric {
        return .{
            .arg_ptr = undefined,
        };
    }

    pub fn arg(self: *VaListGeneric, comptime T: type) T {
        const size = @sizeOf(T);
        const alignment = @alignOf(T);

        const aligned_ptr = @as(usize, @intFromPtr(self.arg_ptr));
        const aligned = (aligned_ptr + alignment - 1) & ~(alignment - 1);
        self.arg_ptr = @ptrFromInt(aligned + size);
        const ptr = @as(*align(1) T, @ptrFromInt(aligned));
        return ptr.*;
    }

    pub fn copy(self: *const VaListGeneric) VaListGeneric {
        return self.*;
    }
};

// ============================================================================
// Helper functions for creating VaList from Zig tuples
// ============================================================================

/// Create a VaList from a tuple of arguments (for testing)
pub fn fromArgs(args: anytype) VaList {
    _ = args;
    // This is platform-specific and complex to implement correctly
    // For now, return an initialized VaList
    return VaList.init();
}

// ============================================================================
// Tests
// ============================================================================

test "va_list init" {
    const testing = std.testing;

    const va = VaList.init();
    _ = va;

    // Just ensure it compiles and initializes
    try testing.expect(true);
}

test "va_list copy" {
    const testing = std.testing;

    const va = VaList.init();
    const va_copy = va.copy();
    _ = va_copy;

    try testing.expect(true);
}
