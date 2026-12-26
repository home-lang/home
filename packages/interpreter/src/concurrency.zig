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
pub fn cloneValue(val: Value, dst_alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    return switch (val) {
        .Int, .Float, .Bool, .Void, .Range, .Function, .EnumType, .Reference => val,
        .String => |s| Value{ .String = try dst_alloc.dupe(u8, s) },
        .Array => |items| blk: {
            const copy = try dst_alloc.alloc(Value, items.len);
            for (items, 0..) |item, i| {
                copy[i] = try cloneValue(item, dst_alloc);
            }
            break :blk Value{ .Array = copy };
        },
        .Struct => |sv| blk: {
            var fields = std.StringHashMap(Value).init(dst_alloc);
            var it = sv.fields.iterator();
            while (it.next()) |entry| {
                const k = try dst_alloc.dupe(u8, entry.key_ptr.*);
                const v = try cloneValue(entry.value_ptr.*, dst_alloc);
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
                const v = try cloneValue(entry.value_ptr.*, dst_alloc);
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
            for (cl.captured_values, 0..) |v, i| cvals[i] = try cloneValue(v, dst_alloc);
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
                slot.* = try cloneValue(rp.*, dst_alloc);
                break :blk Value{ .Future = .{ .resolved = slot, .is_resolved = fv.is_resolved, .task = fv.task } };
            }
            break :blk Value{ .Future = .{ .resolved = null, .is_resolved = fv.is_resolved, .task = fv.task } };
        },
    };
}

/// Handle to a task executing on a real OS thread.
pub const SpawnedTask = struct {
    thread: ?threading.Thread = null,
    mutex: threading.Mutex,
    cond: threading.CondVar,
    done: std.atomic.Value(bool),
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
            .joined = false,
            .detached = false,
            .failed = false,
            .result = Value.Void,
            .result_arena = null,
        };
        return self;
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
    /// Safe to call multiple times (subsequent calls return the cached result).
    pub fn joinAndClone(self: *SpawnedTask, dst_alloc: std.mem.Allocator) !Value {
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
        if (self.detached) {
            // Detached thread may still reference this struct; skip free.
            return;
        }
        if (self.result_arena) |arena| {
            arena.deinit();
            page_alloc.destroy(arena);
            self.result_arena = null;
        }
        self.cond.deinit();
        self.mutex.deinit();
        page_alloc.destroy(self);
    }
};

/// Thread-safe Mutex<T> box shared by pointer across OS threads.
pub const SharedMutex = struct {
    mutex: threading.Mutex,
    arena: std.heap.ArenaAllocator,
    value: Value,

    pub fn create(initial: Value) !*SharedMutex {
        const self = try page_alloc.create(SharedMutex);
        errdefer page_alloc.destroy(self);
        self.mutex = threading.Mutex.init() catch return error.OutOfMemory;
        self.arena = std.heap.ArenaAllocator.init(page_alloc);
        self.value = try cloneValue(initial, self.arena.allocator());
        return self;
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
    }

    pub fn addInt(self: *SharedMutex, delta: i64) i64 {
        self.mutex.lock() catch {};
        defer self.mutex.unlock() catch {};
        if (self.value == .Int) {
            self.value = Value{ .Int = self.value.Int + delta };
            return self.value.Int;
        }
        return 0;
    }

    pub fn pushArray(self: *SharedMutex, item: Value) !void {
        self.mutex.lock() catch {};
        defer self.mutex.unlock() catch {};
        const alloc = self.arena.allocator();
        const cloned_item = try cloneValue(item, alloc);
        if (self.value == .Array) {
            const old = self.value.Array;
            const next = try alloc.alloc(Value, old.len + 1);
            @memcpy(next[0..old.len], old);
            next[old.len] = cloned_item;
            self.value = Value{ .Array = next };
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

        for (list.items) |task| {
            _ = try task.joinAndClone(dst_alloc);
        }
    }
};
