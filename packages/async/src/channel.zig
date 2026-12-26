const std = @import("std");
const future_mod = @import("future.zig");
const Future = future_mod.Future;
const PollResult = future_mod.PollResult;
const Context = future_mod.Context;
const Waker = future_mod.Waker;

/// Errors that can occur when sending to a channel
pub const SendError = error{
    /// Channel is closed
    Closed,
    /// Channel is full (for bounded channels)
    Full,
};

/// Errors that can occur when receiving from a channel
pub const RecvError = error{
    /// Channel is closed and empty
    Closed,
};

/// An async multi-producer, multi-consumer channel
///
/// Allows sending values between async tasks without blocking.
pub fn Channel(comptime T: type) type {
    return struct {
        const Self = @This();

        const Node = struct {
            value: T,
            next: ?*Node,
        };

        allocator: std.mem.Allocator,
        /// Queue of values (protected by `mutex`)
        head: ?*Node,
        tail: ?*Node,
        /// List of waiting senders (owned cloned Wakers, protected by `mutex`)
        send_waiters: std.ArrayList(Waker),
        /// List of waiting receivers (owned cloned Wakers, protected by `mutex`)
        recv_waiters: std.ArrayList(Waker),
        /// Protects queue pointers, waiter lists, and closed state
        mutex: std.Thread.Mutex,
        /// Is the channel closed?
        closed: std.atomic.Value(bool),

        pub fn init(allocator: std.mem.Allocator) !Self {
            return Self{
                .allocator = allocator,
                .head = null,
                .tail = null,
                .send_waiters = std.ArrayList(Waker).init(allocator),
                .recv_waiters = std.ArrayList(Waker).init(allocator),
                .mutex = .{},
                .closed = std.atomic.Value(bool).init(false),
            };
        }

        pub fn deinit(self: *Self) void {
            // Free remaining nodes
            var current = self.head;
            while (current) |node| {
                const next = node.next;
                self.allocator.destroy(node);
                current = next;
            }
            self.head = null;
            self.tail = null;

            // Free waiters
            for (self.send_waiters.items) |waker| {
                waker.drop();
            }
            for (self.recv_waiters.items) |waker| {
                waker.drop();
            }

            self.send_waiters.deinit();
            self.recv_waiters.deinit();
        }

        /// Send a value through the channel
        pub fn send(self: *Self, value: T) SendFuture(T) {
            return SendFuture(T){
                .channel = self,
                .value = value,
                .registered = false,
            };
        }

        /// Receive a value from the channel
        pub fn recv(self: *Self) RecvFuture(T) {
            return RecvFuture(T){
                .channel = self,
                .registered = false,
            };
        }

        /// Try to send immediately without waiting
        pub fn trySend(self: *Self, value: T) !void {
            const node = try self.allocator.create(Node);
            node.* = .{ .value = value, .next = null };

            var waker_to_wake: ?Waker = null;
            {
                self.mutex.lock();
                defer self.mutex.unlock();

                if (self.closed.load(.acquire)) {
                    self.allocator.destroy(node);
                    return SendError.Closed;
                }

                if (self.tail) |tail| {
                    tail.next = node;
                    self.tail = node;
                } else {
                    self.head = node;
                    self.tail = node;
                }

                if (self.recv_waiters.items.len > 0) {
                    waker_to_wake = self.recv_waiters.orderedRemove(0);
                }
            }

            if (waker_to_wake) |waker| {
                waker.wake();
            }
        }

        /// Try to receive immediately without waiting
        pub fn tryRecv(self: *Self) !T {
            var waker_to_wake: ?Waker = null;
            const value = blk: {
                self.mutex.lock();
                defer self.mutex.unlock();

                const head = self.head orelse {
                    if (self.closed.load(.acquire)) {
                        return RecvError.Closed;
                    }
                    return error.Empty;
                };

                const next = head.next;
                self.head = next;
                if (next == null) {
                    self.tail = null;
                }

                const val = head.value;
                self.allocator.destroy(head);

                if (self.send_waiters.items.len > 0) {
                    waker_to_wake = self.send_waiters.orderedRemove(0);
                }
                break :blk val;
            };

            if (waker_to_wake) |waker| {
                waker.wake();
            }

            return value;
        }

        /// Close the channel (infallible waiter swap — never drops waiters on OOM)
        pub fn close(self: *Self) void {
            self.mutex.lock();
            self.closed.store(true, .release);

            var senders = self.send_waiters;
            self.send_waiters = .empty;
            var receivers = self.recv_waiters;
            self.recv_waiters = .empty;
            self.mutex.unlock();

            for (senders.items) |waker| {
                waker.wake();
            }
            senders.deinit(self.allocator);

            for (receivers.items) |waker| {
                waker.wake();
            }
            receivers.deinit(self.allocator);
        }
    };
}

/// Future for sending a value
fn SendFuture(comptime T: type) type {
    return struct {
        const Self = @This();

        channel: *Channel(T),
        value: T,
        registered: bool,

        pub fn poll(self: *Self, ctx: *Context) PollResult(SendError!void) {
            _ = ctx;
            var waker_to_wake: ?Waker = null;
            const outcome: union(enum) { sent, closed, oom } = blk: {
                self.channel.mutex.lock();
                defer self.channel.mutex.unlock();

                if (self.channel.closed.load(.acquire)) {
                    self.registered = false;
                    break :blk .closed;
                }

                const node = self.channel.allocator.create(Channel(T).Node) catch {
                    self.registered = false;
                    break :blk .oom;
                };
                node.* = .{ .value = self.value, .next = null };
                if (self.channel.tail) |tail| {
                    tail.next = node;
                    self.channel.tail = node;
                } else {
                    self.channel.head = node;
                    self.channel.tail = node;
                }
                if (self.channel.recv_waiters.items.len > 0) {
                    waker_to_wake = self.channel.recv_waiters.orderedRemove(0);
                }
                self.registered = false;
                break :blk .sent;
            };

            if (waker_to_wake) |waker| {
                waker.wake();
            }
            return switch (outcome) {
                .sent => .{ .Ready = {} },
                .closed => .{ .Ready = SendError.Closed },
                .oom => .{ .Ready = SendError.OutOfMemory },
            };
        }
    };
}

/// Future for receiving a value (resolves to `null` when channel is closed and empty).
fn RecvFuture(comptime T: type) type {
    return struct {
        const Self = @This();

        channel: *Channel(T),
        registered: bool,

        pub fn poll(self: *Self, ctx: *Context) PollResult(?T) {
            var waker_to_wake: ?Waker = null;
            const outcome: union(enum) { value: T, closed, pending } = blk: {
                self.channel.mutex.lock();
                defer self.channel.mutex.unlock();

                if (self.channel.head) |head| {
                    const next = head.next;
                    self.channel.head = next;
                    if (next == null) {
                        self.channel.tail = null;
                    }
                    const val = head.value;
                    self.channel.allocator.destroy(head);
                    if (self.channel.send_waiters.items.len > 0) {
                        waker_to_wake = self.channel.send_waiters.orderedRemove(0);
                    }
                    self.registered = false;
                    break :blk .{ .value = val };
                }

                if (self.channel.closed.load(.acquire)) {
                    self.registered = false;
                    break :blk .closed;
                }

                // Register cloned waker once atomically under channel.mutex (no duplicate waker leaks).
                if (!self.registered) {
                    const cloned = ctx.waker.clone();
                    self.channel.recv_waiters.append(self.channel.allocator, cloned) catch {
                        cloned.drop();
                        break :blk .pending;
                    };
                    self.registered = true;
                }
                break :blk .pending;
            };

            if (waker_to_wake) |waker| {
                waker.wake();
            }

            return switch (outcome) {
                .value => |v| .{ .Ready = v },
                .closed => .{ .Ready = null },
                .pending => .Pending,
            };
        }
    };
}

/// Create a channel with sender and receiver handles
pub fn channel(comptime T: type, allocator: std.mem.Allocator) !struct {
    sender: Sender(T),
    receiver: Receiver(T),
} {
    const chan = try allocator.create(Channel(T));
    chan.* = try Channel(T).init(allocator);

    return .{
        .sender = Sender(T){ .channel = chan },
        .receiver = Receiver(T){ .channel = chan },
    };
}

/// Sender half of a channel
pub fn Sender(comptime T: type) type {
    return struct {
        channel: *Channel(T),

        pub fn send(self: *@This(), value: T) SendFuture(T) {
            return self.channel.send(value);
        }

        pub fn close(self: *@This()) void {
            self.channel.close();
        }
    };
}

/// Receiver half of a channel
pub fn Receiver(comptime T: type) type {
    return struct {
        channel: *Channel(T),

        pub fn recv(self: *@This()) RecvFuture(T) {
            return self.channel.recv();
        }
    };
}

// =================================================================================
//                                    TESTS
// =================================================================================

test "Channel - try send and recv" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var chan = try Channel(i32).init(allocator);
    defer chan.deinit();

    try chan.trySend(42);
    try chan.trySend(100);

    const val1 = try chan.tryRecv();
    try testing.expectEqual(@as(i32, 42), val1);

    const val2 = try chan.tryRecv();
    try testing.expectEqual(@as(i32, 100), val2);
}

test "Channel - close" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var chan = try Channel(i32).init(allocator);
    defer chan.deinit();

    chan.close();

    // Sending to closed channel should fail
    try testing.expectError(SendError.Closed, chan.trySend(42));
}

test "Channel - FIFO order" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var chan = try Channel(i32).init(allocator);
    defer chan.deinit();

    try chan.trySend(1);
    try chan.trySend(2);
    try chan.trySend(3);

    try testing.expectEqual(@as(i32, 1), try chan.tryRecv());
    try testing.expectEqual(@as(i32, 2), try chan.tryRecv());
    try testing.expectEqual(@as(i32, 3), try chan.tryRecv());
}

test "Channel - sender and receiver" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const pair = try channel(i32, allocator);
    defer pair.sender.channel.deinit();
    defer allocator.destroy(pair.sender.channel);

    try pair.sender.channel.trySend(99);

    const val = try pair.receiver.channel.tryRecv();
    try testing.expectEqual(@as(i32, 99), val);
}
