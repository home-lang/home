// Home Programming Language - System Call Wrappers with Variadic Support
// Type-safe variadic syscall wrappers for Home OS

const std = @import("std");
const builtin = @import("builtin");

// ============================================================================
// System Call Numbers
// ============================================================================

pub const SyscallNumber = enum(usize) {
    read = 0,
    write = 1,
    open = 2,
    close = 3,
    stat = 4,
    fstat = 5,
    lstat = 6,
    poll = 7,
    lseek = 8,
    mmap = 9,
    mprotect = 10,
    munmap = 11,
    ioctl = 16,
    fcntl = 72,

    // Custom Home OS syscalls
    home_log = 1000,
    home_debug = 1001,

    /// Translate logical syscall enum to the host/target OS & architecture syscall number.
    pub fn platformNumber(self: SyscallNumber) usize {
        if (builtin.os.tag.isDarwin()) {
            const bsd_num: usize = switch (self) {
                .read => 3,
                .write => 4,
                .open => 5,
                .close => 6,
                .ioctl => 54,
                .munmap => 73,
                .mprotect => 74,
                .fcntl => 92,
                .stat => 188,
                .fstat => 189,
                .lstat => 190,
                .mmap => 197,
                .lseek => 199,
                .poll => 230,
                .home_log, .home_debug => return @intFromEnum(self),
            };
            // x86_64 Darwin encodes BSD class (2 << 24); arm64 Darwin takes raw BSD number in x16.
            return if (builtin.cpu.arch == .x86_64) (0x2000000 | bsd_num) else bsd_num;
        }
        if (builtin.os.tag == .linux and (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64)) {
            return switch (self) {
                .fcntl => 25,
                .ioctl => 29,
                .open => 56, // openat
                .close => 57,
                .lseek => 62,
                .read => 63,
                .write => 64,
                .poll => 73, // ppoll
                .stat => 79, // fstatat
                .fstat => 80,
                .lstat => 79, // fstatat
                .munmap => 215,
                .mmap => 222,
                .mprotect => 226,
                .home_log, .home_debug => @intFromEnum(self),
            };
        }
        return @intFromEnum(self);
    }
};

// ============================================================================
// Syscall Invocation (Platform-specific)
// ============================================================================

/// Invoke syscall with 0 arguments
pub fn syscall0(number: SyscallNumber) usize {
    const num = number.platformNumber();
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("syscall"
            : [ret] "={rax}" (-> usize),
            : [number] "{rax}" (num),
            : .{ .rcx = true, .r11 = true, .memory = true }
        ),
        .aarch64 => if (builtin.os.tag.isDarwin()) asm volatile ("svc #0x80"
            : [ret] "={x0}" (-> usize),
            : [number] "{x16}" (num),
            : .{ .memory = true }
        ) else asm volatile ("svc #0"
            : [ret] "={x0}" (-> usize),
            : [number] "{x8}" (num),
            : .{ .memory = true }
        ),
        .riscv64 => asm volatile ("ecall"
            : [ret] "={a0}" (-> usize),
            : [number] "{a7}" (num),
            : .{ .memory = true }
        ),
        else => @compileError("Unsupported architecture for syscalls"),
    };
}

/// Invoke syscall with 1 argument
pub fn syscall1(number: SyscallNumber, arg1: usize) usize {
    const num = number.platformNumber();
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("syscall"
            : [ret] "={rax}" (-> usize),
            : [number] "{rax}" (num),
              [arg1] "{rdi}" (arg1),
            : .{ .rcx = true, .r11 = true, .memory = true }
        ),
        .aarch64 => if (builtin.os.tag.isDarwin()) asm volatile ("svc #0x80"
            : [ret] "={x0}" (-> usize),
            : [number] "{x16}" (num),
              [arg1] "{x0}" (arg1),
            : .{ .memory = true }
        ) else asm volatile ("svc #0"
            : [ret] "={x0}" (-> usize),
            : [number] "{x8}" (num),
              [arg1] "{x0}" (arg1),
            : .{ .memory = true }
        ),
        .riscv64 => asm volatile ("ecall"
            : [ret] "={a0}" (-> usize),
            : [number] "{a7}" (num),
              [arg1] "{a0}" (arg1),
            : .{ .memory = true }
        ),
        else => @compileError("Unsupported architecture for syscalls"),
    };
}

/// Invoke syscall with 2 arguments
pub fn syscall2(number: SyscallNumber, arg1: usize, arg2: usize) usize {
    const num = number.platformNumber();
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("syscall"
            : [ret] "={rax}" (-> usize),
            : [number] "{rax}" (num),
              [arg1] "{rdi}" (arg1),
              [arg2] "{rsi}" (arg2),
            : .{ .rcx = true, .r11 = true, .memory = true }
        ),
        .aarch64 => if (builtin.os.tag.isDarwin()) asm volatile ("svc #0x80"
            : [ret] "={x0}" (-> usize),
            : [number] "{x16}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
            : .{ .memory = true }
        ) else asm volatile ("svc #0"
            : [ret] "={x0}" (-> usize),
            : [number] "{x8}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
            : .{ .memory = true }
        ),
        .riscv64 => asm volatile ("ecall"
            : [ret] "={a0}" (-> usize),
            : [number] "{a7}" (num),
              [arg1] "{a0}" (arg1),
              [arg2] "{a1}" (arg2),
            : .{ .memory = true }
        ),
        else => @compileError("Unsupported architecture for syscalls"),
    };
}

/// Invoke syscall with 3 arguments
pub fn syscall3(number: SyscallNumber, arg1: usize, arg2: usize, arg3: usize) usize {
    const num = number.platformNumber();
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("syscall"
            : [ret] "={rax}" (-> usize),
            : [number] "{rax}" (num),
              [arg1] "{rdi}" (arg1),
              [arg2] "{rsi}" (arg2),
              [arg3] "{rdx}" (arg3),
            : .{ .rcx = true, .r11 = true, .memory = true }
        ),
        .aarch64 => if (builtin.os.tag.isDarwin()) asm volatile ("svc #0x80"
            : [ret] "={x0}" (-> usize),
            : [number] "{x16}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
              [arg3] "{x2}" (arg3),
            : .{ .memory = true }
        ) else asm volatile ("svc #0"
            : [ret] "={x0}" (-> usize),
            : [number] "{x8}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
              [arg3] "{x2}" (arg3),
            : .{ .memory = true }
        ),
        .riscv64 => asm volatile ("ecall"
            : [ret] "={a0}" (-> usize),
            : [number] "{a7}" (num),
              [arg1] "{a0}" (arg1),
              [arg2] "{a1}" (arg2),
              [arg3] "{a2}" (arg3),
            : .{ .memory = true }
        ),
        else => @compileError("Unsupported architecture for syscalls"),
    };
}

/// Invoke syscall with 4 arguments
pub fn syscall4(number: SyscallNumber, arg1: usize, arg2: usize, arg3: usize, arg4: usize) usize {
    const num = number.platformNumber();
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("syscall"
            : [ret] "={rax}" (-> usize),
            : [number] "{rax}" (num),
              [arg1] "{rdi}" (arg1),
              [arg2] "{rsi}" (arg2),
              [arg3] "{rdx}" (arg3),
              [arg4] "{r10}" (arg4),
            : .{ .rcx = true, .r11 = true, .memory = true }
        ),
        .aarch64 => if (builtin.os.tag.isDarwin()) asm volatile ("svc #0x80"
            : [ret] "={x0}" (-> usize),
            : [number] "{x16}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
              [arg3] "{x2}" (arg3),
              [arg4] "{x3}" (arg4),
            : .{ .memory = true }
        ) else asm volatile ("svc #0"
            : [ret] "={x0}" (-> usize),
            : [number] "{x8}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
              [arg3] "{x2}" (arg3),
              [arg4] "{x3}" (arg4),
            : .{ .memory = true }
        ),
        .riscv64 => asm volatile ("ecall"
            : [ret] "={a0}" (-> usize),
            : [number] "{a7}" (num),
              [arg1] "{a0}" (arg1),
              [arg2] "{a1}" (arg2),
              [arg3] "{a2}" (arg3),
              [arg4] "{a3}" (arg4),
            : .{ .memory = true }
        ),
        else => @compileError("Unsupported architecture for syscalls"),
    };
}

/// Invoke syscall with 5 arguments
pub fn syscall5(number: SyscallNumber, arg1: usize, arg2: usize, arg3: usize, arg4: usize, arg5: usize) usize {
    const num = number.platformNumber();
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("syscall"
            : [ret] "={rax}" (-> usize),
            : [number] "{rax}" (num),
              [arg1] "{rdi}" (arg1),
              [arg2] "{rsi}" (arg2),
              [arg3] "{rdx}" (arg3),
              [arg4] "{r10}" (arg4),
              [arg5] "{r8}" (arg5),
            : .{ .rcx = true, .r11 = true, .memory = true }
        ),
        .aarch64 => if (builtin.os.tag.isDarwin()) asm volatile ("svc #0x80"
            : [ret] "={x0}" (-> usize),
            : [number] "{x16}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
              [arg3] "{x2}" (arg3),
              [arg4] "{x3}" (arg4),
              [arg5] "{x4}" (arg5),
            : .{ .memory = true }
        ) else asm volatile ("svc #0"
            : [ret] "={x0}" (-> usize),
            : [number] "{x8}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
              [arg3] "{x2}" (arg3),
              [arg4] "{x3}" (arg4),
              [arg5] "{x4}" (arg5),
            : .{ .memory = true }
        ),
        .riscv64 => asm volatile ("ecall"
            : [ret] "={a0}" (-> usize),
            : [number] "{a7}" (num),
              [arg1] "{a0}" (arg1),
              [arg2] "{a1}" (arg2),
              [arg3] "{a2}" (arg3),
              [arg4] "{a3}" (arg4),
              [arg5] "{a4}" (arg5),
            : .{ .memory = true }
        ),
        else => @compileError("Unsupported architecture for syscalls"),
    };
}

/// Invoke syscall with 6 arguments
pub fn syscall6(number: SyscallNumber, arg1: usize, arg2: usize, arg3: usize, arg4: usize, arg5: usize, arg6: usize) usize {
    const num = number.platformNumber();
    return switch (builtin.cpu.arch) {
        .x86_64 => asm volatile ("syscall"
            : [ret] "={rax}" (-> usize),
            : [number] "{rax}" (num),
              [arg1] "{rdi}" (arg1),
              [arg2] "{rsi}" (arg2),
              [arg3] "{rdx}" (arg3),
              [arg4] "{r10}" (arg4),
              [arg5] "{r8}" (arg5),
              [arg6] "{r9}" (arg6),
            : .{ .rcx = true, .r11 = true, .memory = true }
        ),
        .aarch64 => if (builtin.os.tag.isDarwin()) asm volatile ("svc #0x80"
            : [ret] "={x0}" (-> usize),
            : [number] "{x16}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
              [arg3] "{x2}" (arg3),
              [arg4] "{x3}" (arg4),
              [arg5] "{x4}" (arg5),
              [arg6] "{x5}" (arg6),
            : .{ .memory = true }
        ) else asm volatile ("svc #0"
            : [ret] "={x0}" (-> usize),
            : [number] "{x8}" (num),
              [arg1] "{x0}" (arg1),
              [arg2] "{x1}" (arg2),
              [arg3] "{x2}" (arg3),
              [arg4] "{x3}" (arg4),
              [arg5] "{x4}" (arg5),
              [arg6] "{x5}" (arg6),
            : .{ .memory = true }
        ),
        .riscv64 => asm volatile ("ecall"
            : [ret] "={a0}" (-> usize),
            : [number] "{a7}" (num),
              [arg1] "{a0}" (arg1),
              [arg2] "{a1}" (arg2),
              [arg3] "{a2}" (arg3),
              [arg4] "{a3}" (arg4),
              [arg5] "{a4}" (arg5),
              [arg6] "{a5}" (arg6),
            : .{ .memory = true }
        ),
        else => @compileError("Unsupported architecture for syscalls"),
    };
}

// ============================================================================
// Generic Variadic Syscall Wrapper
// ============================================================================

inline fn argToUsize(val: anytype) usize {
    const T = @TypeOf(val);
    return switch (@typeInfo(T)) {
        .int => |info| if (info.signedness == .signed)
            @as(usize, @bitCast(@as(isize, @intCast(val))))
        else
            @intCast(val),
        .comptime_int => if (val < 0)
            @as(usize, @bitCast(@as(isize, val)))
        else
            @as(usize, val),
        .pointer => @intFromPtr(val),
        else => @compileError("Unsupported syscall argument type: " ++ @typeName(T)),
    };
}

/// Invoke syscall with variable arguments (type-safe)
pub fn syscall(number: SyscallNumber, args: anytype) usize {
    const field_names = @typeInfo(@TypeOf(args)).@"struct".field_names;

    return switch (field_names.len) {
        0 => syscall0(number),
        1 => syscall1(number, argToUsize(@field(args, field_names[0]))),
        2 => syscall2(
            number,
            argToUsize(@field(args, field_names[0])),
            argToUsize(@field(args, field_names[1])),
        ),
        3 => syscall3(
            number,
            argToUsize(@field(args, field_names[0])),
            argToUsize(@field(args, field_names[1])),
            argToUsize(@field(args, field_names[2])),
        ),
        4 => syscall4(
            number,
            argToUsize(@field(args, field_names[0])),
            argToUsize(@field(args, field_names[1])),
            argToUsize(@field(args, field_names[2])),
            argToUsize(@field(args, field_names[3])),
        ),
        5 => syscall5(
            number,
            argToUsize(@field(args, field_names[0])),
            argToUsize(@field(args, field_names[1])),
            argToUsize(@field(args, field_names[2])),
            argToUsize(@field(args, field_names[3])),
            argToUsize(@field(args, field_names[4])),
        ),
        6 => syscall6(
            number,
            argToUsize(@field(args, field_names[0])),
            argToUsize(@field(args, field_names[1])),
            argToUsize(@field(args, field_names[2])),
            argToUsize(@field(args, field_names[3])),
            argToUsize(@field(args, field_names[4])),
            argToUsize(@field(args, field_names[5])),
        ),
        else => @compileError("Too many syscall arguments (max 6)"),
    };
}

// ============================================================================
// High-Level Syscall Wrappers
// ============================================================================

pub fn read(fd: i32, buf: []u8) isize {
    const result = syscall(.read, .{ fd, @intFromPtr(buf.ptr), buf.len });
    return @bitCast(result);
}

pub fn write(fd: i32, buf: []const u8) isize {
    const result = syscall(.write, .{ fd, @intFromPtr(buf.ptr), buf.len });
    return @bitCast(result);
}

pub fn open(path: [*:0]const u8, flags: u32, mode: u32) isize {
    const result = syscall(.open, .{ @intFromPtr(path), flags, mode });
    return @bitCast(result);
}

pub fn close(fd: i32) isize {
    const result = syscall(.close, .{fd});
    return @bitCast(result);
}

// Home OS custom syscalls
pub fn home_log(level: u32, message: []const u8) isize {
    const result = syscall(.home_log, .{ level, @intFromPtr(message.ptr), message.len });
    return @bitCast(result);
}

pub fn home_debug(code: u32, arg1: usize, arg2: usize) isize {
    const result = syscall(.home_debug, .{ code, arg1, arg2 });
    return @bitCast(result);
}

// ============================================================================
// Tests
// ============================================================================

test "syscall number enum" {
    const testing = std.testing;

    try testing.expectEqual(@as(usize, 0), @intFromEnum(SyscallNumber.read));
    try testing.expectEqual(@as(usize, 1), @intFromEnum(SyscallNumber.write));
    try testing.expectEqual(@as(usize, 2), @intFromEnum(SyscallNumber.open));
    try testing.expectEqual(@as(usize, 3), @intFromEnum(SyscallNumber.close));
}

test "syscall with different arg counts" {
    // These tests just ensure the code compiles
    // Actual syscalls would fail without a kernel
    _ = syscall0;
    _ = syscall1;
    _ = syscall2;
    _ = syscall3;
    _ = syscall4;
    _ = syscall5;
    _ = syscall6;
}

test "variadic syscall wrapper" {
    // Test that the variadic wrapper compiles correctly
    _ = syscall;
}
