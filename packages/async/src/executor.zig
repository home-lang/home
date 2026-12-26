const std = @import("std");
const async_runtime = @import("async_runtime.zig");

/// Multi-threaded async executor with work-stealing
pub const Executor = struct {
    allocator: std.mem.Allocator,
    worker_threads: []std.Thread,
    workers_started: usize,
    task_queues: []TaskQueue,
    global_queue: TaskQueue,
    num_workers: usize,
    running: std.atomic.Value(bool),
    parker: Parker,

    pub fn init(allocator: std.mem.Allocator, num_workers: usize) !Executor {
        const actual_workers = if (num_workers == 0)
            try std.Thread.getCpuCount()
        else
            num_workers;

        const worker_threads = try allocator.alloc(std.Thread, actual_workers);
        errdefer allocator.free(worker_threads);
        const task_queues = try allocator.alloc(TaskQueue, actual_workers);
        errdefer allocator.free(task_queues);

        var initialized_queues: usize = 0;
        errdefer {
            for (task_queues[0..initialized_queues]) |*q| q.deinit();
        }
        for (task_queues) |*queue| {
            queue.* = try TaskQueue.init(allocator);
            initialized_queues += 1;
        }

        const global_queue = try TaskQueue.init(allocator);

        return .{
            .allocator = allocator,
            .worker_threads = worker_threads,
            .workers_started = 0,
            .task_queues = task_queues,
            .global_queue = global_queue,
            .num_workers = actual_workers,
            .running = std.atomic.Value(bool).init(false),
            .parker = Parker.init(),
        };
    }

    pub fn deinit(self: *Executor) void {
        self.running.store(false, .release);
        self.parker.shutdown();

        // Wait only for worker threads that were actually spawned
        for (self.worker_threads[0..self.workers_started]) |thread| {
            thread.join();
        }
        self.workers_started = 0;

        self.allocator.free(self.worker_threads);

        for (self.task_queues) |*queue| {
            queue.deinit();
        }
        self.allocator.free(self.task_queues);

        self.global_queue.deinit();
        self.parker.deinit();
    }

    /// Spawn a new async task
    pub fn spawn(self: *Executor, comptime F: type, func: F, args: anytype) !void {
        const task = try self.allocator.create(async_runtime.Task);
        task.* = async_runtime.Task{
            .id = @atomicRmw(u64, &task_id_counter, .Add, 1, .monotonic),
            .state = .Pending,
            .poll_fn = wrapFunction(F, func, args),
            .data = null,
        };

        // Add to global queue
        try self.global_queue.push(task);
        self.parker.unpark();
    }

    /// Start the executor
    pub fn run(self: *Executor) !void {
        self.running.store(true, .release);

        // Spawn worker threads, tracking count so deinit never joins undefined threads
        self.workers_started = 0;
        for (self.worker_threads, 0..) |*thread, i| {
            const worker_id = i;
            thread.* = std.Thread.spawn(.{}, workerLoop, .{ self, worker_id }) catch |err| {
                self.running.store(false, .release);
                self.parker.shutdown();
                return err;
            };
            self.workers_started += 1;
        }

        // Main thread also participates in work
        try self.workerLoop(0);
    }

    /// Worker thread loop
    fn workerLoop(self: *Executor, worker_id: usize) !void {
        const local_queue = &self.task_queues[worker_id];

        while (self.running.load(.acquire)) {
            // Try to get task from local queue
            if (local_queue.pop()) |task| {
                try self.executeTask(task);
                continue;
            }

            // Try to steal from global queue
            if (self.global_queue.pop()) |task| {
                try self.executeTask(task);
                continue;
            }

            // Try to steal from other workers
            var stolen = false;
            for (self.task_queues, 0..) |*other_queue, i| {
                if (i == worker_id) continue;

                if (other_queue.steal()) |task| {
                    try self.executeTask(task);
                    stolen = true;
                    break;
                }
            }

            if (stolen) continue;

            // No work available, park the thread
            self.parker.park();
        }
    }

    /// Execute a single task
    fn executeTask(self: *Executor, task: *async_runtime.Task) !void {
        _ = self;

        if (task.state == .Completed or task.state == .Failed) {
            return;
        }

        task.poll() catch |err| {
            task.state = .Failed;
            std.log.err("Task {} failed: {}", .{ task.id, err });
        };
    }

    fn wrapFunction(comptime F: type, func: F, args: anytype) *const fn (*async_runtime.Task) anyerror!void {
        // Use comptime to generate a specialized poll function that captures
        // the function type and calls it when the task is polled.
        return struct {
            fn poll(task: *async_runtime.Task) anyerror!void {
                _ = task;
                // Call the wrapped function with its original arguments.
                const result = @call(.auto, func, args);
                // If the function returns an error, propagate it.
                if (@typeInfo(@TypeOf(result)) == .error_union) {
                    _ = result catch |err| return err;
                }
            }
        }.poll;
    }
};

var task_id_counter: u64 = 0;

/// Thread-safe work-stealing task deque (mutex-synchronized to prevent
/// MPMC races on global_queue and UAF between concurrent steal and grow).
pub const TaskQueue = struct {
    allocator: std.mem.Allocator,
    buffer: []?*async_runtime.Task,
    capacity: usize,
    top: usize,
    bottom: usize,
    mutex: std.Thread.Mutex,

    const INITIAL_CAPACITY = 256;

    pub fn init(allocator: std.mem.Allocator) !TaskQueue {
        const buffer = try allocator.alloc(?*async_runtime.Task, INITIAL_CAPACITY);
        @memset(buffer, null);

        return .{
            .allocator = allocator,
            .buffer = buffer,
            .capacity = INITIAL_CAPACITY,
            .top = 0,
            .bottom = 0,
            .mutex = std.Thread.Mutex{},
        };
    }

    pub fn deinit(self: *TaskQueue) void {
        self.allocator.free(self.buffer);
    }

    /// Push task to bottom
    pub fn push(self: *TaskQueue, task: *async_runtime.Task) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.bottom - self.top >= self.capacity) {
            try self.growLocked();
        }

        const idx = self.bottom % self.capacity;
        self.buffer[idx] = task;
        self.bottom += 1;
    }

    /// Pop task from bottom
    pub fn pop(self: *TaskQueue) ?*async_runtime.Task {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.bottom <= self.top) return null;

        self.bottom -= 1;
        const idx = self.bottom % self.capacity;
        const task = self.buffer[idx];
        self.buffer[idx] = null;
        return task;
    }

    /// Steal task from top (thief threads)
    pub fn steal(self: *TaskQueue) ?*async_runtime.Task {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.top >= self.bottom) return null;

        const idx = self.top % self.capacity;
        const task = self.buffer[idx];
        self.buffer[idx] = null;
        self.top += 1;
        return task;
    }

    fn growLocked(self: *TaskQueue) !void {
        const new_capacity = std.math.mul(usize, self.capacity, 2) catch return error.OutOfMemory;
        const new_buffer = try self.allocator.alloc(?*async_runtime.Task, new_capacity);
        @memset(new_buffer, null);

        for (self.top..self.bottom) |i| {
            const old_idx = i % self.capacity;
            const new_idx = i % new_capacity;
            new_buffer[new_idx] = self.buffer[old_idx];
        }

        self.allocator.free(self.buffer);
        self.buffer = new_buffer;
        self.capacity = new_capacity;
    }
};

/// Parker for thread parking/unparking
pub const Parker = struct {
    mutex: std.Thread.Mutex,
    condvar: std.Thread.Condition,
    parked_count: std.atomic.Value(usize),
    pending_unparks: usize,
    closed: bool,

    pub fn init() Parker {
        return .{
            .mutex = std.Thread.Mutex{},
            .condvar = std.Thread.Condition{},
            .parked_count = std.atomic.Value(usize).init(0),
            .pending_unparks = 0,
            .closed = false,
        };
    }

    pub fn deinit(self: *Parker) void {
        _ = self;
    }

    pub fn park(self: *Parker) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.closed) return;
        if (self.pending_unparks > 0) {
            self.pending_unparks -= 1;
            return;
        }

        _ = self.parked_count.fetchAdd(1, .monotonic);
        self.condvar.wait(&self.mutex);
        _ = self.parked_count.fetchSub(1, .monotonic);
    }

    pub fn unpark(self: *Parker) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.parked_count.load(.monotonic) > 0) {
            self.condvar.signal();
        } else {
            self.pending_unparks +|= 1;
        }
    }

    pub fn unpark_all(self: *Parker) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.condvar.broadcast();
    }

    pub fn shutdown(self: *Parker) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.closed = true;
        self.condvar.broadcast();
    }
};

/// Async channel for communication between tasks
pub fn Channel(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        buffer: std.ArrayList(T),
        senders: usize,
        receivers: usize,
        mutex: std.Thread.Mutex,
        not_empty: std.Thread.Condition,
        not_full: std.Thread.Condition,
        capacity: usize,
        closed: bool,

        pub fn init(allocator: std.mem.Allocator, capacity: usize) Self {
            return .{
                .allocator = allocator,
                .buffer = std.ArrayList(T).init(allocator),
                .senders = 0,
                .receivers = 0,
                .mutex = std.Thread.Mutex{},
                .not_empty = std.Thread.Condition{},
                .not_full = std.Thread.Condition{},
                .capacity = capacity,
                .closed = false,
            };
        }

        pub fn deinit(self: *Self) void {
            self.buffer.deinit();
        }

        pub fn send(self: *Self, value: T) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            while (self.buffer.items.len >= self.capacity and !self.closed) {
                self.not_full.wait(&self.mutex);
            }

            if (self.closed) {
                return error.ChannelClosed;
            }

            try self.buffer.append(value);
            self.not_empty.signal();
        }

        pub fn recv(self: *Self) !T {
            self.mutex.lock();
            defer self.mutex.unlock();

            while (self.buffer.items.len == 0 and !self.closed) {
                self.not_empty.wait(&self.mutex);
            }

            if (self.buffer.items.len == 0 and self.closed) {
                return error.ChannelClosed;
            }

            const value = self.buffer.orderedRemove(0);
            self.not_full.signal();
            return value;
        }

        pub fn close(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();

            self.closed = true;
            self.not_empty.broadcast();
            self.not_full.broadcast();
        }
    };
}
