const std = @import("std");
const future_mod = @import("future.zig");
const Future = future_mod.Future;
const PollResult = future_mod.PollResult;
const Context = future_mod.Context;
const Waker = future_mod.Waker;

/// Async mutex for protecting shared data
///
/// Unlike std.Thread.Mutex which blocks threads, this async Mutex
/// yields control back to the executor when the lock is contended.
pub fn Mutex(comptime T: type) type {
    return struct {
        const Self = @This();

        /// The protected data
        data: T,
        /// Is the mutex currently locked?
        locked: std.atomic.Value(bool),
        /// Queue of owned waiting task wakers
        waiters: std.ArrayList(Waker),
        /// Protects the waiter queue
        queue_mutex: std.Thread.Mutex,
        allocator: std.mem.Allocator,

        pub fn init(data: T, allocator: std.mem.Allocator) Self {
            return .{
                .data = data,
                .locked = std.atomic.Value(bool).init(false),
                .waiters = .empty,
                .queue_mutex = .{},
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            // Drop all waiters before cleanup
            self.queue_mutex.lock();
            for (self.waiters.items) |waker| {
                waker.drop();
            }
            self.queue_mutex.unlock();

            self.waiters.deinit(self.allocator);
        }

        /// Lock the mutex, returning a future that resolves to a guard
        pub fn lock(self: *Self) LockFuture(T) {
            return LockFuture(T){
                .mutex = self,
                .registered = false,
            };
        }

        /// Try to lock without blocking
        pub fn tryLock(self: *Self) ?MutexGuard(T) {
            if (self.locked.cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
                return MutexGuard(T){ .mutex = self };
            }
            return null;
        }

        fn unlock(self: *Self) void {
            self.queue_mutex.lock();
            self.locked.store(false, .release);
            // Wake all waiters so a cancelled waiter can never stall live waiters behind it.
            var waiters = self.waiters;
            self.waiters = .empty;
            self.queue_mutex.unlock();

            for (waiters.items) |waker| {
                waker.wake();
            }
            waiters.deinit(self.allocator);
        }
    };
}

/// Future for locking a mutex
fn LockFuture(comptime T: type) type {
    return struct {
        const Self = @This();

        mutex: *Mutex(T),
        registered: bool,
        guard_storage: ?MutexGuard(T) = null,

        pub fn poll(self: *Self, ctx: *Context) PollResult(*MutexGuard(T)) {
            if (self.mutex.tryLock()) |guard| {
                self.registered = false;
                self.guard_storage = guard;
                return .{ .Ready = &self.guard_storage.? };
            }

            // Re-check under queue_mutex so unlock() cannot miss our registration.
            self.mutex.queue_mutex.lock();
            if (self.mutex.tryLock()) |guard| {
                self.mutex.queue_mutex.unlock();
                self.registered = false;
                self.guard_storage = guard;
                return .{ .Ready = &self.guard_storage.? };
            }
            if (!self.registered) {
                const cloned = ctx.waker.clone();
                self.mutex.waiters.append(self.mutex.allocator, cloned) catch {
                    self.mutex.queue_mutex.unlock();
                    cloned.drop();
                    return .Pending;
                };
                self.registered = true;
            }
            self.mutex.queue_mutex.unlock();

            return .Pending;
        }
    };
}

/// RAII guard for mutex
pub fn MutexGuard(comptime T: type) type {
    return struct {
        const Self = @This();

        mutex: *Mutex(T),
        released: bool = false,

        /// Access the protected data
        pub fn get(self: *Self) *T {
            return &self.mutex.data;
        }

        /// Release the lock (idempotent so explicit `unlock()` + `defer deinit()` never double-unlocks)
        pub fn unlock(self: *Self) void {
            if (self.released) return;
            self.released = true;
            self.mutex.unlock();
        }

        pub fn deinit(self: *Self) void {
            self.unlock();
        }
    };
}

/// Async reader-writer lock
///
/// Allows multiple concurrent readers or one exclusive writer.
pub fn RwLock(comptime T: type) type {
    return struct {
        const Self = @This();

        const State = enum {
            Unlocked,
            ReadLocked,
            WriteLocked,
        };

        const WRITE_LOCKED: u32 = std.math.maxInt(u32);
        const MAX_READERS: u32 = WRITE_LOCKED - 1;

        data: T,
        state: std.atomic.Value(u32), // 0=unlocked, 1..MAX_READERS=readers, WRITE_LOCKED=writer
        read_waiters: std.ArrayList(Waker),
        write_waiters: std.ArrayList(Waker),
        queue_mutex: std.Thread.Mutex,
        allocator: std.mem.Allocator,

        pub fn init(data: T, allocator: std.mem.Allocator) Self {
            return .{
                .data = data,
                .state = std.atomic.Value(u32).init(0),
                .read_waiters = .empty,
                .write_waiters = .empty,
                .queue_mutex = .{},
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.queue_mutex.lock();
            for (self.read_waiters.items) |waker| {
                waker.drop();
            }
            for (self.write_waiters.items) |waker| {
                waker.drop();
            }
            self.queue_mutex.unlock();

            self.read_waiters.deinit(self.allocator);
            self.write_waiters.deinit(self.allocator);
        }

        /// Acquire read lock
        pub fn read(self: *Self) ReadLockFuture(T) {
            return ReadLockFuture(T){
                .rwlock = self,
                .registered = false,
            };
        }

        /// Acquire write lock
        pub fn write(self: *Self) WriteLockFuture(T) {
            return WriteLockFuture(T){
                .rwlock = self,
                .registered = false,
            };
        }

        /// Try to acquire read lock
        pub fn tryRead(self: *Self) ?ReadGuard(T) {
            while (true) {
                const current = self.state.load(.acquire);

                // Can't read if there's a writer or reader count is saturated
                if (current >= MAX_READERS) return null;

                // Try to increment reader count
                if (self.state.cmpxchgWeak(
                    current,
                    current + 1,
                    .acquire,
                    .monotonic,
                ) == null) {
                    return ReadGuard(T){ .rwlock = self };
                }
            }
        }

        /// Try to acquire write lock
        pub fn tryWrite(self: *Self) ?WriteGuard(T) {
            if (self.state.cmpxchgStrong(0, WRITE_LOCKED, .acquire, .monotonic) == null) {
                return WriteGuard(T){ .rwlock = self };
            }
            return null;
        }

        fn unlockRead(self: *Self) void {
            self.queue_mutex.lock();
            const cur = self.state.load(.acquire);
            std.debug.assert(cur > 0 and cur != WRITE_LOCKED);
            if (cur == 0 or cur == WRITE_LOCKED) {
                self.queue_mutex.unlock();
                return;
            }
            const prev = self.state.fetchSub(1, .release);

            var writers_to_wake: std.ArrayList(Waker) = .empty;
            if (prev == 1 and self.write_waiters.items.len > 0) {
                writers_to_wake = self.write_waiters;
                self.write_waiters = .empty;
            }
            self.queue_mutex.unlock();

            for (writers_to_wake.items) |waker| {
                waker.wake();
            }
            writers_to_wake.deinit(self.allocator);
        }

        fn unlockWrite(self: *Self) void {
            self.queue_mutex.lock();
            self.state.store(0, .release);

            var readers_to_wake = self.read_waiters;
            self.read_waiters = .empty;
            var writers_to_wake = self.write_waiters;
            self.write_waiters = .empty;
            self.queue_mutex.unlock();

            for (readers_to_wake.items) |waker| {
                waker.wake();
            }
            readers_to_wake.deinit(self.allocator);
            for (writers_to_wake.items) |waker| {
                waker.wake();
            }
            writers_to_wake.deinit(self.allocator);
        }
    };
}

fn ReadLockFuture(comptime T: type) type {
    return struct {
        const Self = @This();

        rwlock: *RwLock(T),
        registered: bool,

        guard: ?ReadGuard(T) = null,

        pub fn poll(self: *Self, ctx: *Context) PollResult(*ReadGuard(T)) {
            if (self.rwlock.tryRead()) |guard| {
                self.registered = false;
                self.guard = guard;
                return .{ .Ready = &self.guard.? };
            }

            self.rwlock.queue_mutex.lock();
            if (self.rwlock.tryRead()) |guard| {
                self.rwlock.queue_mutex.unlock();
                self.registered = false;
                self.guard = guard;
                return .{ .Ready = &self.guard.? };
            }
            if (!self.registered) {
                const cloned = ctx.waker.clone();
                self.rwlock.read_waiters.append(self.rwlock.allocator, cloned) catch {
                    self.rwlock.queue_mutex.unlock();
                    cloned.drop();
                    return .Pending;
                };
                self.registered = true;
            }
            self.rwlock.queue_mutex.unlock();

            return .Pending;
        }
    };
}

fn WriteLockFuture(comptime T: type) type {
    return struct {
        const Self = @This();

        rwlock: *RwLock(T),
        registered: bool,

        guard: ?WriteGuard(T) = null,

        pub fn poll(self: *Self, ctx: *Context) PollResult(*WriteGuard(T)) {
            if (self.rwlock.tryWrite()) |guard| {
                self.registered = false;
                self.guard = guard;
                return .{ .Ready = &self.guard.? };
            }

            self.rwlock.queue_mutex.lock();
            if (self.rwlock.tryWrite()) |guard| {
                self.rwlock.queue_mutex.unlock();
                self.registered = false;
                self.guard = guard;
                return .{ .Ready = &self.guard.? };
            }
            if (!self.registered) {
                const cloned = ctx.waker.clone();
                self.rwlock.write_waiters.append(self.rwlock.allocator, cloned) catch {
                    self.rwlock.queue_mutex.unlock();
                    cloned.drop();
                    return .Pending;
                };
                self.registered = true;
            }
            self.rwlock.queue_mutex.unlock();

            return .Pending;
        }
    };
}

pub fn ReadGuard(comptime T: type) type {
    return struct {
        const Self = @This();

        rwlock: *RwLock(T),
        released: bool = false,

        pub fn get(self: *const Self) *const T {
            return &self.rwlock.data;
        }

        pub fn deinit(self: *Self) void {
            if (self.released) return;
            self.released = true;
            self.rwlock.unlockRead();
        }
    };
}

pub fn WriteGuard(comptime T: type) type {
    return struct {
        const Self = @This();

        rwlock: *RwLock(T),
        released: bool = false,

        pub fn get(self: *Self) *T {
            return &self.rwlock.data;
        }

        pub fn deinit(self: *Self) void {
            if (self.released) return;
            self.released = true;
            self.rwlock.unlockWrite();
        }
    };
}

/// Async semaphore for limiting concurrent access
pub const Semaphore = struct {
    permits: std.atomic.Value(usize),
    waiters: std.ArrayList(Waker),
    mutex: std.Thread.Mutex,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, permits: usize) Semaphore {
        return .{
            .permits = std.atomic.Value(usize).init(permits),
            .waiters = .empty,
            .mutex = .{},
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Semaphore) void {
        self.mutex.lock();
        for (self.waiters.items) |waker| {
            waker.drop();
        }
        self.mutex.unlock();

        self.waiters.deinit(self.allocator);
    }

    pub fn acquire(self: *Semaphore) AcquireFuture {
        return AcquireFuture{
            .semaphore = self,
            .registered = false,
        };
    }

    pub fn tryAcquire(self: *Semaphore) bool {
        while (true) {
            const current = self.permits.load(.acquire);
            if (current == 0) return false;

            if (self.permits.cmpxchgWeak(
                current,
                current - 1,
                .acquire,
                .monotonic,
            ) == null) {
                return true;
            }
        }
    }

    pub fn release(self: *Semaphore) void {
        self.mutex.lock();
        _ = self.permits.fetchAdd(1, .release);
        var waiters = self.waiters;
        self.waiters = .empty;
        self.mutex.unlock();

        for (waiters.items) |waker| {
            waker.wake();
        }
        waiters.deinit(self.allocator);
    }

    const AcquireFuture = struct {
        semaphore: *Semaphore,
        registered: bool,

        pub fn poll(self: *@This(), ctx: *Context) PollResult(void) {
            if (self.semaphore.tryAcquire()) {
                self.registered = false;
                return .{ .Ready = {} };
            }

            self.semaphore.mutex.lock();
            if (self.semaphore.tryAcquire()) {
                self.semaphore.mutex.unlock();
                self.registered = false;
                return .{ .Ready = {} };
            }
            if (!self.registered) {
                const cloned = ctx.waker.clone();
                self.semaphore.waiters.append(self.semaphore.allocator, cloned) catch {
                    self.semaphore.mutex.unlock();
                    cloned.drop();
                    return .Pending;
                };
                self.registered = true;
            }
            self.semaphore.mutex.unlock();

            return .Pending;
        }
    };
};

// =================================================================================
//                                    TESTS
// =================================================================================

test "Mutex - basic lock and unlock" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var mutex = Mutex(i32).init(42, allocator);
    defer mutex.deinit();

    // Try lock should succeed
    var guard = mutex.tryLock().?;
    try testing.expectEqual(@as(i32, 42), guard.get().*);

    guard.get().* = 100;
    try testing.expectEqual(@as(i32, 100), guard.get().*);

    guard.unlock();

    // Should be unlocked now
    var guard2 = mutex.tryLock().?;
    try testing.expectEqual(@as(i32, 100), guard2.get().*);
    guard2.unlock();
}

test "Mutex - contention" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var mutex = Mutex(i32).init(0, allocator);
    defer mutex.deinit();

    var guard = mutex.tryLock().?;

    // Second try should fail
    try testing.expect(mutex.tryLock() == null);

    guard.unlock();

    // Now should succeed
    try testing.expect(mutex.tryLock() != null);
}

test "RwLock - multiple readers" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var rwlock = RwLock(i32).init(42, allocator);
    defer rwlock.deinit();

    var guard1 = rwlock.tryRead().?;
    var guard2 = rwlock.tryRead().?;

    try testing.expectEqual(@as(i32, 42), guard1.get().*);
    try testing.expectEqual(@as(i32, 42), guard2.get().*);

    guard1.deinit();
    guard2.deinit();
}

test "RwLock - exclusive writer" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var rwlock = RwLock(i32).init(42, allocator);
    defer rwlock.deinit();

    var write_guard = rwlock.tryWrite().?;

    // Can't get another write lock
    try testing.expect(rwlock.tryWrite() == null);

    // Can't get read lock while writing
    try testing.expect(rwlock.tryRead() == null);

    write_guard.get().* = 100;
    write_guard.deinit();

    // Now can read
    var read_guard = rwlock.tryRead().?;
    try testing.expectEqual(@as(i32, 100), read_guard.get().*);
    read_guard.deinit();
}

test "Semaphore - basic acquire and release" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var sem = Semaphore.init(allocator, 2);
    defer sem.deinit();

    try testing.expect(sem.tryAcquire());
    try testing.expect(sem.tryAcquire());
    try testing.expect(!sem.tryAcquire()); // Out of permits

    sem.release();
    try testing.expect(sem.tryAcquire()); // Now available
}
