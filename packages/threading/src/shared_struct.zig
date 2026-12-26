//! Canonical Shared Struct ABI across JS Workers and Home-Native Threads (RFC D014 / #812).
//!
//! Defines a fixed-offset `extern struct` layout backed by a `SharedArrayBuffer`
//! (or native allocation exposed as a SAB). Both JavaScript workers (via
//! `Int32Array` + `Atomics.compareExchange` / `BigInt64Array`) and Home-native
//! OS threads (via C11/Zig `@cmpxchgWeak` acquire/release atomics) synchronize
//! on the exact same `lock` word at byte offset 12 and mutate payload fields
//! with zero serialization copies and zero lost updates.

const std = @import("std");

pub const SHARED_STRUCT_MAGIC: u32 = 0x484F4D45; // "HOME"
pub const SHARED_COUNTER_LAYOUT_HASH: u32 = 0x812C0DE1;

/// Fixed 16-byte canonical header shared by every D014 shared struct.
/// Byte offsets:
///   0..4   magic       (u32) = 0x484F4D45
///   4..8   layout_hash (u32) = layout identity
///   8..12  refcount    (u32, atomic)
///  12..16  lock        (u32, atomic mutex word: 0 = unlocked, 1 = locked)
pub const SharedHeader = extern struct {
    magic: u32,
    layout_hash: u32,
    refcount: u32,
    lock: u32,

    pub fn acquireLock(self: *SharedHeader) void {
        const lock_ptr: *std.atomic.Value(u32) = @ptrCast(&self.lock);
        var spins: u32 = 0;
        while (lock_ptr.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            spins += 1;
            if (spins < 64) {
                std.atomic.spinLoopHint();
            } else {
                std.Thread.yield() catch {};
                spins = 0;
            }
        }
    }

    pub fn releaseLock(self: *SharedHeader) void {
        const lock_ptr: *std.atomic.Value(u32) = @ptrCast(&self.lock);
        lock_ptr.store(0, .release);
    }

    pub fn retain(self: *SharedHeader) u32 {
        const rc_ptr: *std.atomic.Value(u32) = @ptrCast(&self.refcount);
        return rc_ptr.fetchAdd(1, .acq_rel) + 1;
    }

    pub fn release(self: *SharedHeader) u32 {
        const rc_ptr: *std.atomic.Value(u32) = @ptrCast(&self.refcount);
        var cur = rc_ptr.load(.monotonic);
        while (true) {
            if (cur == 0) return 0;
            if (rc_ptr.cmpxchgWeak(cur, cur - 1, .acq_rel, .monotonic)) |actual| {
                cur = actual;
            } else {
                return cur - 1;
            }
        }
    }
};

/// Prototype shared struct (40 bytes total):
///   0..16  header (SharedHeader)
///  16..24  count_a   (i64, Int64/BigInt64 index 2)
///  24..32  count_b   (i64, Int64/BigInt64 index 3)
///  32..40  total_ops (i64, Int64/BigInt64 index 4)
pub const SharedCounterStruct = extern struct {
    header: SharedHeader,
    count_a: i64,
    count_b: i64,
    total_ops: i64,

    pub fn initInPlace(self: *SharedCounterStruct) void {
        self.header = .{
            .magic = SHARED_STRUCT_MAGIC,
            .layout_hash = SHARED_COUNTER_LAYOUT_HASH,
            .refcount = 1,
            .lock = 0,
        };
        self.count_a = 0;
        self.count_b = 0;
        self.total_ops = 0;
    }

    /// Perform `iterations` mutex-guarded mutations to all three payload fields.
    /// Non-atomic reads/writes inside the critical section prove mutual exclusion.
    pub fn mutateUnderLock(self: *SharedCounterStruct, iterations: u32, delta_a: i64, delta_b: i64) void {
        var i: u32 = 0;
        while (i < iterations) : (i += 1) {
            self.header.acquireLock();
            const a = self.count_a;
            const b = self.count_b;
            const ops = self.total_ops;
            self.count_a = a +% delta_a;
            self.count_b = b +% delta_b;
            self.total_ops = ops +% 1;
            self.header.releaseLock();
        }
    }
};

comptime {
    if (@sizeOf(SharedHeader) != 16) @compileError("SharedHeader must be 16 bytes");
    if (@offsetOf(SharedHeader, "lock") != 12) @compileError("SharedHeader.lock must be at offset 12");
    if (@sizeOf(SharedCounterStruct) != 40) @compileError("SharedCounterStruct must be 40 bytes");
    if (@offsetOf(SharedCounterStruct, "count_a") != 16) @compileError("count_a must be at offset 16");
    if (@offsetOf(SharedCounterStruct, "count_b") != 24) @compileError("count_b must be at offset 24");
    if (@offsetOf(SharedCounterStruct, "total_ops") != 32) @compileError("total_ops must be at offset 32");
}

const NativeWorkerHandle = struct {
    thread: std.Thread,
    shared: *SharedCounterStruct,
    iterations: u32,
    delta_a: i64,
    delta_b: i64,

    fn entry(self: *NativeWorkerHandle) void {
        self.shared.mutateUnderLock(self.iterations, self.delta_a, self.delta_b);
    }
};

/// Initialize a `SharedCounterStruct` backed by a JS `SharedArrayBuffer` raw pointer.
export fn home_shared_struct_init(raw_ptr: ?*anyopaque) callconv(.c) i32 {
    const ptr = raw_ptr orelse return -1;
    if ((@intFromPtr(ptr) % @alignOf(SharedCounterStruct)) != 0) return -1;
    const shared: *SharedCounterStruct = @ptrCast(@alignCast(ptr));
    shared.initInPlace();
    return 0;
}

/// Spawn a real Home-native OS thread (`std.Thread`) that mutates `raw_ptr`
/// under the shared `header.lock` mutex word concurrently with JS workers.
export fn home_shared_struct_spawn_mutator(
    raw_ptr: ?*anyopaque,
    iterations: u32,
    delta_a: i64,
    delta_b: i64,
) callconv(.c) ?*anyopaque {
    const ptr = raw_ptr orelse return null;
    if ((@intFromPtr(ptr) % @alignOf(SharedCounterStruct)) != 0) return null;
    const shared: *SharedCounterStruct = @ptrCast(@alignCast(ptr));
    if (shared.header.magic != SHARED_STRUCT_MAGIC or
        shared.header.layout_hash != SHARED_COUNTER_LAYOUT_HASH)
    {
        return null;
    }

    const handle = std.heap.c_allocator.create(NativeWorkerHandle) catch return null;
    handle.* = .{
        .thread = undefined,
        .shared = shared,
        .iterations = iterations,
        .delta_a = delta_a,
        .delta_b = delta_b,
    };
    _ = shared.header.retain();
    handle.thread = std.Thread.spawn(.{}, NativeWorkerHandle.entry, .{handle}) catch {
        _ = shared.header.release();
        std.heap.c_allocator.destroy(handle);
        return null;
    };
    return @ptrCast(handle);
}

/// Join a native mutator thread spawned by `home_shared_struct_spawn_mutator`.
export fn home_shared_struct_join(raw_handle: ?*anyopaque) callconv(.c) i32 {
    const ptr = raw_handle orelse return -1;
    if ((@intFromPtr(ptr) % @alignOf(NativeWorkerHandle)) != 0) return -1;
    const handle: *NativeWorkerHandle = @ptrCast(@alignCast(ptr));
    handle.thread.join();
    _ = handle.shared.header.release();
    std.heap.c_allocator.destroy(handle);
    return 0;
}

test "shared_struct #812: 3 concurrent native threads mutate shared struct under shared mutex with zero lost updates" {
    var shared: SharedCounterStruct = undefined;
    shared.initInPlace();

    const iters: u32 = 25_000;
    const h1 = home_shared_struct_spawn_mutator(&shared, iters, 1, 2) orelse return error.SpawnFailed;
    const h2 = home_shared_struct_spawn_mutator(&shared, iters, 3, 5) orelse return error.SpawnFailed;
    const h3 = home_shared_struct_spawn_mutator(&shared, iters, 7, 11) orelse return error.SpawnFailed;

    try std.testing.expectEqual(@as(i32, 0), home_shared_struct_join(h1));
    try std.testing.expectEqual(@as(i32, 0), home_shared_struct_join(h2));
    try std.testing.expectEqual(@as(i32, 0), home_shared_struct_join(h3));

    try std.testing.expectEqual(@as(i64, @as(i64, iters) * (1 + 3 + 7)), shared.count_a);
    try std.testing.expectEqual(@as(i64, @as(i64, iters) * (2 + 5 + 11)), shared.count_b);
    try std.testing.expectEqual(@as(i64, @as(i64, iters) * 3), shared.total_ops);
    try std.testing.expectEqual(@as(u32, 1), shared.header.refcount);
}
