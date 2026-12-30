//! Data-oriented `SoA(StructT)` columnar container (inspired by Blood's `@derive(std.SoA)`)
//! and DoS-resistant SipHash-1-3 `SecureMap(K, V)` (inspired by Blood's `std.SecureMap`), RFC 0003.

const std = @import("std");

/// Comptime Struct-of-Arrays container storing each field of `StructT` in its
/// own contiguous column slice backed by `std.MultiArrayList(StructT)` for
/// cache-friendly & SIMD iteration (inspired by Blood's `@derive(std.SoA)`).
pub fn SoA(comptime StructT: type) type {
    const List = std.MultiArrayList(StructT);

    return struct {
        const Self = @This();
        pub const Field = List.Field;

        allocator: std.mem.Allocator,
        list: List = .empty,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.list.deinit(self.allocator);
        }

        pub fn len(self: *const Self) usize {
            return self.list.len;
        }

        pub fn push(self: *Self, item: StructT) !void {
            try self.list.append(self.allocator, item);
        }

        pub fn get(self: *const Self, idx: usize) StructT {
            return self.list.get(idx);
        }

        pub fn set(self: *Self, idx: usize, item: StructT) void {
            self.list.set(idx, item);
        }

        pub fn swapRemove(self: *Self, idx: usize) StructT {
            const old = self.list.get(idx);
            self.list.swapRemove(idx);
            return old;
        }

        pub fn column(self: *const Self, comptime field: Field) []const @FieldType(StructT, @tagName(field)) {
            return self.list.items(field);
        }

        pub fn columnMut(self: *Self, comptime field: Field) []@FieldType(StructT, @tagName(field)) {
            return self.list.items(field);
        }
    };
}

/// DoS-resistant hash map keyed with SipHash-1-3 (`std.crypto.auth.siphash.SipHash64(1, 3)`),
/// protecting untrusted-key workloads against algorithmic hash-flooding attacks.
pub fn SecureMap(comptime V: type) type {
    const Sip = std.crypto.auth.siphash.SipHash64(1, 3);

    const Context = struct {
        key: [16]u8,

        pub fn hash(self: @This(), k: []const u8) u64 {
            return Sip.toInt(k, &self.key);
        }

        pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    };

    return struct {
        const Self = @This();
        const MapT = std.HashMap([]const u8, V, Context, std.hash_map.default_max_load_percentage);

        inner: MapT,

        pub fn initWithKey(allocator: std.mem.Allocator, secret_key: [16]u8) Self {
            return .{ .inner = MapT.initContext(allocator, .{ .key = secret_key }) };
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn put(self: *Self, key: []const u8, value: V) !void {
            try self.inner.put(key, value);
        }

        pub fn get(self: *const Self, key: []const u8) ?V {
            return self.inner.get(key);
        }

        pub fn count(self: *const Self) usize {
            return self.inner.count();
        }
    };
}

test "SoA: columnar push, columnSlice mutation, and swapRemove" {
    const Particle = struct { x: f32, y: f32, mass: f32 };
    var particles = SoA(Particle).init(std.testing.allocator);
    defer particles.deinit();

    try particles.push(.{ .x = 1.0, .y = 2.0, .mass = 3.0 });
    try particles.push(.{ .x = 4.0, .y = 5.0, .mass = 6.0 });
    try particles.push(.{ .x = 7.0, .y = 8.0, .mass = 9.0 });

    // Vectorizable column-wise update on `x` alone.
    for (particles.columnMut(.x)) |*x| x.* *= 2.0;
    try std.testing.expectEqual(@as(f32, 2.0), particles.get(0).x);
    try std.testing.expectEqual(@as(f32, 8.0), particles.get(1).x);

    const removed = particles.swapRemove(0);
    try std.testing.expectEqual(@as(f32, 2.0), removed.x);
    try std.testing.expectEqual(@as(usize, 2), particles.len());
    try std.testing.expectEqual(@as(f32, 14.0), particles.get(0).x);
}

test "SecureMap: SipHash-1-3 keyed map stores and retrieves untrusted keys" {
    var m = SecureMap(u64).initWithKey(std.testing.allocator, .{
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
        0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10,
    });
    defer m.deinit();

    try m.put("host", 1);
    try m.put("content-type", 2);
    try std.testing.expectEqual(@as(?u64, 1), m.get("host"));
    try std.testing.expectEqual(@as(?u64, 2), m.get("content-type"));
    try std.testing.expect(m.get("missing") == null);
}
