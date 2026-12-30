//! Deterministic virtual OS simulation layer inspired by Blood's `std/sim/` (RFC 0003):
//! - `SimClock`: deterministic monotonic virtual time (zero real sleeps).
//! - `SimFs`: two-tier (`live` vs `disk`) crash-consistent in-memory filesystem with
//!   `fsync`, `EIO`/`ENOSPC` fault injection, and `crash()` power-loss replay.
//! - `SimNet`: zero-syscall virtual network with directional `Partition` rules,
//!   virtual-clock latency/jitter delivery, and `Tape`-driven fault injection
//!   (choice `0` = healthy so shrinking strips away unnecessary network faults).

const std = @import("std");
const tape_mod = @import("tape.zig");
pub const Tape = tape_mod.Tape;

/// Deterministic virtual monotonic clock.
pub const SimClock = struct {
    now_ns: u64 = 0,

    pub fn now(self: *const SimClock) u64 {
        return self.now_ns;
    }

    pub fn advance(self: *SimClock, delta_ns: u64) void {
        self.now_ns +|= delta_ns;
    }

    pub fn advanceTo(self: *SimClock, target_ns: u64) void {
        if (target_ns > self.now_ns) self.now_ns = target_ns;
    }
};

pub const SyncMode = enum { stable, ordered };

pub const SimFsFaults = struct {
    /// Fail the Nth write/sync with `error.InputOutput` (0 = never).
    eio_at: u64 = 0,
    /// Maximum total bytes across live files before failing `error.NoSpaceLeft` (0 = unlimited).
    space_limit: u64 = 0,
};

pub const SimFsError = error{
    FileNotFound,
    InputOutput,
    NoSpaceLeft,
    OutOfMemory,
};

/// Two-tier crash-consistent in-memory filesystem:
/// writes land in `live`; `fsyncFile` persists them to `disk`; `crash()` discards
/// all unsynced edits and restores `live` from `disk`.
pub const SimFs = struct {
    allocator: std.mem.Allocator,
    live: std.StringHashMap([]u8),
    disk: std.StringHashMap([]u8),
    faults: SimFsFaults = .{},
    io_ops: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, faults: SimFsFaults) SimFs {
        return .{
            .allocator = allocator,
            .live = std.StringHashMap([]u8).init(allocator),
            .disk = std.StringHashMap([]u8).init(allocator),
            .faults = faults,
        };
    }

    fn freeMap(allocator: std.mem.Allocator, map: *std.StringHashMap([]u8)) void {
        var it = map.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            allocator.free(kv.value_ptr.*);
        }
        map.deinit();
    }

    pub fn deinit(self: *SimFs) void {
        freeMap(self.allocator, &self.live);
        freeMap(self.allocator, &self.disk);
    }

    fn checkEio(self: *SimFs) SimFsError!void {
        self.io_ops += 1;
        if (self.faults.eio_at > 0 and self.io_ops == self.faults.eio_at) {
            return error.InputOutput;
        }
    }

    fn totalLiveBytes(self: *const SimFs, exclude_path: ?[]const u8) u64 {
        var sum: u64 = 0;
        var it = self.live.iterator();
        while (it.next()) |kv| {
            if (exclude_path) |ex| if (std.mem.eql(u8, kv.key_ptr.*, ex)) continue;
            sum += kv.value_ptr.*.len;
        }
        return sum;
    }

    fn putOwned(allocator: std.mem.Allocator, map: *std.StringHashMap([]u8), path: []const u8, data: []const u8) !void {
        const dup_data = try allocator.dupe(u8, data);
        errdefer allocator.free(dup_data);
        if (map.getPtr(path)) |existing| {
            allocator.free(existing.*);
            existing.* = dup_data;
            return;
        }
        const dup_path = try allocator.dupe(u8, path);
        errdefer allocator.free(dup_path);
        try map.put(dup_path, dup_data);
    }

    pub fn writeFile(self: *SimFs, path: []const u8, data: []const u8) SimFsError!void {
        try self.checkEio();
        if (self.faults.space_limit > 0) {
            if (self.totalLiveBytes(path) + data.len > self.faults.space_limit) {
                return error.NoSpaceLeft;
            }
        }
        try putOwned(self.allocator, &self.live, path, data);
    }

    pub fn readFile(self: *const SimFs, path: []const u8) SimFsError![]const u8 {
        return self.live.get(path) orelse error.FileNotFound;
    }

    pub fn fsyncFile(self: *SimFs, path: []const u8, mode: SyncMode) SimFsError!void {
        _ = mode;
        try self.checkEio();
        const data = self.live.get(path) orelse return error.FileNotFound;
        try putOwned(self.allocator, &self.disk, path, data);
    }

    /// Replay a sudden power loss: drop all unsynced `live` buffers and restore from `disk`.
    pub fn crash(self: *SimFs) !void {
        freeMap(self.allocator, &self.live);
        self.live = std.StringHashMap([]u8).init(self.allocator);
        var it = self.disk.iterator();
        while (it.next()) |kv| {
            try putOwned(self.allocator, &self.live, kv.key_ptr.*, kv.value_ptr.*);
        }
    }
};

pub const Partition = struct {
    from_port: u16,
    to_port: u16,
};

pub const NetFaults = struct {
    drop_one_in: u64 = 0,
    base_delay_ns: u64 = 0,
    max_jitter_ns: u64 = 0,
};

pub const SimPacket = struct {
    from_port: u16,
    to_port: u16,
    deliver_at_ns: u64,
    payload: []u8,
};

/// Deterministic in-memory virtual network driven by `SimClock` and `Tape`.
pub const SimNet = struct {
    allocator: std.mem.Allocator,
    clock: *SimClock,
    faults: NetFaults = .{},
    partitions: std.ArrayList(Partition) = .empty,
    in_flight: std.ArrayList(SimPacket) = .empty,

    pub fn init(allocator: std.mem.Allocator, clock: *SimClock, faults: NetFaults) SimNet {
        return .{ .allocator = allocator, .clock = clock, .faults = faults };
    }

    pub fn deinit(self: *SimNet) void {
        for (self.in_flight.items) |p| self.allocator.free(p.payload);
        self.in_flight.deinit(self.allocator);
        self.partitions.deinit(self.allocator);
    }

    pub fn addPartition(self: *SimNet, from_port: u16, to_port: u16) !void {
        try self.partitions.append(self.allocator, .{ .from_port = from_port, .to_port = to_port });
    }

    pub fn clearPartitions(self: *SimNet) void {
        self.partitions.clearRetainingCapacity();
    }

    fn isPartitioned(self: *const SimNet, from_port: u16, to_port: u16) bool {
        for (self.partitions.items) |p| {
            if (p.from_port == from_port and p.to_port == to_port) return true;
        }
        return false;
    }

    /// Enqueue a packet; choice `0` on `tape` selects the healthy/non-dropped path
    /// so shrinking naturally strips unnecessary faults.
    pub fn send(
        self: *SimNet,
        from_port: u16,
        to_port: u16,
        payload: []const u8,
        tape: ?*Tape,
    ) !bool {
        if (self.isPartitioned(from_port, to_port)) return false;

        if (self.faults.drop_one_in > 0) {
            if (tape) |t| {
                const roll = try t.pick(self.faults.drop_one_in);
                if (roll == self.faults.drop_one_in - 1) return false;
            }
        }

        var jitter: u64 = 0;
        if (self.faults.max_jitter_ns > 0) {
            if (tape) |t| {
                jitter = try t.pick(self.faults.max_jitter_ns + 1);
            }
        }

        const dup = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(dup);
        try self.in_flight.append(self.allocator, .{
            .from_port = from_port,
            .to_port = to_port,
            .deliver_at_ns = self.clock.now() +| self.faults.base_delay_ns +| jitter,
            .payload = dup,
        });
        return true;
    }

    /// Receive the earliest ready packet addressed to `port` whose `deliver_at_ns <= clock.now()`.
    /// Caller owns the returned payload slice.
    pub fn recvReady(self: *SimNet, port: u16) ?[]u8 {
        const now_ns = self.clock.now();
        for (self.in_flight.items, 0..) |pkt, idx| {
            if (pkt.to_port == port and pkt.deliver_at_ns <= now_ns) {
                const removed = self.in_flight.orderedRemove(idx);
                return removed.payload;
            }
        }
        return null;
    }
};

test "SimFs: crash discards unsynced writes, keeps fsynced files, and enforces faults" {
    var fs = SimFs.init(std.testing.allocator, .{ .space_limit = 64 });
    defer fs.deinit();

    try fs.writeFile("durable.txt", "saved");
    try fs.fsyncFile("durable.txt", .stable);
    try fs.writeFile("temp.txt", "lost");

    try std.testing.expectEqualStrings("lost", try fs.readFile("temp.txt"));
    try fs.crash();

    try std.testing.expectEqualStrings("saved", try fs.readFile("durable.txt"));
    try std.testing.expectError(error.FileNotFound, fs.readFile("temp.txt"));
    const big: [100]u8 = @splat('x');
    try std.testing.expectError(error.NoSpaceLeft, fs.writeFile("big.txt", &big));
}

test "SimNet: virtual clock delivery and asymmetric partitions" {
    var clock = SimClock{};
    var net = SimNet.init(std.testing.allocator, &clock, .{ .base_delay_ns = 100 });
    defer net.deinit();

    try net.addPartition(1000, 2000);
    try std.testing.expect(!(try net.send(1000, 2000, "blocked", null)));
    try std.testing.expect(try net.send(2000, 1000, "reply", null));

    // Not ready before virtual clock advances 100 ns.
    try std.testing.expect(net.recvReady(1000) == null);
    clock.advance(100);
    const pkt = net.recvReady(1000).?;
    defer std.testing.allocator.free(pkt);
    try std.testing.expectEqualStrings("reply", pkt);
}
