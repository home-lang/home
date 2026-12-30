//! Structured cancellation, zero-fd `WaitFlag`, `CachePadded<T>`, and disjoint
//! chunk helpers inspired by Blood's `std.sync` / `std.tasks` (RFC 0003).

const std = @import("std");
const Futex = @import("threading_futex");

/// Pads and aligns `T` to 128 bytes to prevent false sharing across Apple Silicon
/// (128B cache lines) and x86-64 (64B spatial-prefetch pairs) cores.
pub fn CachePadded(comptime T: type) type {
    return struct {
        value: T align(128),

        pub fn init(v: T) @This() {
            return .{ .value = v };
        }
    };
}

/// Zero-file-descriptor atomic notification flag backed by `std.Thread.Futex`.
pub const WaitFlag = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init() WaitFlag {
        return .{};
    }

    pub fn isNotified(self: *const WaitFlag) bool {
        return self.state.load(.acquire) != 0;
    }

    pub fn notifyAll(self: *WaitFlag) void {
        if (self.state.swap(1, .acq_rel) == 0) {
            Futex.wake(&self.state, std.math.maxInt(u32));
        }
    }

    pub fn reset(self: *WaitFlag) void {
        self.state.store(0, .release);
    }

    /// Block until notified or `timeout_ns` elapses; returns `true` if notified.
    pub fn waitTimeout(self: *WaitFlag, timeout_ns: u64) bool {
        if (self.isNotified()) return true;
        if (timeout_ns == 0) return false;
        Futex.wait(&self.state, 0, timeout_ns) catch {};
        return self.isNotified();
    }
};

/// Read-only handle observing cancellation of a structured concurrency scope.
pub const CancelToken = struct {
    flag: *WaitFlag,

    pub fn isCancelled(self: CancelToken) bool {
        return self.flag.isNotified();
    }

    pub fn waitTimeout(self: CancelToken, timeout_ns: u64) bool {
        return self.flag.waitTimeout(timeout_ns);
    }
};

/// Owning cancellation trigger for a structured scope; cancelling wakes all waiters.
pub const CancelSource = struct {
    flag: CachePadded(WaitFlag) = CachePadded(WaitFlag).init(WaitFlag.init()),

    pub fn init() CancelSource {
        return .{};
    }

    pub fn token(self: *CancelSource) CancelToken {
        return .{ .flag = &self.flag.value };
    }

    pub fn cancel(self: *CancelSource) void {
        self.flag.value.notifyAll();
    }

    pub fn isCancelled(self: *const CancelSource) bool {
        return self.flag.value.isNotified();
    }
};

/// Partition `items` into disjoint mutable chunks of size `chunk_len` and invoke
/// `func(chunk_index, chunk_slice)` on every chunk without aliasing.
pub fn forChunksMut(
    comptime T: type,
    items: []T,
    chunk_len: usize,
    func: *const fn (usize, []T) void,
) error{ZeroChunkLength}!void {
    if (chunk_len == 0) return error.ZeroChunkLength;
    var offset: usize = 0;
    var chunk_idx: usize = 0;
    while (offset < items.len) : (chunk_idx += 1) {
        const end = @min(offset + chunk_len, items.len);
        func(chunk_idx, items[offset..end]);
        offset = end;
    }
}

test "CachePadded aligns to 128 bytes and CancelSource wakes WaitFlag immediately" {
    const PaddedCounter = CachePadded(std.atomic.Value(u64));
    try std.testing.expectEqual(@as(usize, 128), @alignOf(PaddedCounter));
    try std.testing.expect(@sizeOf(PaddedCounter) >= 128);

    var src = CancelSource.init();
    const tok = src.token();
    try std.testing.expect(!tok.isCancelled());
    try std.testing.expect(!tok.waitTimeout(0));

    src.cancel();
    try std.testing.expect(tok.isCancelled());
    try std.testing.expect(tok.waitTimeout(1_000_000));
}

test "forChunksMut visits disjoint slices and rejects zero chunk_len" {
    var data = [_]u32{ 1, 2, 3, 4, 5 };
    try std.testing.expectError(error.ZeroChunkLength, forChunksMut(u32, &data, 0, struct {
        fn noop(_: usize, _: []u32) void {}
    }.noop));

    try forChunksMut(u32, &data, 2, struct {
        fn addChunkIdx(idx: usize, slice: []u32) void {
            for (slice) |*v| v.* += @intCast(idx * 10);
        }
    }.addChunkIdx);

    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 13, 14, 25 }, &data);
}
