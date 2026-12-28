const std = @import("std");
const builtin = @import("builtin");

/// Portable, thread-safe mutex that does not rely on `global_single_threaded`.
pub const Mutex = struct {
    inner: if (builtin.link_libc and builtin.os.tag != .windows)
        std.c.pthread_mutex_t
    else
        std.atomic.Value(u32) = if (builtin.link_libc and builtin.os.tag != .windows)
        std.c.PTHREAD_MUTEX_INITIALIZER
    else
        std.atomic.Value(u32).init(0),

    pub const init: Mutex = .{};

    pub fn lock(self: *Mutex) void {
        if (builtin.link_libc and builtin.os.tag != .windows) {
            _ = std.c.pthread_mutex_lock(&self.inner);
        } else {
            var spins: usize = 0;
            while (self.inner.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                if (spins < 64) {
                    std.atomic.spinLoopHint();
                    spins += 1;
                } else {
                    std.Thread.yield() catch std.atomic.spinLoopHint();
                }
            }
        }
    }

    pub fn tryLock(self: *Mutex) bool {
        if (builtin.link_libc and builtin.os.tag != .windows) {
            return std.c.pthread_mutex_trylock(&self.inner) == .SUCCESS;
        } else {
            return self.inner.cmpxchgStrong(0, 1, .acquire, .monotonic) == null;
        }
    }

    pub fn unlock(self: *Mutex) void {
        if (builtin.link_libc and builtin.os.tag != .windows) {
            _ = std.c.pthread_mutex_unlock(&self.inner);
        } else {
            self.inner.store(0, .release);
        }
    }
};

var shared_io_mutex: Mutex = .init;
var shared_io_initialized: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var shared_io_threaded: std.Io.Threaded = undefined;

/// Returns a lazily-initialized, multi-thread-safe `std.Io` instance.
pub fn io() std.Io {
    if (!shared_io_initialized.load(.acquire)) {
        shared_io_mutex.lock();
        defer shared_io_mutex.unlock();
        if (!shared_io_initialized.load(.monotonic)) {
            shared_io_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
            shared_io_initialized.store(true, .release);
        }
    }
    return shared_io_threaded.io();
}

pub fn timestamp() i64 {
    return std.Io.Clock.real.now(io()).toSeconds();
}

pub fn randomSecure(buffer: []u8) !void {
    try std.Io.randomSecure(io(), buffer);
}
