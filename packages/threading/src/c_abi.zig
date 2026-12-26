// Home Programming Language - C ABI Threading & Multi-Core Executor Exports
//
// Exports the runtime symbols declared in `packages/threading/src/bindings/sync.home`
// plus MPMC channels, atomic reference counting (Arc), and a multi-core OS thread
// pool executor so both compiled Home binaries and FFI consumers share one
// thread-safe implementation backed by OS threads and futex/condvar parking.

const std = @import("std");
const Thread = @import("thread.zig").Thread;
const Mutex = @import("mutex.zig").Mutex;
const StaticMutex = @import("mutex.zig").StaticMutex;
const RwLock = @import("rwlock.zig").RwLock;
const CondVar = @import("condvar.zig").CondVar;
const Semaphore = @import("semaphore.zig").Semaphore;
const sync = @import("sync.zig");
const ThreadError = @import("errors.zig").ThreadError;

const c_allocator = std.heap.smp_allocator;

fn errorToCode(err: ThreadError) i32 {
    return switch (err) {
        ThreadError.ThreadCreationFailed => -1,
        ThreadError.ThreadJoinFailed => -2,
        ThreadError.ThreadDetachFailed => -3,
        ThreadError.ThreadNotFound, ThreadError.InvalidArgument => -4,
        ThreadError.ThreadDeadlock, ThreadError.RwLockDeadlock => -5,
        ThreadError.TimedOut, ThreadError.CondVarTimedOut => -6,
        ThreadError.MutexAlreadyLocked => -7,
        ThreadError.ResourceBusy => -8,
        ThreadError.MutexNotOwned => -9,
        ThreadError.OperationNotSupported => -10,
        else => -11,
    };
}

// ============================================================================
// Thread Management
// ============================================================================

const ThreadSlot = struct {
    id: i64,
    thread: Thread,
    active: bool,
};

const ThreadEntryFn = *const fn (usize) callconv(.c) void;

const ThreadRegistry = struct {
    lock: StaticMutex = .{},
    next_id: i64 = 1,
    slots: std.ArrayListUnmanaged(ThreadSlot) = .empty,

    fn register(self: *ThreadRegistry, thread: Thread) !i64 {
        self.lock.lock();
        defer self.lock.unlock();
        const id = self.next_id;
        self.next_id += 1;
        try self.slots.append(c_allocator, .{ .id = id, .thread = thread, .active = true });
        return id;
    }

    fn take(self: *ThreadRegistry, id: i64) ?Thread {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.slots.items, 0..) |*slot, idx| {
            if (slot.id == id and slot.active) {
                const t = slot.thread;
                _ = self.slots.swapRemove(idx);
                return t;
            }
        }
        return null;
    }
};

var g_threads: ThreadRegistry = .{};

fn runCThread(func_addr: usize, arg_ptr: usize) void {
    const func: ThreadEntryFn = @ptrFromInt(func_addr);
    func(arg_ptr);
}

pub export fn thread_spawn(func_ptr: usize, arg_ptr: usize) callconv(.c) i64 {
    if (func_ptr == 0) return -4;
    const t = Thread.spawn(c_allocator, runCThread, .{ func_ptr, arg_ptr }) catch |err| {
        return errorToCode(err);
    };
    return g_threads.register(t) catch {
        t.detach() catch {};
        return -1;
    };
}

pub export fn thread_join(thread_id: i64) callconv(.c) i32 {
    const t = g_threads.take(thread_id) orelse return -4;
    t.join() catch |err| return errorToCode(err);
    return 0;
}

pub export fn thread_detach(thread_id: i64) callconv(.c) i32 {
    const t = g_threads.take(thread_id) orelse return -4;
    t.detach() catch |err| return errorToCode(err);
    return 0;
}

pub export fn thread_current_id() callconv(.c) u64 {
    return @intCast(Thread.getCurrentId());
}

pub export fn thread_yield() callconv(.c) void {
    Thread.yield();
}

pub export fn thread_sleep_ns(nanoseconds: u64) callconv(.c) void {
    Thread.sleep(nanoseconds);
}

pub export fn thread_sleep_ms(milliseconds: u64) callconv(.c) void {
    Thread.sleep(milliseconds *| std.time.ns_per_ms);
}

pub export fn thread_sleep_s(seconds: u64) callconv(.c) void {
    Thread.sleep(seconds *| std.time.ns_per_s);
}

// ============================================================================
// Mutex
// ============================================================================

pub export fn mutex_create() callconv(.c) usize {
    const m = c_allocator.create(Mutex) catch return 0;
    m.* = Mutex.init() catch {
        c_allocator.destroy(m);
        return 0;
    };
    return @intFromPtr(m);
}

pub export fn mutex_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const m: *Mutex = @ptrFromInt(handle);
    m.deinit();
    c_allocator.destroy(m);
}

pub export fn mutex_lock(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const m: *Mutex = @ptrFromInt(handle);
    m.lock() catch |err| return errorToCode(err);
    return 0;
}

pub export fn mutex_try_lock(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const m: *Mutex = @ptrFromInt(handle);
    const ok = m.tryLock() catch |err| return errorToCode(err);
    return if (ok) 1 else 0;
}

pub export fn mutex_unlock(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const m: *Mutex = @ptrFromInt(handle);
    m.unlock() catch |err| return errorToCode(err);
    return 0;
}

// ============================================================================
// RwLock
// ============================================================================

pub export fn rwlock_create() callconv(.c) usize {
    const rw = c_allocator.create(RwLock) catch return 0;
    rw.* = RwLock.init() catch {
        c_allocator.destroy(rw);
        return 0;
    };
    return @intFromPtr(rw);
}

pub export fn rwlock_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const rw: *RwLock = @ptrFromInt(handle);
    rw.deinit();
    c_allocator.destroy(rw);
}

pub export fn rwlock_read_lock(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const rw: *RwLock = @ptrFromInt(handle);
    rw.lockRead() catch |err| return errorToCode(err);
    return 0;
}

pub export fn rwlock_read_unlock(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const rw: *RwLock = @ptrFromInt(handle);
    rw.unlockRead() catch |err| return errorToCode(err);
    return 0;
}

pub export fn rwlock_write_lock(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const rw: *RwLock = @ptrFromInt(handle);
    rw.lockWrite() catch |err| return errorToCode(err);
    return 0;
}

pub export fn rwlock_write_unlock(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const rw: *RwLock = @ptrFromInt(handle);
    rw.unlockWrite() catch |err| return errorToCode(err);
    return 0;
}

// ============================================================================
// Spinlock & TicketLock
// ============================================================================

pub export fn spinlock_create() callconv(.c) usize {
    const sl = c_allocator.create(sync.Spinlock) catch return 0;
    sl.* = sync.Spinlock.init();
    return @intFromPtr(sl);
}

pub export fn spinlock_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const sl: *sync.Spinlock = @ptrFromInt(handle);
    c_allocator.destroy(sl);
}

pub export fn spinlock_lock(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const sl: *sync.Spinlock = @ptrFromInt(handle);
    sl.lock();
}

pub export fn spinlock_try_lock(handle: usize) callconv(.c) i32 {
    if (handle == 0) return 0;
    const sl: *sync.Spinlock = @ptrFromInt(handle);
    return if (sl.tryLock()) 1 else 0;
}

pub export fn spinlock_unlock(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const sl: *sync.Spinlock = @ptrFromInt(handle);
    sl.unlock();
}

pub export fn spinlock_is_locked(handle: usize) callconv(.c) i32 {
    if (handle == 0) return 0;
    const sl: *const sync.Spinlock = @ptrFromInt(handle);
    return if (sl.isLocked()) 1 else 0;
}

pub export fn ticketlock_create() callconv(.c) usize {
    const tl = c_allocator.create(sync.TicketLock) catch return 0;
    tl.* = sync.TicketLock.init();
    return @intFromPtr(tl);
}

pub export fn ticketlock_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const tl: *sync.TicketLock = @ptrFromInt(handle);
    c_allocator.destroy(tl);
}

pub export fn ticketlock_lock(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const tl: *sync.TicketLock = @ptrFromInt(handle);
    tl.lock();
}

pub export fn ticketlock_unlock(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const tl: *sync.TicketLock = @ptrFromInt(handle);
    tl.unlock();
}

// ============================================================================
// CondVar
// ============================================================================

pub export fn condvar_create() callconv(.c) usize {
    const cv = c_allocator.create(CondVar) catch return 0;
    cv.* = CondVar.init() catch {
        c_allocator.destroy(cv);
        return 0;
    };
    return @intFromPtr(cv);
}

pub export fn condvar_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const cv: *CondVar = @ptrFromInt(handle);
    cv.deinit();
    c_allocator.destroy(cv);
}

pub export fn condvar_wait(cv_handle: usize, mutex_handle: usize) callconv(.c) i32 {
    if (cv_handle == 0 or mutex_handle == 0) return -4;
    const cv: *CondVar = @ptrFromInt(cv_handle);
    const m: *Mutex = @ptrFromInt(mutex_handle);
    cv.wait(m) catch |err| return errorToCode(err);
    return 0;
}

pub export fn condvar_wait_timeout(cv_handle: usize, mutex_handle: usize, timeout_ns: u64) callconv(.c) i32 {
    if (cv_handle == 0 or mutex_handle == 0) return -4;
    const cv: *CondVar = @ptrFromInt(cv_handle);
    const m: *Mutex = @ptrFromInt(mutex_handle);
    const signaled = cv.waitTimeout(m, timeout_ns) catch |err| return errorToCode(err);
    return if (signaled) 1 else 0;
}

pub export fn condvar_signal(cv_handle: usize) callconv(.c) void {
    if (cv_handle == 0) return;
    const cv: *CondVar = @ptrFromInt(cv_handle);
    cv.signal() catch {};
}

pub export fn condvar_broadcast(cv_handle: usize) callconv(.c) void {
    if (cv_handle == 0) return;
    const cv: *CondVar = @ptrFromInt(cv_handle);
    cv.broadcast() catch {};
}

// ============================================================================
// Semaphore
// ============================================================================

pub export fn semaphore_create(initial_count: u32) callconv(.c) usize {
    const sem = c_allocator.create(Semaphore) catch return 0;
    sem.* = Semaphore.init(initial_count) catch {
        c_allocator.destroy(sem);
        return 0;
    };
    return @intFromPtr(sem);
}

pub export fn semaphore_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const sem: *Semaphore = @ptrFromInt(handle);
    sem.deinit();
    c_allocator.destroy(sem);
}

pub export fn semaphore_wait(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const sem: *Semaphore = @ptrFromInt(handle);
    sem.wait() catch |err| return errorToCode(err);
    return 0;
}

pub export fn semaphore_try_wait(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const sem: *Semaphore = @ptrFromInt(handle);
    const ok = sem.tryWait() catch |err| return errorToCode(err);
    return if (ok) 1 else 0;
}

pub export fn semaphore_post(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const sem: *Semaphore = @ptrFromInt(handle);
    sem.post() catch |err| return errorToCode(err);
    return 0;
}

pub export fn semaphore_get_value(handle: usize) callconv(.c) i32 {
    if (handle == 0) return -4;
    const sem: *const Semaphore = @ptrFromInt(handle);
    return sem.getValue() catch |err| errorToCode(err);
}

// ============================================================================
// WaitGroup, Event, Latch
// ============================================================================

pub export fn waitgroup_create() callconv(.c) usize {
    const wg = c_allocator.create(sync.WaitGroup) catch return 0;
    wg.* = sync.WaitGroup.init();
    return @intFromPtr(wg);
}

pub export fn waitgroup_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const wg: *sync.WaitGroup = @ptrFromInt(handle);
    wg.deinit();
    c_allocator.destroy(wg);
}

pub export fn waitgroup_add(handle: usize, delta: i32) callconv(.c) void {
    if (handle == 0) return;
    const wg: *sync.WaitGroup = @ptrFromInt(handle);
    wg.add(delta);
}

pub export fn waitgroup_done(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const wg: *sync.WaitGroup = @ptrFromInt(handle);
    wg.done();
}

pub export fn waitgroup_wait(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const wg: *sync.WaitGroup = @ptrFromInt(handle);
    wg.wait();
}

const EventHandle = struct {
    is_manual: bool,
    manual: sync.ManualResetEvent,
    auto: sync.AutoResetEvent,
};

pub export fn event_create_manual(initial_state: i32) callconv(.c) usize {
    const ev = c_allocator.create(EventHandle) catch return 0;
    ev.* = .{
        .is_manual = true,
        .manual = sync.ManualResetEvent.init(initial_state != 0),
        .auto = sync.AutoResetEvent.init(false),
    };
    return @intFromPtr(ev);
}

pub export fn event_create_auto(initial_state: i32) callconv(.c) usize {
    const ev = c_allocator.create(EventHandle) catch return 0;
    ev.* = .{
        .is_manual = false,
        .manual = sync.ManualResetEvent.init(false),
        .auto = sync.AutoResetEvent.init(initial_state != 0),
    };
    return @intFromPtr(ev);
}

pub export fn event_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const ev: *EventHandle = @ptrFromInt(handle);
    ev.manual.deinit();
    ev.auto.deinit();
    c_allocator.destroy(ev);
}

pub export fn event_set(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const ev: *EventHandle = @ptrFromInt(handle);
    if (ev.is_manual) ev.manual.set() else ev.auto.set();
}

pub export fn event_reset(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const ev: *EventHandle = @ptrFromInt(handle);
    if (ev.is_manual) ev.manual.reset();
}

pub export fn event_wait(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const ev: *EventHandle = @ptrFromInt(handle);
    if (ev.is_manual) ev.manual.wait() else ev.auto.wait();
}

pub export fn event_wait_timeout(handle: usize, timeout_ns: u64) callconv(.c) i32 {
    if (handle == 0) return 0;
    const ev: *EventHandle = @ptrFromInt(handle);
    const ok = if (ev.is_manual) ev.manual.waitTimeout(timeout_ns) else ev.auto.waitTimeout(timeout_ns);
    return if (ok) 1 else 0;
}

pub export fn event_is_signaled(handle: usize) callconv(.c) i32 {
    if (handle == 0) return 0;
    const ev: *const EventHandle = @ptrFromInt(handle);
    if (ev.is_manual) return if (ev.manual.isSignaled()) 1 else 0;
    return 0;
}

pub export fn latch_create(count: u32) callconv(.c) usize {
    const l = c_allocator.create(sync.Latch) catch return 0;
    l.* = sync.Latch.init(count);
    return @intFromPtr(l);
}

pub export fn latch_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const l: *sync.Latch = @ptrFromInt(handle);
    l.deinit();
    c_allocator.destroy(l);
}

pub export fn latch_count_down(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const l: *sync.Latch = @ptrFromInt(handle);
    l.countDown();
}

pub export fn latch_wait(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const l: *sync.Latch = @ptrFromInt(handle);
    l.wait();
}

pub export fn latch_try_wait(handle: usize) callconv(.c) i32 {
    if (handle == 0) return 0;
    const l: *const sync.Latch = @ptrFromInt(handle);
    return if (l.isReady()) 1 else 0;
}

// ============================================================================
// Atomics
// ============================================================================

pub export fn atomic_load_i32(ptr: usize) callconv(.c) i32 {
    if (ptr == 0) return 0;
    const p: *const i32 = @ptrFromInt(ptr);
    return @atomicLoad(i32, p, .seq_cst);
}

pub export fn atomic_store_i32(ptr: usize, value: i32) callconv(.c) void {
    if (ptr == 0) return;
    const p: *i32 = @ptrFromInt(ptr);
    @atomicStore(i32, p, value, .seq_cst);
}

pub export fn atomic_add_i32(ptr: usize, delta: i32) callconv(.c) i32 {
    if (ptr == 0) return 0;
    const p: *i32 = @ptrFromInt(ptr);
    return @atomicRmw(i32, p, .Add, delta, .seq_cst);
}

pub export fn atomic_sub_i32(ptr: usize, delta: i32) callconv(.c) i32 {
    if (ptr == 0) return 0;
    const p: *i32 = @ptrFromInt(ptr);
    return @atomicRmw(i32, p, .Sub, delta, .seq_cst);
}

pub export fn atomic_exchange_i32(ptr: usize, value: i32) callconv(.c) i32 {
    if (ptr == 0) return 0;
    const p: *i32 = @ptrFromInt(ptr);
    return @atomicRmw(i32, p, .Xchg, value, .seq_cst);
}

pub export fn atomic_compare_exchange_i32(ptr: usize, expected: i32, desired: i32) callconv(.c) i32 {
    if (ptr == 0) return 0;
    const p: *i32 = @ptrFromInt(ptr);
    return if (@cmpxchgStrong(i32, p, expected, desired, .seq_cst, .seq_cst) == null) 1 else 0;
}

pub export fn atomic_load_i64(ptr: usize) callconv(.c) i64 {
    if (ptr == 0) return 0;
    const p: *const i64 = @ptrFromInt(ptr);
    return @atomicLoad(i64, p, .seq_cst);
}

pub export fn atomic_store_i64(ptr: usize, value: i64) callconv(.c) void {
    if (ptr == 0) return;
    const p: *i64 = @ptrFromInt(ptr);
    @atomicStore(i64, p, value, .seq_cst);
}

pub export fn atomic_add_i64(ptr: usize, delta: i64) callconv(.c) i64 {
    if (ptr == 0) return 0;
    const p: *i64 = @ptrFromInt(ptr);
    return @atomicRmw(i64, p, .Add, delta, .seq_cst);
}

pub export fn atomic_sub_i64(ptr: usize, delta: i64) callconv(.c) i64 {
    if (ptr == 0) return 0;
    const p: *i64 = @ptrFromInt(ptr);
    return @atomicRmw(i64, p, .Sub, delta, .seq_cst);
}

pub export fn atomic_exchange_i64(ptr: usize, value: i64) callconv(.c) i64 {
    if (ptr == 0) return 0;
    const p: *i64 = @ptrFromInt(ptr);
    return @atomicRmw(i64, p, .Xchg, value, .seq_cst);
}

pub export fn atomic_compare_exchange_i64(ptr: usize, expected: i64, desired: i64) callconv(.c) i32 {
    if (ptr == 0) return 0;
    const p: *i64 = @ptrFromInt(ptr);
    return if (@cmpxchgStrong(i64, p, expected, desired, .seq_cst, .seq_cst) == null) 1 else 0;
}

pub export fn atomic_flag_test_and_set(ptr: usize) callconv(.c) i32 {
    if (ptr == 0) return 0;
    const p: *u8 = @ptrFromInt(ptr);
    return if (@atomicRmw(u8, p, .Xchg, 1, .acq_rel) != 0) 1 else 0;
}

pub export fn atomic_flag_clear(ptr: usize) callconv(.c) void {
    if (ptr == 0) return;
    const p: *u8 = @ptrFromInt(ptr);
    @atomicStore(u8, p, 0, .release);
}

// ============================================================================
// MPMC Channel (Mutex + CondVar backed)
// ============================================================================

const Channel = struct {
    mutex: Mutex,
    not_empty: CondVar,
    not_full: CondVar,
    queue: std.ArrayListUnmanaged(i64) = .empty,
    head: usize = 0,
    capacity: usize, // 0 = unbounded
    closed: bool = false,
};

pub export fn channel_create(capacity: usize) callconv(.c) usize {
    const ch = c_allocator.create(Channel) catch return 0;
    ch.* = .{
        .mutex = Mutex.init() catch {
            c_allocator.destroy(ch);
            return 0;
        },
        .not_empty = CondVar.init() catch {
            c_allocator.destroy(ch);
            return 0;
        },
        .not_full = CondVar.init() catch {
            c_allocator.destroy(ch);
            return 0;
        },
        .capacity = capacity,
    };
    return @intFromPtr(ch);
}

pub export fn channel_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const ch: *Channel = @ptrFromInt(handle);
    ch.queue.deinit(c_allocator);
    ch.not_empty.deinit();
    ch.not_full.deinit();
    ch.mutex.deinit();
    c_allocator.destroy(ch);
}

pub export fn channel_send(handle: usize, value: i64) callconv(.c) i32 {
    if (handle == 0) return -4;
    const ch: *Channel = @ptrFromInt(handle);
    ch.mutex.lock() catch return -10;
    defer ch.mutex.unlock() catch {};

    while (!ch.closed and ch.capacity > 0 and (ch.queue.items.len - ch.head) >= ch.capacity) {
        ch.not_full.wait(&ch.mutex) catch return -10;
    }
    if (ch.closed) return -10;
    ch.queue.append(c_allocator, value) catch return -1;
    ch.not_empty.signal() catch {};
    return 0;
}

pub export fn channel_recv(handle: usize, out_value: *i64) callconv(.c) i32 {
    if (handle == 0) return -4;
    const ch: *Channel = @ptrFromInt(handle);
    ch.mutex.lock() catch return -10;
    defer ch.mutex.unlock() catch {};

    while (ch.head >= ch.queue.items.len and !ch.closed) {
        ch.not_empty.wait(&ch.mutex) catch return -10;
    }
    if (ch.head >= ch.queue.items.len) return -7; // closed & empty
    out_value.* = ch.queue.items[ch.head];
    ch.head += 1;
    if (ch.head == ch.queue.items.len) {
        ch.queue.clearRetainingCapacity();
        ch.head = 0;
    } else if (ch.head >= 64 and ch.head * 2 >= ch.queue.items.len) {
        const remaining = ch.queue.items.len - ch.head;
        std.mem.copyForwards(i64, ch.queue.items[0..remaining], ch.queue.items[ch.head..]);
        ch.queue.items.len = remaining;
        ch.head = 0;
    }
    ch.not_full.signal() catch {};
    return 0;
}

pub export fn channel_close(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const ch: *Channel = @ptrFromInt(handle);
    ch.mutex.lock() catch return;
    ch.closed = true;
    ch.not_empty.broadcast() catch {};
    ch.not_full.broadcast() catch {};
    ch.mutex.unlock() catch {};
}

// ============================================================================
// Arc (Atomic Reference Counted Cell)
// ============================================================================

const ArcBox = struct {
    strong: std.atomic.Value(usize),
    value: i64,
};

pub export fn arc_create(value: i64) callconv(.c) usize {
    const box = c_allocator.create(ArcBox) catch return 0;
    box.* = .{
        .strong = std.atomic.Value(usize).init(1),
        .value = value,
    };
    return @intFromPtr(box);
}

pub export fn arc_clone(handle: usize) callconv(.c) usize {
    if (handle == 0) return 0;
    const box: *ArcBox = @ptrFromInt(handle);
    _ = box.strong.fetchAdd(1, .monotonic);
    return handle;
}

pub export fn arc_release(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const box: *ArcBox = @ptrFromInt(handle);
    if (box.strong.fetchSub(1, .acq_rel) == 1) {
        c_allocator.destroy(box);
    }
}

pub export fn arc_get(handle: usize) callconv(.c) i64 {
    if (handle == 0) return 0;
    const box: *const ArcBox = @ptrFromInt(handle);
    return box.value;
}

pub export fn arc_strong_count(handle: usize) callconv(.c) usize {
    if (handle == 0) return 0;
    const box: *const ArcBox = @ptrFromInt(handle);
    return box.strong.load(.acquire);
}

// ============================================================================
// Multi-Core OS Thread Pool Executor
// ============================================================================

pub const ExecutorTaskFn = *const fn (usize) callconv(.c) i64;
pub const NativePollFn = *const fn (*anyopaque) callconv(.c) void;

/// Native async Future header matching `packages/codegen/src/native_codegen.zig`
/// (STATE_OFF_READY=0, STATE_OFF_POLL_FN=8, STATE_OFF_RESUME_PT=16, STATE_OFF_RESULT=24).
pub const NativeFutureHeader = extern struct {
    ready: u64,
    poll_fn: usize,
    resume_pt: u64,
    result: i64,
};

const ExecutorTask = struct {
    func: ExecutorTaskFn,
    arg: usize,
    mutex: Mutex,
    done_cv: CondVar,
    completed: bool = false,
    result: i64 = 0,
    refs: std.atomic.Value(u32) = .init(2),

    fn release(self: *ExecutorTask) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.done_cv.deinit();
            self.mutex.deinit();
            c_allocator.destroy(self);
        }
    }
};

const Executor = struct {
    mutex: Mutex,
    has_work: CondVar,
    queue: std.ArrayListUnmanaged(*ExecutorTask) = .empty,
    head: usize = 0,
    shutdown: bool = false,
    workers: []Thread,

    fn workerLoop(self: *Executor) void {
        while (true) {
            self.mutex.lock() catch return;
            while (self.head >= self.queue.items.len and !self.shutdown) {
                self.has_work.wait(&self.mutex) catch {
                    self.mutex.unlock() catch {};
                    return;
                };
            }
            if (self.head >= self.queue.items.len and self.shutdown) {
                self.mutex.unlock() catch {};
                return;
            }
            const task = self.queue.items[self.head];
            self.head += 1;
            if (self.head == self.queue.items.len) {
                self.queue.clearRetainingCapacity();
                self.head = 0;
            } else if (self.head >= 64 and self.head * 2 >= self.queue.items.len) {
                const remaining = self.queue.items.len - self.head;
                std.mem.copyForwards(*ExecutorTask, self.queue.items[0..remaining], self.queue.items[self.head..]);
                self.queue.items.len = remaining;
                self.head = 0;
            }
            self.mutex.unlock() catch {};

            const res = task.func(task.arg);
            task.mutex.lock() catch {
                task.release();
                continue;
            };
            task.result = res;
            task.completed = true;
            task.done_cv.broadcast() catch {};
            task.mutex.unlock() catch {};
            task.release();
        }
    }
};

pub export fn executor_create(num_workers: u32) callconv(.c) usize {
    const count: usize = if (num_workers == 0)
        @max(@as(usize, 1), std.Thread.getCpuCount() catch 4)
    else
        @intCast(num_workers);

    const exec = c_allocator.create(Executor) catch return 0;
    const workers = c_allocator.alloc(Thread, count) catch {
        c_allocator.destroy(exec);
        return 0;
    };
    exec.* = .{
        .mutex = Mutex.init() catch {
            c_allocator.free(workers);
            c_allocator.destroy(exec);
            return 0;
        },
        .has_work = CondVar.init() catch {
            c_allocator.free(workers);
            c_allocator.destroy(exec);
            return 0;
        },
        .workers = workers,
    };

    var spawned: usize = 0;
    while (spawned < count) : (spawned += 1) {
        exec.workers[spawned] = Thread.spawn(c_allocator, Executor.workerLoop, .{exec}) catch {
            exec.mutex.lock() catch {};
            exec.shutdown = true;
            exec.has_work.broadcast() catch {};
            exec.mutex.unlock() catch {};
            for (exec.workers[0..spawned]) |w| w.join() catch {};
            exec.has_work.deinit();
            exec.mutex.deinit();
            c_allocator.free(workers);
            c_allocator.destroy(exec);
            return 0;
        };
    }
    return @intFromPtr(exec);
}

pub export fn executor_destroy(handle: usize) callconv(.c) void {
    if (handle == 0) return;
    const exec: *Executor = @ptrFromInt(handle);
    exec.mutex.lock() catch {};
    exec.shutdown = true;
    exec.has_work.broadcast() catch {};
    exec.mutex.unlock() catch {};
    for (exec.workers) |w| w.join() catch {};
    exec.queue.deinit(c_allocator);
    exec.has_work.deinit();
    exec.mutex.deinit();
    c_allocator.free(exec.workers);
    c_allocator.destroy(exec);
}

pub export fn executor_spawn(exec_handle: usize, func_ptr: usize, arg: usize) callconv(.c) usize {
    if (exec_handle == 0 or func_ptr == 0) return 0;
    const exec: *Executor = @ptrFromInt(exec_handle);
    const task = c_allocator.create(ExecutorTask) catch return 0;
    task.* = .{
        .func = @ptrFromInt(func_ptr),
        .arg = arg,
        .mutex = Mutex.init() catch {
            c_allocator.destroy(task);
            return 0;
        },
        .done_cv = CondVar.init() catch {
            c_allocator.destroy(task);
            return 0;
        },
    };
    exec.mutex.lock() catch {
        task.done_cv.deinit();
        task.mutex.deinit();
        c_allocator.destroy(task);
        return 0;
    };
    if (exec.shutdown) {
        exec.mutex.unlock() catch {};
        task.done_cv.deinit();
        task.mutex.deinit();
        c_allocator.destroy(task);
        return 0;
    }
    exec.queue.append(c_allocator, task) catch {
        exec.mutex.unlock() catch {};
        task.done_cv.deinit();
        task.mutex.deinit();
        c_allocator.destroy(task);
        return 0;
    };
    exec.has_work.signal() catch {};
    exec.mutex.unlock() catch {};
    return @intFromPtr(task);
}

pub export fn executor_join(task_handle: usize) callconv(.c) i64 {
    if (task_handle == 0) return 0;
    const task: *ExecutorTask = @ptrFromInt(task_handle);
    task.mutex.lock() catch {
        task.release();
        return 0;
    };
    while (!task.completed) {
        task.done_cv.wait(&task.mutex) catch break;
    }
    const res = task.result;
    task.mutex.unlock() catch {};
    task.release();
    return res;
}

/// Drive a native future header to completion with progressive backoff
/// (yield -> short park) instead of 100% CPU busy-polling.
pub export fn home_executor_block_on(future_ptr: usize) callconv(.c) i64 {
    if (future_ptr == 0) return 0;
    const fut: *NativeFutureHeader = @ptrFromInt(future_ptr);
    var polls: u32 = 0;
    while (true) {
        if (fut.poll_fn != 0) {
            const poll: NativePollFn = @ptrFromInt(fut.poll_fn);
            poll(@ptrCast(fut));
        }
        if (@atomicLoad(u64, &fut.ready, .acquire) != 0) {
            return fut.result;
        }
        polls += 1;
        if (polls <= 8) {
            Thread.yield();
        } else {
            Thread.sleep(50_000); // 50us park instead of spinning CPU
        }
    }
}

// ============================================================================
// Tests
// ============================================================================

test "c_abi exports thread_spawn, mutex, condvar, channel, arc, and multi-core executor" {
    const testing = std.testing;

    // 1. Mutex + 8 OS threads via thread_spawn / thread_join
    const Shared = struct {
        mtx: usize,
        sum: i64,
    };
    const Worker = struct {
        fn run(arg: usize) callconv(.c) void {
            const shared: *Shared = @ptrFromInt(arg);
            var local: i64 = 0;
            var i: i64 = 1;
            while (i <= 1000) : (i += 1) local += i;
            _ = mutex_lock(shared.mtx);
            shared.sum += local;
            _ = mutex_unlock(shared.mtx);
        }
    };

    const mtx = mutex_create();
    defer mutex_destroy(mtx);
    try testing.expect(mtx != 0);

    var shared = Shared{ .mtx = mtx, .sum = 0 };
    var tids: [8]i64 = undefined;
    for (&tids) |*tid| {
        tid.* = thread_spawn(@intFromPtr(&Worker.run), @intFromPtr(&shared));
        try testing.expect(tid.* > 0);
    }
    for (tids) |tid| {
        try testing.expectEqual(@as(i32, 0), thread_join(tid));
    }
    try testing.expectEqual(@as(i64, 8 * 500_500), shared.sum);

    // 2. MPMC Channel
    const ch = channel_create(4);
    defer channel_destroy(ch);
    try testing.expectEqual(@as(i32, 0), channel_send(ch, 42));
    try testing.expectEqual(@as(i32, 0), channel_send(ch, 99));
    channel_close(ch);
    var v1: i64 = 0;
    var v2: i64 = 0;
    var v3: i64 = 0;
    try testing.expectEqual(@as(i32, 0), channel_recv(ch, &v1));
    try testing.expectEqual(@as(i32, 0), channel_recv(ch, &v2));
    try testing.expectEqual(@as(i32, -7), channel_recv(ch, &v3));
    try testing.expectEqual(@as(i64, 42), v1);
    try testing.expectEqual(@as(i64, 99), v2);

    // 3. Arc
    const a1 = arc_create(1234);
    const a2 = arc_clone(a1);
    try testing.expectEqual(@as(usize, 2), arc_strong_count(a1));
    try testing.expectEqual(@as(i64, 1234), arc_get(a2));
    arc_release(a2);
    try testing.expectEqual(@as(usize, 1), arc_strong_count(a1));
    arc_release(a1);

    // 4. Multi-core executor
    const ExecWorker = struct {
        fn square(arg: usize) callconv(.c) i64 {
            const x: i64 = @intCast(arg);
            return x * x;
        }
    };
    const exec = executor_create(4);
    defer executor_destroy(exec);
    try testing.expect(exec != 0);

    var tasks: [8]usize = undefined;
    for (&tasks, 0..) |*t, idx| {
        t.* = executor_spawn(exec, @intFromPtr(&ExecWorker.square), idx + 1);
        try testing.expect(t.* != 0);
    }
    var total: i64 = 0;
    for (tasks) |t| total += executor_join(t);
    try testing.expectEqual(@as(i64, 204), total); // 1+4+9+16+25+36+49+64
}
