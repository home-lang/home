//! Platform specific APIs for Linux
//!
//! If an API can be implemented on multiple platforms,
//! it does not belong in this namespace.

pub const MemFdAllocator = bun.allocators.LinuxMemFdAllocator;

/// The kernel's `struct stat`, which glibc and musl share on these targets.
/// Zig 0.17 dropped it, along with the system calls that fill it in, in favour
/// of `statx`. `bun.Stat` and the libc symbols that
/// `workaround_missing_symbols.zig` exports still need it.
pub const Stat = switch (builtin.cpu.arch) {
    .x86_64 => extern struct {
        dev: u64,
        ino: u64,
        nlink: u64,
        mode: u32,
        uid: u32,
        gid: u32,
        __pad0: u32 = 0,
        rdev: u64,
        size: i64,
        blksize: i64,
        blocks: i64,
        atim: std.os.linux.timespec,
        mtim: std.os.linux.timespec,
        ctim: std.os.linux.timespec,
        __unused: [3]i64 = @splat(0),

        pub const atime = StatTimes(@This()).atime;
        pub const mtime = StatTimes(@This()).mtime;
        pub const ctime = StatTimes(@This()).ctime;
    },
    .aarch64 => extern struct {
        dev: u64,
        ino: u64,
        mode: u32,
        nlink: u32,
        uid: u32,
        gid: u32,
        rdev: u64,
        __pad1: u64 = 0,
        size: i64,
        blksize: i32,
        __pad2: i32 = 0,
        blocks: i64,
        atim: std.os.linux.timespec,
        mtim: std.os.linux.timespec,
        ctim: std.os.linux.timespec,
        __unused: [2]u32 = @splat(0),

        pub const atime = StatTimes(@This()).atime;
        pub const mtime = StatTimes(@This()).mtime;
        pub const ctime = StatTimes(@This()).ctime;
    },
    else => @compileError("the Linux stat layout is only defined for x86_64 and aarch64"),
};

fn StatTimes(comptime Self: type) type {
    return struct {
        pub fn atime(self: *const Self) std.os.linux.timespec {
            return self.atim;
        }

        pub fn mtime(self: *const Self) std.os.linux.timespec {
            return self.mtim;
        }

        pub fn ctime(self: *const Self) std.os.linux.timespec {
            return self.ctim;
        }
    };
}

comptime {
    if (builtin.os.tag == .linux) switch (builtin.cpu.arch) {
        .x86_64 => std.debug.assert(@sizeOf(Stat) == 144),
        .aarch64 => std.debug.assert(@sizeOf(Stat) == 128),
        else => {},
    };
}

pub fn fstat(fd: std.posix.fd_t, buf: *Stat) usize {
    return std.os.linux.syscall2(.fstat, @as(u32, @bitCast(fd)), @intFromPtr(buf));
}

pub fn fstatat(dirfd: std.posix.fd_t, path: [*:0]const u8, buf: *Stat, flags: u32) usize {
    return std.os.linux.syscall4(.newfstatat, @as(u32, @bitCast(dirfd)), @intFromPtr(path), @intFromPtr(buf), flags);
}

/// `_IOW(0x94, 9, int)` from <linux/fs.h>.
const FICLONE = 0x40049409;

/// splice() moves data between two file descriptors without copying
/// between kernel address space and user address space.  It
/// transfers up to len bytes of data from the file descriptor fd_in
/// to the file descriptor fd_out, where one of the file descriptors
/// must refer to a pipe.
pub fn splice(fd_in: std.posix.fd_t, off_in: ?*i64, fd_out: std.posix.fd_t, off_out: ?*i64, len: usize, flags: u32) usize {
    return std.os.linux.syscall6(
        .splice,
        @as(usize, @bitCast(@as(isize, fd_in))),
        @intFromPtr(off_in),
        @as(usize, @bitCast(@as(isize, fd_out))),
        @intFromPtr(off_out),
        len,
        flags,
    );
}

pub const RWFFlagSupport = enum(u8) {
    unknown = 0,
    unsupported = 2,
    supported = 1,

    var rwf_bool = std.atomic.Value(RWFFlagSupport).init(RWFFlagSupport.unknown);

    pub fn isLinuxKernelVersionWithBuggyRWF_NONBLOCK() bool {
        return bun.linuxKernelVersion().major == 5 and switch (bun.linuxKernelVersion().minor) {
            9, 10 => true,
            else => false,
        };
    }

    pub fn disable() void {
        rwf_bool.store(.unsupported, .monotonic);
    }

    /// Workaround for https://github.com/google/gvisor/issues/2601
    pub fn isMaybeSupported() bool {
        if (comptime !bun.Environment.isLinux) return false;
        switch (rwf_bool.load(.monotonic)) {
            .unknown => {
                if (isLinuxKernelVersionWithBuggyRWF_NONBLOCK() or bun.feature_flag.BUN_FEATURE_FLAG_DISABLE_RWF_NONBLOCK.get()) {
                    rwf_bool.store(.unsupported, .monotonic);
                    return false;
                }

                rwf_bool.store(.supported, .monotonic);
                return true;
            },
            .supported => {
                return true;
            },
            else => {
                return false;
            },
        }

        unreachable;
    }
};

/// https://man7.org/linux/man-pages/man2/ioctl_ficlone.2.html
///
/// Support for FICLONE is dependent on the filesystem driver.
pub fn ioctl_ficlone(dest_fd: bun.FD, srcfd: bun.FD) usize {
    return std.os.linux.ioctl(dest_fd.native(), FICLONE, @intCast(srcfd.native()));
}

export fn sys_epoll_pwait2(epfd: i32, events: ?[*]std.os.linux.epoll_event, maxevents: i32, timeout: ?*const std.os.linux.timespec, sigmask: ?*const std.os.linux.sigset_t) isize {
    return @bitCast(
        std.os.linux.syscall6(
            .epoll_pwait2,
            @bitCast(@as(isize, @intCast(epfd))),
            @intFromPtr(events),
            @bitCast(@as(isize, @intCast(maxevents))),
            @intFromPtr(timeout),
            @intFromPtr(sigmask),
            // This is the correct value. glibc claims to pass `sizeof sigset_t` for this argument,
            // which would be 128, but they actually pass 8 which is what the kernel expects.
            // https://github.com/ziglang/zig/issues/12715
            8,
        ),
    );
}

const builtin = @import("builtin");
const bun = @import("bun");
const std = @import("std");
