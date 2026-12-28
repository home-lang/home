// Constant-Time Operations
// Operations that take the same time regardless of input values

const std = @import("std");
const timing = @import("timing.zig");

/// Constant-time byte comparison
/// Returns 1 if equal, 0 if not equal
/// Time complexity: O(n) regardless of where mismatch occurs
pub fn compareBytes(a: []const u8, b: []const u8) u8 {
    if (a.len != b.len) return 0;

    var diff: u8 = 0;
    for (a, b) |byte_a, byte_b| {
        diff |= byte_a ^ byte_b;
    }

    // diff is 0 if equal, non-zero if different
    // Convert to 1 or 0 in constant time
    return @intFromBool(diff == 0);
}

/// Constant-time equality check (field-wise for structs so uninitialized padding bytes are never read)
pub fn equal(comptime T: type, a: T, b: T) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| blk: {
            if (s.layout == .@"packed") {
                break :blk compareBytes(std.mem.asBytes(&a), std.mem.asBytes(&b)) == 1;
            }
            var eq: u8 = 1;
            inline for (s.fields) |field| {
                eq &= @intFromBool(equal(field.type, @field(a, field.name), @field(b, field.name)));
            }
            break :blk eq == 1;
        },
        .array => |arr| blk: {
            var eq: u8 = 1;
            for (0..arr.len) |i| {
                eq &= @intFromBool(equal(arr.child, a[i], b[i]));
            }
            break :blk eq == 1;
        },
        else => compareBytes(std.mem.asBytes(&a), std.mem.asBytes(&b)) == 1,
    };
}

/// Constant-time conditional select (branchless for all types via byte-masked blend)
/// Returns a if condition is true (1), b if false (0)
pub fn select(comptime T: type, condition: u1, a: T, b: T) T {
    const Info = @typeInfo(T);

    return switch (Info) {
        .int => blk: {
            const U = @Int(.unsigned, @bitSizeOf(T));
            const mask: U = 0 -% @as(U, condition);
            const ua: U = @bitCast(a);
            const ub: U = @bitCast(b);
            break :blk @bitCast((ua & mask) | (ub & ~mask));
        },
        else => blk: {
            const mask: u8 = 0 -% @as(u8, condition);
            var out: T = undefined;
            const out_bytes = std.mem.asBytes(&out);
            const a_bytes = std.mem.asBytes(&a);
            const b_bytes = std.mem.asBytes(&b);
            for (out_bytes, a_bytes, b_bytes) |*o, ab, bb| {
                o.* = (ab & mask) | (bb & ~mask);
            }
            break :blk out;
        },
    };
}

/// Constant-time conditional copy
/// Copies src to dst if condition is 1, otherwise leaves dst unchanged
pub fn conditionalCopy(dst: []u8, src: []const u8, condition: u1) void {
    std.debug.assert(dst.len == src.len);

    // Create mask: all 1s if condition=1, all 0s if condition=0
    const mask = @as(u8, 0) -% @as(u8, condition);

    for (dst, src) |*d, s| {
        // If condition=1: d = (d & 0) | (s & 0xFF) = s
        // If condition=0: d = (d & 0xFF) | (s & 0) = d
        d.* = (d.* & ~mask) | (s & mask);
    }
}

/// Constant-time less than comparison (branchless, no early-exit timing leak)
/// Returns 1 if a < b, 0 otherwise
pub fn lessThan(comptime T: type, a: T, b: T) u1 {
    const Info = @typeInfo(T);
    if (Info != .int) @compileError("lessThan only works with integers");

    const bits = @bitSizeOf(T);
    const U = @Int(.unsigned, bits);
    const sign_flip: U = if (Info.int.signedness == .signed) (@as(U, 1) << (bits - 1)) else 0;

    // Order-preserving map into unsigned space, then branchless borrow-out of (ua - ub).
    const ua: U = @as(U, @bitCast(a)) ^ sign_flip;
    const ub: U = @as(U, @bitCast(b)) ^ sign_flip;
    const diff: U = ua -% ub;
    const borrow: U = (ua ^ ((ua ^ ub) | (diff ^ ub))) >> (bits - 1);
    return @intCast(borrow & 1);
}

/// Constant-time maximum
pub fn max(comptime T: type, a: T, b: T) T {
    const a_less = lessThan(T, a, b);
    return select(T, 1 - a_less, a, b);
}

/// Constant-time minimum
pub fn min(comptime T: type, a: T, b: T) T {
    const a_less = lessThan(T, a, b);
    return select(T, a_less, a, b);
}

/// Constant-time zero check
/// Returns 1 if value is zero, 0 otherwise
pub fn isZero(comptime T: type, value: T) u1 {
    const Info = @typeInfo(T);
    if (Info != .int) @compileError("isZero only works with integers");

    const bits = @bitSizeOf(T);
    const U = @Int(.unsigned, bits);
    const u: U = @bitCast(value);
    const non_zero: U = (u | (0 -% u)) >> (bits - 1);
    return @intCast(1 - (non_zero & 1));
}

/// Constant-time absolute value
pub fn abs(comptime T: type, value: T) T {
    const Info = @typeInfo(T);
    if (Info != .int or Info.int.signedness != .signed) {
        @compileError("abs only works with signed integers");
    }

    // Arithmetic right shift produces -1 (all 1s) if negative, 0 if non-negative.
    const mask: T = value >> (@bitSizeOf(T) - 1);
    return (value ^ mask) -% mask;
}

/// Constant-time string comparison for passwords/tokens
pub fn secureCompare(a: []const u8, b: []const u8) bool {
    return compareBytes(a, b) == 1;
}

/// Constant-time password hash comparison
/// Always compares full length even if mismatch found early
pub fn verifyHash(hash: []const u8, expected: []const u8) bool {
    // Ensure same length
    if (hash.len != expected.len) return false;

    // Compare in constant time
    return secureCompare(hash, expected);
}

/// Zero memory securely (prevents compiler optimization)
pub fn secureZero(buffer: []u8) void {
    std.crypto.secureZero(u8, buffer);
    timing.compilerBarrier();
}

test "constant-time byte comparison" {
    const testing = std.testing;

    const a = "hello";
    const b = "hello";
    const c = "world";

    try testing.expectEqual(@as(u8, 1), compareBytes(a, b));
    try testing.expectEqual(@as(u8, 0), compareBytes(a, c));
    try testing.expectEqual(@as(u8, 0), compareBytes(a, "hi")); // Different length
}

test "constant-time equality" {
    const testing = std.testing;

    const a: [32]u8 = [_]u8{0x01} ++ @as([31]u8, @splat(0));
    const b: [32]u8 = [_]u8{0x01} ++ @as([31]u8, @splat(0));
    const c: [32]u8 = [_]u8{0x02} ++ @as([31]u8, @splat(0));

    try testing.expect(equal([32]u8, a, b));
    try testing.expect(!equal([32]u8, a, c));
}

test "constant-time select" {
    const testing = std.testing;

    try testing.expectEqual(@as(u32, 42), select(u32, 1, 42, 99));
    try testing.expectEqual(@as(u32, 99), select(u32, 0, 42, 99));
}

test "constant-time conditional copy" {
    const testing = std.testing;

    var dst = [_]u8{ 1, 2, 3, 4 };
    const src = [_]u8{ 5, 6, 7, 8 };

    // Copy with condition=1
    conditionalCopy(&dst, &src, 1);
    try testing.expectEqualSlices(u8, &[_]u8{ 5, 6, 7, 8 }, &dst);

    // Don't copy with condition=0
    conditionalCopy(&dst, &[_]u8{ 9, 10, 11, 12 }, 0);
    try testing.expectEqualSlices(u8, &[_]u8{ 5, 6, 7, 8 }, &dst);
}

test "constant-time less than" {
    const testing = std.testing;

    try testing.expectEqual(@as(u1, 1), lessThan(u32, 10, 20));
    try testing.expectEqual(@as(u1, 0), lessThan(u32, 20, 10));
    try testing.expectEqual(@as(u1, 0), lessThan(u32, 15, 15));
}

test "constant-time min/max" {
    const testing = std.testing;

    try testing.expectEqual(@as(u32, 10), min(u32, 10, 20));
    try testing.expectEqual(@as(u32, 10), min(u32, 20, 10));

    try testing.expectEqual(@as(u32, 20), max(u32, 10, 20));
    try testing.expectEqual(@as(u32, 20), max(u32, 20, 10));
}

test "constant-time zero check" {
    const testing = std.testing;

    try testing.expectEqual(@as(u1, 1), isZero(u32, 0));
    try testing.expectEqual(@as(u1, 0), isZero(u32, 1));
    try testing.expectEqual(@as(u1, 0), isZero(u32, 0xFFFFFFFF));
}

test "constant-time absolute value" {
    const testing = std.testing;

    try testing.expectEqual(@as(i32, 42), abs(i32, 42));
    try testing.expectEqual(@as(i32, 42), abs(i32, -42));
    try testing.expectEqual(@as(i32, 0), abs(i32, 0));
}

test "secure compare" {
    const testing = std.testing;

    const password = "secret123";
    const correct = "secret123";
    const wrong = "secret124";

    try testing.expect(secureCompare(password, correct));
    try testing.expect(!secureCompare(password, wrong));
}

test "secure zero" {
    const testing = std.testing;

    var buffer = [_]u8{ 1, 2, 3, 4, 5 };
    secureZero(&buffer);

    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 0 }, &buffer);
}
