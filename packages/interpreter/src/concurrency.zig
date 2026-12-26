// Thread-safe runtime concurrency primitives for the Home interpreter.
//
// Backed by real OS threads and futex-based synchronization from `threading`.
// Every spawned task runs inside its own isolated worker Interpreter arena so
// parallel threads contend on ZERO shared interpreter locks.

const std = @import("std");
const threading = @import("threading");
const value_mod = @import("value.zig");
const Value = value_mod.Value;

pub const page_alloc = std.heap.page_allocator;

/// Deep-clone a runtime `Value` into `dst_alloc`.
///
/// NOTE: Struct handles (`Mutex`, `RwLock`, `Semaphore`, `Sender`, `Receiver`,
/// `Runtime`, `JoinHandle`, `Arc`, `Atomic`) store their shared heap pointer
/// as an `Int` field (`__ptr` / `__task_ptr`), so cloning preserves handle
/// identity across OS threads while deep-copying all owned strings, arrays,
/// structs, maps, and closure captures.
const MAX_CLONE_DEPTH: usize = 64;

pub fn cloneValue(val: Value, dst_alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    return cloneValueDepth(val, dst_alloc, 0);
}

fn cloneValueDepth(val: Value, dst_alloc: std.mem.Allocator, depth: usize) std.mem.Allocator.Error!Value {
    if (depth >= MAX_CLONE_DEPTH) return error.OutOfMemory;
    return switch (val) {
        .Int, .Float, .Bool, .Void, .Range, .Function, .EnumType => val,
        .Reference => |r| Value{ .Reference = .{
            .var_name = try dst_alloc.dupe(u8, r.var_name),
            .is_mutable = r.is_mutable,
        } },
        .String => |s| Value{ .String = try dst_alloc.dupe(u8, s) },
        .Array => |items| blk: {
            const copy = try dst_alloc.alloc(Value, items.len);
            for (items, 0..) |item, i| {
                copy[i] = try cloneValueDepth(item, dst_alloc, depth + 1);
            }
            break :blk Value{ .Array = copy };
        },
        .Struct => |sv| blk: {
            var fields = std.StringHashMap(Value).init(dst_alloc);
            var it = sv.fields.iterator();
            while (it.next()) |entry| {
                const k = try dst_alloc.dupe(u8, entry.key_ptr.*);
                const v = try cloneValueDepth(entry.value_ptr.*, dst_alloc, depth + 1);
                try fields.put(k, v);
            }
            break :blk Value{ .Struct = .{
                .type_name = try dst_alloc.dupe(u8, sv.type_name),
                .fields = fields,
            } };
        },
        .Map => |mv| blk: {
            var entries = std.StringHashMap(Value).init(dst_alloc);
            var it = mv.entries.iterator();
            while (it.next()) |entry| {
                const k = try dst_alloc.dupe(u8, entry.key_ptr.*);
                const v = try cloneValueDepth(entry.value_ptr.*, dst_alloc, depth + 1);
                try entries.put(k, v);
            }
            break :blk Value{ .Map = .{ .entries = entries } };
        },
        .Closure => |cl| blk: {
            const pnames = try dst_alloc.alloc([]const u8, cl.param_names.len);
            for (cl.param_names, 0..) |p, i| pnames[i] = try dst_alloc.dupe(u8, p);
            const cnames = try dst_alloc.alloc([]const u8, cl.captured_names.len);
            const cvals = try dst_alloc.alloc(Value, cl.captured_values.len);
            for (cl.captured_names, 0..) |n, i| cnames[i] = try dst_alloc.dupe(u8, n);
            for (cl.captured_values, 0..) |v, i| cvals[i] = try cloneValueDepth(v, dst_alloc, depth + 1);
            break :blk Value{ .Closure = .{
                .param_names = pnames,
                .body_expr = cl.body_expr,
                .body_block = cl.body_block,
                .captured_names = cnames,
                .captured_values = cvals,
            } };
        },
        .Future => |fv| blk: {
            if (fv.resolved) |rp| {
                const slot = try dst_alloc.create(Value);
                slot.* = try cloneValueDepth(rp.*, dst_alloc, depth + 1);
                break :blk Value{ .Future = .{ .resolved = slot, .is_resolved = fv.is_resolved, .task = fv.task } };
            }
            break :blk Value{ .Future = .{ .resolved = null, .is_resolved = fv.is_resolved, .task = fv.task } };
        },
    };
}

/// Handle to a task executing on a real OS thread.
/// Reference-counted so concurrent `joinAndClone` and `joinAndDestroy` callers
/// never trigger a cross-thread UAF on `self.mutex`.
pub const SpawnedTask = struct {
    thread: ?threading.Thread = null,
    mutex: threading.Mutex,
    cond: threading.CondVar,
    done: std.atomic.Value(bool),
    ref_count: std.atomic.Value(usize),
    joined: bool = false,
    detached: bool = false,
    failed: bool = false,
    result: Value = Value.Void,
    result_arena: ?*std.heap.ArenaAllocator = null,

    pub fn create() !*SpawnedTask {
        const self = try page_alloc.create(SpawnedTask);
        errdefer page_alloc.destroy(self);
        self.* = .{
            .thread = null,
            .mutex = threading.Mutex.init() catch return error.OutOfMemory,
            .cond = threading.CondVar.init() catch return error.OutOfMemory,
            .done = std.atomic.Value(bool).init(false),
            .ref_count = std.atomic.Value(usize).init(1),
            .joined = false,
            .detached = false,
            .failed = false,
            .result = Value.Void,
            .result_arena = null,
        };
        return self;
    }

    pub fn retain(self: *SpawnedTask) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *SpawnedTask) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            if (self.result_arena) |arena| {
                arena.deinit();
                page_alloc.destroy(arena);
                self.result_arena = null;
            }
            self.cond.deinit();
            self.mutex.deinit();
            page_alloc.destroy(self);
        }
    }

    pub fn complete(self: *SpawnedTask, val: Value, arena: ?*std.heap.ArenaAllocator, failed: bool) void {
        self.mutex.lock() catch {};
        self.result = val;
        self.result_arena = arena;
        self.failed = failed;
        self.done.store(true, .release);
        self.cond.broadcast() catch {};
        self.mutex.unlock() catch {};
    }

    pub fn isComplete(self: *const SpawnedTask) bool {
        return self.done.load(.acquire);
    }

    /// Block until the OS thread completes, then clone the result into `dst_alloc`.
    /// Safe to call multiple times or concurrently with `joinAndDestroy`.
    pub fn joinAndClone(self: *SpawnedTask, dst_alloc: std.mem.Allocator) !Value {
        self.retain();
        defer self.release();

        var thread_to_join: ?threading.Thread = null;
        self.mutex.lock() catch {};
        if (!self.joined and !self.detached) {
            thread_to_join = self.thread;
            self.thread = null;
            self.joined = true;
        }
        self.mutex.unlock() catch {};

        if (thread_to_join) |t| {
            t.join() catch {};
        }

        self.mutex.lock() catch {};
        defer self.mutex.unlock() catch {};
        while (!self.done.load(.acquire)) {
            self.cond.wait(&self.mutex) catch break;
        }
        if (self.failed) return error.RuntimeError;
        return try cloneValue(self.result, dst_alloc);
    }

    pub fn detach(self: *SpawnedTask) void {
        var thread_to_detach: ?threading.Thread = null;
        self.mutex.lock() catch {};
        if (!self.joined and !self.detached) {
            thread_to_detach = self.thread;
            self.thread = null;
            self.detached = true;
        }
        self.mutex.unlock() catch {};
        if (thread_to_detach) |t| {
            t.detach() catch {};
        }
    }

    pub fn joinAndDestroy(self: *SpawnedTask) void {
        var thread_to_join: ?threading.Thread = null;
        var is_detached = false;
        self.mutex.lock() catch {};
        is_detached = self.detached;
        if (!self.joined and !self.detached) {
            thread_to_join = self.thread;
            self.thread = null;
            self.joined = true;
        }
        self.mutex.unlock() catch {};

        if (thread_to_join) |t| {
            t.join() catch {};
        }

        // Wait for the worker to signal completion even if another thread already
        // claimed `self.joined = true`, so the caller never frees the AST under a
        // still-running worker thread.
        if (!is_detached) {
            self.mutex.lock() catch {};
            while (!self.done.load(.acquire)) {
                self.cond.wait(&self.mutex) catch break;
            }
            self.mutex.unlock() catch {};
        }
        self.release();
    }
};

/// Thread-safe Mutex<T> box shared by pointer across OS threads.
pub const SharedMutex = struct {
    mutex: threading.Mutex,
    arena: std.heap.ArenaAllocator,
    value: Value,
    /// Backing capacity when `value == .Array`, avoiding O(N^2) arena copies on pushArray.
    array_cap: usize = 0,

    pub fn create(initial: Value) !*SharedMutex {
        const self = try page_alloc.create(SharedMutex);
        errdefer page_alloc.destroy(self);
        self.mutex = threading.Mutex.init() catch return error.OutOfMemory;
        errdefer self.mutex.deinit();
        self.arena = std.heap.ArenaAllocator.init(page_alloc);
        errdefer self.arena.deinit();
        self.value = try cloneValue(initial, self.arena.allocator());
        self.array_cap = if (self.value == .Array) self.value.Array.len else 0;
        return self;
    }

    pub fn deinit(self: *SharedMutex) void {
        self.arena.deinit();
        self.mutex.deinit();
        page_alloc.destroy(self);
    }

    pub fn lock(self: *SharedMutex) void {
        self.mutex.lock() catch {};
    }

    pub fn unlock(self: *SharedMutex) void {
        self.mutex.unlock() catch {};
    }

    pub fn getCloned(self: *SharedMutex, dst_alloc: std.mem.Allocator) !Value {
        self.mutex.lock() catch {};
        defer self.mutex.unlock() catch {};
        return try cloneValue(self.value, dst_alloc);
    }

    pub fn setValue(self: *SharedMutex, val: Value) !void {
        self.mutex.lock() catch {};
        defer self.mutex.unlock() catch {};
        var next_arena = std.heap.ArenaAllocator.init(page_alloc);
        errdefer next_arena.deinit();
        const cloned = try cloneValue(val, next_arena.allocator());
        self.arena.deinit();
        self.arena = next_arena;
        self.value = cloned;
        self.array_cap = if (self.value == .Array) self.value.Array.len else 0;
    }

    pub fn addInt(self: *SharedMutex, delta: i64) i64 {
        self.mutex.lock() catch {};
        defer self.mutex.unlock() catch {};
        if (self.value == .Int) {
            self.value = Value{ .Int = self.value.Int +% delta };
            return self.value.Int;
        }
        return 0;
    }

    pub fn pushArray(self: *SharedMutex, item: Value) !void {
        self.mutex.lock() catch {};
        defer self.mutex.unlock() catch {};
        if (self.value != .Array) return;
        const alloc = self.arena.allocator();
        const cloned_item = try cloneValue(item, alloc);
        const old = self.value.Array;
        if (old.len < self.array_cap) {
            const full_ptr = @constCast(old.ptr)[0 .. old.len + 1];
            full_ptr[old.len] = cloned_item;
            self.value = Value{ .Array = full_ptr };
        } else {
            const new_cap = @max(old.len * 2, 8);
            const buf = try alloc.alloc(Value, new_cap);
            @memcpy(buf[0..old.len], old);
            buf[old.len] = cloned_item;
            self.array_cap = new_cap;
            self.value = Value{ .Array = buf[0 .. old.len + 1] };
        }
    }
};

/// Thread-safe MPMC Channel shared between Sender<T> and Receiver<T>.
pub const SharedChannel = struct {
    mutex: threading.Mutex,
    not_empty: threading.CondVar,
    arena: std.heap.ArenaAllocator,
    queue: std.ArrayListUnmanaged(Value) = .empty,
    head: usize = 0,
    closed: bool = false,

    pub fn create() !*SharedChannel {
        const self = try page_alloc.create(SharedChannel);
        errdefer page_alloc.destroy(self);
        self.* = .{
            .mutex = threading.Mutex.init() catch return error.OutOfMemory,
            .not_empty = threading.CondVar.init() catch return error.OutOfMemory,
            .arena = std.heap.ArenaAllocator.init(page_alloc),
            .queue = .empty,
            .head = 0,
            .closed = false,
        };
        return self;
    }

    pub fn deinit(self: *SharedChannel) void {
        self.queue.deinit(page_alloc);
        self.arena.deinit();
        self.not_empty.deinit();
        self.mutex.deinit();
        page_alloc.destroy(self);
    }

    pub fn send(self: *SharedChannel, val: Value) !bool {
        self.mutex.lock() catch return false;
        defer self.mutex.unlock() catch {};
        if (self.closed) return false;
        const cloned = try cloneValue(val, self.arena.allocator());
        try self.queue.append(page_alloc, cloned);
        self.not_empty.signal() catch {};
        return true;
    }

    pub fn recv(self: *SharedChannel, dst_alloc: std.mem.Allocator) !?Value {
        self.mutex.lock() catch return null;
        defer self.mutex.unlock() catch {};
        while (self.head >= self.queue.items.len and !self.closed) {
            self.not_empty.wait(&self.mutex) catch break;
        }
        if (self.head >= self.queue.items.len) return null;
        const item = self.queue.items[self.head];
        self.head += 1;
        const out = try cloneValue(item, dst_alloc);
        if (self.head == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
            _ = self.arena.reset(.retain_capacity);
        } else if (self.head >= 1024 and self.head * 2 >= self.queue.items.len) {
            // Compact consumed prefix so queue memory stays bounded even under steady stream.
            const rem = self.queue.items.len - self.head;
            std.mem.copyForwards(Value, self.queue.items[0..rem], self.queue.items[self.head..]);
            self.queue.items.len = rem;
            self.head = 0;
        }
        return out;
    }

    pub fn close(self: *SharedChannel) void {
        self.mutex.lock() catch return;
        self.closed = true;
        self.not_empty.broadcast() catch {};
        self.mutex.unlock() catch {};
    }
};

/// Thread-safe Semaphore.
pub const SharedSemaphore = struct {
    sem: threading.Semaphore,

    pub fn create(initial: u32) !*SharedSemaphore {
        const self = try page_alloc.create(SharedSemaphore);
        errdefer page_alloc.destroy(self);
        self.sem = threading.Semaphore.init(initial) catch return error.OutOfMemory;
        return self;
    }

    pub fn deinit(self: *SharedSemaphore) void {
        self.sem.deinit();
        page_alloc.destroy(self);
    }

    pub fn acquire(self: *SharedSemaphore) void {
        self.sem.wait() catch {};
    }

    pub fn release(self: *SharedSemaphore) void {
        self.sem.post() catch {};
    }
};

/// Thread-safe Runtime task collector for `Runtime.new(n)` / `.spawn` / `.run`.
pub const SharedRuntime = struct {
    mutex: threading.Mutex,
    tasks: std.ArrayListUnmanaged(*SpawnedTask) = .empty,
    workers: i64,

    pub fn create(workers: i64) !*SharedRuntime {
        const self = try page_alloc.create(SharedRuntime);
        errdefer page_alloc.destroy(self);
        self.* = .{
            .mutex = threading.Mutex.init() catch return error.OutOfMemory,
            .tasks = .empty,
            .workers = if (workers <= 0) 4 else workers,
        };
        return self;
    }

    pub fn deinit(self: *SharedRuntime) void {
        self.tasks.deinit(page_alloc);
        self.mutex.deinit();
        page_alloc.destroy(self);
    }

    pub fn addTask(self: *SharedRuntime, task: *SpawnedTask) !void {
        self.mutex.lock() catch return;
        defer self.mutex.unlock() catch {};
        try self.tasks.append(page_alloc, task);
    }

    pub fn joinAll(self: *SharedRuntime, dst_alloc: std.mem.Allocator) !void {
        var list = std.ArrayListUnmanaged(*SpawnedTask).empty;
        defer list.deinit(page_alloc);

        self.mutex.lock() catch return;
        list = self.tasks;
        self.tasks = .empty;
        self.mutex.unlock() catch {};

        // Always join every spawned task before returning any error so no
        // worker threads are left running after teardown.
        var first_err: ?anyerror = null;
        for (list.items) |task| {
            _ = task.joinAndClone(dst_alloc) catch |err| {
                if (first_err == null) first_err = err;
            };
        }
        if (first_err) |err| return err;
    }
};
