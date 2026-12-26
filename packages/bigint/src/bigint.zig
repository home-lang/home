/// Home BigInt/BigDecimal Module
///
/// Arbitrary precision integer and decimal arithmetic.
/// Supports integers of any size and high-precision decimal calculations.
///
/// Example usage:
/// ```home
/// const a = try BigInt.fromString("123456789012345678901234567890");
/// const b = try BigInt.fromString("987654321098765432109876543210");
/// const sum = try a.add(b);
/// print("{}", sum); // 1111111110111111111011111111100
///
/// const price = try BigDecimal.fromString("19.99");
/// const tax = try price.multiply(BigDecimal.fromString("0.0825"));
/// ```
const std = @import("std");

/// Arbitrary precision integer
pub const BigInt = struct {
    allocator: std.mem.Allocator,
    /// Digits stored in little-endian order (least significant first)
    digits: []u64,
    /// Sign: true for negative
    negative: bool,

    const BASE: u128 = 1 << 64;

    pub fn init(allocator: std.mem.Allocator) BigInt {
        return .{
            .allocator = allocator,
            .digits = &.{},
            .negative = false,
        };
    }

    pub fn deinit(self: *BigInt) void {
        if (self.digits.len > 0) {
            self.allocator.free(self.digits);
        }
    }

    /// Create BigInt from i64
    pub fn fromInt(allocator: std.mem.Allocator, value: i64) !BigInt {
        var bi = BigInt.init(allocator);
        errdefer bi.deinit();

        if (value == 0) {
            bi.digits = try allocator.alloc(u64, 1);
            bi.digits[0] = 0;
            return bi;
        }

        bi.negative = value < 0;
        const abs_value: u64 = @intCast(@abs(value));

        bi.digits = try allocator.alloc(u64, 1);
        bi.digits[0] = abs_value;

        return bi;
    }

    /// Create BigInt from u64
    pub fn fromUInt(allocator: std.mem.Allocator, value: u64) !BigInt {
        var bi = BigInt.init(allocator);
        errdefer bi.deinit();

        bi.digits = try allocator.alloc(u64, 1);
        bi.digits[0] = value;

        return bi;
    }

    /// Create BigInt from string
    pub fn fromString(allocator: std.mem.Allocator, str: []const u8) !BigInt {
        if (str.len == 0) return error.InvalidFormat;

        var bi = BigInt.init(allocator);
        errdefer bi.deinit();

        var start: usize = 0;

        // Handle sign
        if (str[0] == '-') {
            bi.negative = true;
            start = 1;
        } else if (str[0] == '+') {
            start = 1;
        }

        if (start >= str.len) return error.InvalidFormat;

        // Initialize to zero
        bi.digits = try allocator.alloc(u64, 1);
        bi.digits[0] = 0;

        // Parse digits in 19-digit base-10^19 chunks (19x fewer BigInt ops than per-digit)
        var chunk_val: u64 = 0;
        var chunk_mul: u64 = 1;
        var chunk_digits: u8 = 0;
        var saw_digit = false;

        for (str[start..]) |c| {
            if (c == '_') continue; // Allow underscores
            if (c < '0' or c > '9') return error.InvalidFormat;

            saw_digit = true;
            chunk_val = chunk_val * 10 + (c - '0');
            chunk_mul *= 10;
            chunk_digits += 1;

            if (chunk_digits == 19) {
                var new_bi = try bi.multiplySmall(chunk_mul);
                bi.deinit();
                bi = new_bi;

                new_bi = try bi.addSmall(chunk_val);
                bi.deinit();
                bi = new_bi;

                chunk_val = 0;
                chunk_mul = 1;
                chunk_digits = 0;
            }
        }
        if (!saw_digit) return error.InvalidFormat;

        if (chunk_digits > 0) {
            var new_bi = try bi.multiplySmall(chunk_mul);
            bi.deinit();
            bi = new_bi;

            new_bi = try bi.addSmall(chunk_val);
            bi.deinit();
            bi = new_bi;
        }

        // Handle negative zero
        if (bi.isZero()) {
            bi.negative = false;
        }

        return bi;
    }

    /// Create a copy
    pub fn clone(self: *const BigInt) !BigInt {
        return .{
            .allocator = self.allocator,
            .digits = try self.allocator.dupe(u64, self.digits),
            .negative = self.negative,
        };
    }

    /// Check if zero
    pub fn isZero(self: *const BigInt) bool {
        if (self.digits.len == 0) return true;
        for (self.digits) |d| {
            if (d != 0) return false;
        }
        return true;
    }

    /// Check if positive
    pub fn isPositive(self: *const BigInt) bool {
        return !self.negative and !self.isZero();
    }

    /// Check if negative
    pub fn isNegative(self: *const BigInt) bool {
        return self.negative and !self.isZero();
    }

    /// Get sign: -1, 0, or 1
    pub fn sign(self: *const BigInt) i2 {
        if (self.isZero()) return 0;
        return if (self.negative) -1 else 1;
    }

    /// Compare absolute values
    fn compareAbs(self: *const BigInt, other: *const BigInt) std.math.Order {
        // Strip all leading zeros so empty `init()` and single-zero `fromInt(0)` compare equal.
        var self_len = self.digits.len;
        while (self_len > 0 and self.digits[self_len - 1] == 0) {
            self_len -= 1;
        }

        var other_len = other.digits.len;
        while (other_len > 0 and other.digits[other_len - 1] == 0) {
            other_len -= 1;
        }

        if (self_len != other_len) {
            return if (self_len > other_len) .gt else .lt;
        }

        var i = self_len;
        while (i > 0) {
            i -= 1;
            if (self.digits[i] != other.digits[i]) {
                return if (self.digits[i] > other.digits[i]) .gt else .lt;
            }
        }

        return .eq;
    }

    /// Compare two BigInts
    pub fn compare(self: *const BigInt, other: *const BigInt) std.math.Order {
        // Handle signs
        const self_sign = self.sign();
        const other_sign = other.sign();

        if (self_sign != other_sign) {
            return if (self_sign > other_sign) .gt else .lt;
        }

        if (self_sign == 0) return .eq;

        const abs_cmp = self.compareAbs(other);

        // If negative, reverse comparison
        if (self_sign < 0) {
            return switch (abs_cmp) {
                .lt => .gt,
                .gt => .lt,
                .eq => .eq,
            };
        }

        return abs_cmp;
    }

    /// Add a small value
    fn addSmall(self: *const BigInt, value: u64) !BigInt {
        var result = try self.clone();
        errdefer result.deinit();

        var carry: u64 = value;
        for (result.digits) |*d| {
            const sum: u128 = @as(u128, d.*) + @as(u128, carry);
            d.* = @truncate(sum);
            carry = @truncate(sum >> 64);
            if (carry == 0) break;
        }

        if (carry > 0) {
            var new_digits = try result.allocator.alloc(u64, result.digits.len + 1);
            @memcpy(new_digits[0..result.digits.len], result.digits);
            new_digits[result.digits.len] = carry;
            result.allocator.free(result.digits);
            result.digits = new_digits;
        }

        return result;
    }

    /// Multiply by a small value
    fn multiplySmall(self: *const BigInt, value: u64) !BigInt {
        if (value == 0) {
            return fromInt(self.allocator, 0);
        }

        var result_digits = try self.allocator.alloc(u64, self.digits.len + 1);
        errdefer self.allocator.free(result_digits);
        @memset(result_digits, 0);

        var carry: u64 = 0;
        for (self.digits, 0..) |d, i| {
            const prod: u128 = @as(u128, d) * @as(u128, value) + @as(u128, carry);
            result_digits[i] = @truncate(prod);
            carry = @truncate(prod >> 64);
        }
        result_digits[self.digits.len] = carry;

        // Remove trailing zeros
        var len = result_digits.len;
        while (len > 1 and result_digits[len - 1] == 0) {
            len -= 1;
        }

        if (len < result_digits.len) {
            const trimmed = try self.allocator.alloc(u64, len);
            @memcpy(trimmed, result_digits[0..len]);
            self.allocator.free(result_digits);
            result_digits = trimmed;
        }

        return .{
            .allocator = self.allocator,
            .digits = result_digits,
            .negative = self.negative,
        };
    }

    /// Add two BigInts (handles signs)
    pub fn add(self: *const BigInt, other: *const BigInt) !BigInt {
        // Handle sign cases
        if (!self.negative and !other.negative) {
            return self.addAbs(other, false);
        } else if (self.negative and other.negative) {
            return self.addAbs(other, true);
        } else if (self.negative) {
            // -a + b = b - a
            return other.subtractAbs(self);
        } else {
            // a + (-b) = a - b
            return self.subtractAbs(other);
        }
    }

    /// Add absolute values
    fn addAbs(self: *const BigInt, other: *const BigInt, negative: bool) !BigInt {
        const max_len = @max(self.digits.len, other.digits.len);
        var result_digits = try self.allocator.alloc(u64, max_len + 1);
        errdefer self.allocator.free(result_digits);
        @memset(result_digits, 0);

        var carry: u64 = 0;
        for (0..max_len) |i| {
            const a: u128 = if (i < self.digits.len) self.digits[i] else 0;
            const b: u128 = if (i < other.digits.len) other.digits[i] else 0;
            const sum: u128 = a + b + @as(u128, carry);
            result_digits[i] = @truncate(sum);
            carry = @truncate(sum >> 64);
        }
        result_digits[max_len] = carry;

        // Remove trailing zeros
        var len = result_digits.len;
        while (len > 1 and result_digits[len - 1] == 0) {
            len -= 1;
        }

        if (len < result_digits.len) {
            const trimmed = try self.allocator.alloc(u64, len);
            @memcpy(trimmed, result_digits[0..len]);
            self.allocator.free(result_digits);
            result_digits = trimmed;
        }

        const is_zero = result_digits.len == 0 or (result_digits.len == 1 and result_digits[0] == 0);
        return .{
            .allocator = self.allocator,
            .digits = result_digits,
            .negative = if (is_zero) false else negative,
        };
    }

    /// Subtract two BigInts
    pub fn subtract(self: *const BigInt, other: *const BigInt) !BigInt {
        // Handle sign cases
        if (!self.negative and !other.negative) {
            return self.subtractAbs(other);
        } else if (self.negative and other.negative) {
            // -a - (-b) = b - a
            return other.subtractAbs(self);
        } else if (self.negative) {
            // -a - b = -(a + b)
            return self.addAbs(other, true);
        } else {
            // a - (-b) = a + b
            return self.addAbs(other, false);
        }
    }

    /// Subtract absolute values (self - other)
    fn subtractAbs(self: *const BigInt, other: *const BigInt) !BigInt {
        const cmp = self.compareAbs(other);

        if (cmp == .eq) {
            return fromInt(self.allocator, 0);
        }

        var larger: *const BigInt = undefined;
        var smaller: *const BigInt = undefined;
        var negative: bool = undefined;

        if (cmp == .gt) {
            larger = self;
            smaller = other;
            negative = false;
        } else {
            larger = other;
            smaller = self;
            negative = true;
        }

        var result_digits = try self.allocator.alloc(u64, larger.digits.len);
        errdefer self.allocator.free(result_digits);
        @memset(result_digits, 0);

        var borrow: u64 = 0;
        for (0..larger.digits.len) |i| {
            const a: u128 = larger.digits[i];
            const b: u128 = if (i < smaller.digits.len) smaller.digits[i] else 0;
            const b_plus_borrow: u128 = b + @as(u128, borrow);

            if (a >= b_plus_borrow) {
                result_digits[i] = @truncate(a - b_plus_borrow);
                borrow = 0;
            } else {
                result_digits[i] = @truncate(BASE + a - b_plus_borrow);
                borrow = 1;
            }
        }

        // Remove trailing zeros
        var len = result_digits.len;
        while (len > 1 and result_digits[len - 1] == 0) {
            len -= 1;
        }

        if (len < result_digits.len) {
            const trimmed = try self.allocator.alloc(u64, len);
            @memcpy(trimmed, result_digits[0..len]);
            self.allocator.free(result_digits);
            result_digits = trimmed;
        }

        return .{
            .allocator = self.allocator,
            .digits = result_digits,
            .negative = negative,
        };
    }

    /// Multiply two BigInts
    pub fn multiply(self: *const BigInt, other: *const BigInt) !BigInt {
        if (self.isZero() or other.isZero()) {
            return fromInt(self.allocator, 0);
        }

        const result_len = self.digits.len + other.digits.len;
        var result_digits = try self.allocator.alloc(u64, result_len);
        errdefer self.allocator.free(result_digits);
        @memset(result_digits, 0);

        for (self.digits, 0..) |a, i| {
            var carry: u64 = 0;
            for (other.digits, 0..) |b, j| {
                const prod: u128 = @as(u128, a) * @as(u128, b) + @as(u128, result_digits[i + j]) + @as(u128, carry);
                result_digits[i + j] = @truncate(prod);
                carry = @truncate(prod >> 64);
            }
            result_digits[i + other.digits.len] = carry;
        }

        // Remove trailing zeros
        var len = result_digits.len;
        while (len > 1 and result_digits[len - 1] == 0) {
            len -= 1;
        }

        if (len < result_digits.len) {
            const trimmed = try self.allocator.alloc(u64, len);
            @memcpy(trimmed, result_digits[0..len]);
            self.allocator.free(result_digits);
            result_digits = trimmed;
        }

        return .{
            .allocator = self.allocator,
            .digits = result_digits,
            .negative = self.negative != other.negative,
        };
    }

    /// Divide two BigInts (returns quotient)
    pub fn divide(self: *const BigInt, other: *const BigInt) !BigInt {
        if (other.isZero()) return error.DivisionByZero;

        if (self.compareAbs(other) == .lt) {
            return fromInt(self.allocator, 0);
        }

        // Simple long division for now
        var quotient = try fromInt(self.allocator, 0);
        errdefer quotient.deinit();

        var remainder = try self.clone();
        remainder.negative = false;
        defer remainder.deinit();

        var divisor = try other.clone();
        divisor.negative = false;
        defer divisor.deinit();

        // Find shift amount
        var shift: usize = 0;
        var shifted_divisor = try divisor.clone();
        defer shifted_divisor.deinit();

        while (shifted_divisor.compareAbs(&remainder) != .gt) {
            const doubled = try shifted_divisor.addAbs(&shifted_divisor, false);
            shifted_divisor.deinit();
            shifted_divisor = doubled;
            shift += 1;
        }

        // Pre-allocate quotient limbs once so each bit set is O(1) instead of O(shift) allocations
        const quotient_limbs = if (shift == 0) 1 else ((shift - 1) / 64) + 1;
        if (quotient_limbs > quotient.digits.len) {
            const new_digits = try self.allocator.alloc(u64, quotient_limbs);
            @memset(new_digits, 0);
            self.allocator.free(quotient.digits);
            quotient.digits = new_digits;
        }

        // Perform division
        while (shift > 0) {
            shift -= 1;

            // Halve the shifted divisor in-place
            var carry: u64 = 0;
            var i = shifted_divisor.digits.len;
            while (i > 0) {
                i -= 1;
                const val: u128 = @as(u128, carry) << 64 | shifted_divisor.digits[i];
                shifted_divisor.digits[i] = @truncate(val >> 1);
                carry = @truncate(val & 1);
            }

            // Trim leading zero limb if present
            var len = shifted_divisor.digits.len;
            while (len > 1 and shifted_divisor.digits[len - 1] == 0) {
                len -= 1;
            }
            if (len < shifted_divisor.digits.len) {
                const trimmed = try self.allocator.alloc(u64, len);
                @memcpy(trimmed, shifted_divisor.digits[0..len]);
                self.allocator.free(shifted_divisor.digits);
                shifted_divisor.digits = trimmed;
            }

            if (shifted_divisor.compareAbs(&remainder) != .gt) {
                const new_remainder = try remainder.subtractAbs(&shifted_divisor);
                remainder.deinit();
                remainder = new_remainder;

                // Set 2^shift directly in quotient limbs in O(1)
                const limb_idx = shift / 64;
                const bit_idx: u6 = @intCast(shift % 64);
                quotient.digits[limb_idx] |= @as(u64, 1) << bit_idx;
            }
        }

        // Trim leading zero limbs from quotient
        var qlen = quotient.digits.len;
        while (qlen > 1 and quotient.digits[qlen - 1] == 0) {
            qlen -= 1;
        }
        if (qlen < quotient.digits.len) {
            const trimmed = try self.allocator.alloc(u64, qlen);
            @memcpy(trimmed, quotient.digits[0..qlen]);
            self.allocator.free(quotient.digits);
            quotient.digits = trimmed;
        }

        quotient.negative = self.negative != other.negative;
        if (quotient.isZero()) quotient.negative = false;

        return quotient;
    }

    /// Modulo operation
    pub fn mod(self: *const BigInt, other: *const BigInt) !BigInt {
        if (other.isZero()) return error.DivisionByZero;

        var quotient = try self.divide(other);
        defer quotient.deinit();

        var product = try quotient.multiply(other);
        defer product.deinit();

        return self.subtract(&product);
    }

    /// Power
    pub fn pow(self: *const BigInt, exp: u64) !BigInt {
        if (exp == 0) {
            return fromInt(self.allocator, 1);
        }

        var result = try fromInt(self.allocator, 1);
        errdefer result.deinit();

        var base = try self.clone();
        defer base.deinit();

        var e = exp;
        while (e > 0) {
            if (e & 1 == 1) {
                const new_result = try result.multiply(&base);
                result.deinit();
                result = new_result;
            }
            e >>= 1;
            if (e > 0) {
                const squared = try base.multiply(&base);
                base.deinit();
                base = squared;
            }
        }

        return result;
    }

    /// Absolute value
    pub fn abs(self: *const BigInt) !BigInt {
        var result = try self.clone();
        result.negative = false;
        return result;
    }

    /// Negate
    pub fn negate(self: *const BigInt) !BigInt {
        var result = try self.clone();
        if (!result.isZero()) {
            result.negative = !result.negative;
        }
        return result;
    }

    /// In-place limb division by a single u64 divisor (`divisor > 0`), returning remainder.
    fn divRemSmallInPlace(digits: []u64, divisor: u64) u64 {
        var rem: u128 = 0;
        var i: usize = digits.len;
        while (i > 0) {
            i -= 1;
            const cur: u128 = (rem << 64) | @as(u128, digits[i]);
            digits[i] = @intCast(cur / divisor);
            rem = cur % divisor;
        }
        return @intCast(rem);
    }

    /// Convert to string in O(N^2) using in-place base-10^19 limb division (no per-digit heap allocs)
    pub fn toString(self: *const BigInt, allocator: std.mem.Allocator) ![]u8 {
        if (self.isZero()) {
            return allocator.dupe(u8, "0");
        }

        const work = try allocator.dupe(u64, self.digits);
        defer allocator.free(work);
        var active_len = work.len;
        while (active_len > 1 and work[active_len - 1] == 0) : (active_len -= 1) {}

        var chunks = std.ArrayList(u64).init(allocator);
        defer chunks.deinit();

        const CHUNK_BASE: u64 = 10_000_000_000_000_000_000; // 10^19
        while (active_len > 1 or work[0] != 0) {
            const rem = divRemSmallInPlace(work[0..active_len], CHUNK_BASE);
            try chunks.append(rem);
            while (active_len > 1 and work[active_len - 1] == 0) : (active_len -= 1) {}
        }

        var result = std.ArrayList(u8).init(allocator);
        errdefer result.deinit();

        if (self.negative) {
            try result.append('-');
        }

        // Most significant chunk without leading zeros, remaining chunks zero-padded to 19 digits
        var idx = chunks.items.len;
        while (idx > 0) {
            idx -= 1;
            var buf: [20]u8 = undefined;
            const formatted = if (idx == chunks.items.len - 1)
                std.fmt.bufPrint(&buf, "{d}", .{chunks.items[idx]}) catch unreachable
            else
                std.fmt.bufPrint(&buf, "{d:0>19}", .{chunks.items[idx]}) catch unreachable;
            try result.appendSlice(formatted);
        }

        return result.toOwnedSlice();
    }

    /// Convert to i64 (may overflow)
    pub fn toInt(self: *const BigInt) ?i64 {
        if (self.digits.len > 1) return null;
        if (self.digits.len == 0) return 0;

        const value = self.digits[0];
        if (value > @as(u64, @intCast(std.math.maxInt(i64)))) {
            if (self.negative and value == @as(u64, @intCast(std.math.maxInt(i64))) + 1) {
                return std.math.minInt(i64);
            }
            return null;
        }

        const result: i64 = @intCast(value);
        return if (self.negative) -result else result;
    }

    /// Format for printing without 256-digit truncation
    pub fn format(self: BigInt, comptime fmt: []const u8, options: std.fmt.FormatOptions, writer: anytype) !void {
        _ = fmt;
        _ = options;

        const str = self.toString(self.allocator) catch return;
        defer self.allocator.free(str);
        try writer.writeAll(str);
    }
};

/// Arbitrary precision decimal
pub const BigDecimal = struct {
    allocator: std.mem.Allocator,
    /// Unscaled value as BigInt
    unscaled: BigInt,
    /// Scale (number of decimal places)
    scale: i32,

    pub fn init(allocator: std.mem.Allocator) BigDecimal {
        return .{
            .allocator = allocator,
            .unscaled = BigInt.init(allocator),
            .scale = 0,
        };
    }

    pub fn deinit(self: *BigDecimal) void {
        self.unscaled.deinit();
    }

    /// Create from string
    pub fn fromString(allocator: std.mem.Allocator, str: []const u8) !BigDecimal {
        var bd = BigDecimal.init(allocator);
        errdefer bd.deinit();

        // Find decimal point
        var decimal_pos: ?usize = null;
        for (str, 0..) |c, i| {
            if (c == '.') {
                decimal_pos = i;
                break;
            }
        }

        if (decimal_pos) |pos| {
            // Has decimal point — count only decimal digits (not '_' separators) into `scale`
            var int_part = std.ArrayList(u8).init(allocator);
            defer int_part.deinit();

            try int_part.appendSlice(str[0..pos]);
            var frac_digits: usize = 0;
            for (str[pos + 1 ..]) |c| {
                if (c == '_') continue;
                if (c < '0' or c > '9') return error.InvalidFormat;
                try int_part.append(c);
                frac_digits += 1;
            }

            bd.unscaled = try BigInt.fromString(allocator, int_part.items);
            bd.scale = @intCast(frac_digits);
        } else {
            bd.unscaled = try BigInt.fromString(allocator, str);
            bd.scale = 0;
        }

        return bd;
    }

    /// Create from BigInt
    pub fn fromBigInt(allocator: std.mem.Allocator, value: *const BigInt, scale: i32) !BigDecimal {
        return .{
            .allocator = allocator,
            .unscaled = try value.clone(),
            .scale = scale,
        };
    }

    /// Create from f64
    pub fn fromFloat(allocator: std.mem.Allocator, value: f64) !BigDecimal {
        var buf: [64]u8 = undefined;
        const str = std.fmt.bufPrint(&buf, "{d:.15}", .{value}) catch return error.InvalidFormat;
        return fromString(allocator, str);
    }

    /// Create from integer
    pub fn fromInt(allocator: std.mem.Allocator, value: i64) !BigDecimal {
        return .{
            .allocator = allocator,
            .unscaled = try BigInt.fromInt(allocator, value),
            .scale = 0,
        };
    }

    /// Clone
    pub fn clone(self: *const BigDecimal) !BigDecimal {
        return .{
            .allocator = self.allocator,
            .unscaled = try self.unscaled.clone(),
            .scale = self.scale,
        };
    }

    /// Add two BigDecimals
    pub fn add(self: *const BigDecimal, other: *const BigDecimal) !BigDecimal {
        var result = BigDecimal.init(self.allocator);
        errdefer result.deinit();

        // Align scales
        const max_scale = @max(self.scale, other.scale);

        var self_adjusted = try self.adjustScale(max_scale);
        defer self_adjusted.deinit();

        var other_adjusted = try other.adjustScale(max_scale);
        defer other_adjusted.deinit();

        result.unscaled = try self_adjusted.unscaled.add(&other_adjusted.unscaled);
        result.scale = max_scale;

        return result;
    }

    /// Subtract two BigDecimals
    pub fn subtract(self: *const BigDecimal, other: *const BigDecimal) !BigDecimal {
        var result = BigDecimal.init(self.allocator);
        errdefer result.deinit();

        const max_scale = @max(self.scale, other.scale);

        var self_adjusted = try self.adjustScale(max_scale);
        defer self_adjusted.deinit();

        var other_adjusted = try other.adjustScale(max_scale);
        defer other_adjusted.deinit();

        result.unscaled = try self_adjusted.unscaled.subtract(&other_adjusted.unscaled);
        result.scale = max_scale;

        return result;
    }

    /// Multiply two BigDecimals
    pub fn multiply(self: *const BigDecimal, other: *const BigDecimal) !BigDecimal {
        const new_scale = std.math.add(i32, self.scale, other.scale) catch return error.Overflow;
        return .{
            .allocator = self.allocator,
            .unscaled = try self.unscaled.multiply(&other.unscaled),
            .scale = new_scale,
        };
    }

    /// Divide two BigDecimals
    pub fn divide(self: *const BigDecimal, other: *const BigDecimal, precision: i32) !BigDecimal {
        if (other.unscaled.isZero()) return error.DivisionByZero;

        var dividend = try self.clone();
        defer dividend.deinit();

        var divisor = try other.clone();
        defer divisor.deinit();

        const extra_scale: i64 = @as(i64, precision) + @as(i64, other.scale) - @as(i64, self.scale);
        if (extra_scale > 0) {
            const target = std.math.cast(i32, @as(i64, self.scale) + extra_scale) orelse return error.Overflow;
            const scaled = try dividend.adjustScale(target);
            dividend.deinit();
            dividend = scaled;
        } else if (extra_scale < 0) {
            const target = std.math.cast(i32, @as(i64, other.scale) - extra_scale) orelse return error.Overflow;
            const scaled = try divisor.adjustScale(target);
            divisor.deinit();
            divisor = scaled;
        }

        return .{
            .allocator = self.allocator,
            .unscaled = try dividend.unscaled.divide(&divisor.unscaled),
            .scale = precision,
        };
    }

    /// Adjust scale (multiply/divide unscaled by power of 10)
    fn adjustScale(self: *const BigDecimal, new_scale: i32) !BigDecimal {
        if (new_scale == self.scale) {
            return self.clone();
        }

        var result = try self.clone();
        errdefer result.deinit();

        const diff: i64 = @as(i64, new_scale) - @as(i64, self.scale);

        if (diff > 0) {
            // Multiply by 10^diff
            var ten = try BigInt.fromInt(self.allocator, 10);
            defer ten.deinit();

            const steps: usize = @intCast(diff);
            for (0..steps) |_| {
                const new_unscaled = try result.unscaled.multiply(&ten);
                result.unscaled.deinit();
                result.unscaled = new_unscaled;
            }
        } else {
            // Divide by 10^(-diff)
            var ten = try BigInt.fromInt(self.allocator, 10);
            defer ten.deinit();

            const steps: usize = @intCast(-diff);
            for (0..steps) |_| {
                const new_unscaled = try result.unscaled.divide(&ten);
                result.unscaled.deinit();
                result.unscaled = new_unscaled;
            }
        }

        result.scale = new_scale;
        return result;
    }

    /// Round to specified scale
    pub fn round(self: *const BigDecimal, scale: i32) !BigDecimal {
        if (scale >= self.scale) {
            return self.adjustScale(scale);
        }

        var result = try self.clone();
        errdefer result.deinit();

        // Get rounding digit
        var ten = try BigInt.fromInt(self.allocator, 10);
        defer ten.deinit();

        var temp = try result.unscaled.clone();
        defer temp.deinit();

        const scale_diff: u64 = @intCast(@as(i64, self.scale) - @as(i64, scale));
        const pre_steps: usize = @intCast(scale_diff - 1);
        for (0..pre_steps) |_| {
            const divided = try temp.divide(&ten);
            temp.deinit();
            temp = divided;
        }

        var rounding_digit = try temp.mod(&ten);
        defer rounding_digit.deinit();

        // Preserve original sign because dividing e.g. -6 by 10 produces 0 (negative = false)
        const was_negative = self.unscaled.negative;

        // Divide to target scale
        const div_steps: usize = @intCast(scale_diff);
        for (0..div_steps) |_| {
            const divided = try result.unscaled.divide(&ten);
            result.unscaled.deinit();
            result.unscaled = divided;
        }

        // Round half away from zero
        if (!rounding_digit.isZero() and rounding_digit.digits[0] >= 5) {
            var one = try BigInt.fromInt(self.allocator, 1);
            defer one.deinit();

            if (was_negative) {
                const subtracted = try result.unscaled.subtract(&one);
                result.unscaled.deinit();
                result.unscaled = subtracted;
            } else {
                const added = try result.unscaled.add(&one);
                result.unscaled.deinit();
                result.unscaled = added;
            }
        }

        result.scale = scale;
        return result;
    }

    /// Compare two BigDecimals
    pub fn compare(self: *const BigDecimal, other: *const BigDecimal) !std.math.Order {
        const max_scale = @max(self.scale, other.scale);

        var self_adjusted = try self.adjustScale(max_scale);
        defer self_adjusted.deinit();

        var other_adjusted = try other.adjustScale(max_scale);
        defer other_adjusted.deinit();

        return self_adjusted.unscaled.compare(&other_adjusted.unscaled);
    }

    /// Absolute value
    pub fn abs(self: *const BigDecimal) !BigDecimal {
        return .{
            .allocator = self.allocator,
            .unscaled = try self.unscaled.abs(),
            .scale = self.scale,
        };
    }

    /// Negate
    pub fn negate(self: *const BigDecimal) !BigDecimal {
        return .{
            .allocator = self.allocator,
            .unscaled = try self.unscaled.negate(),
            .scale = self.scale,
        };
    }

    /// Convert to string
    pub fn toString(self: *const BigDecimal, allocator: std.mem.Allocator) ![]u8 {
        if (self.unscaled.isZero()) {
            return allocator.dupe(u8, "0");
        }

        if (self.scale <= 0) {
            const str = try self.unscaled.toString(allocator);
            errdefer allocator.free(str);

            if (self.scale < 0) {
                // Append zeros using unsigned abs to avoid -minInt(i32) overflow.
                const extra_zeros: usize = @intCast(@as(u64, @abs(self.scale)));
                const new_len = std.math.add(usize, str.len, extra_zeros) catch return error.OutOfMemory;
                const new_str = try allocator.alloc(u8, new_len);
                @memcpy(new_str[0..str.len], str);
                @memset(new_str[str.len..], '0');
                allocator.free(str);
                return new_str;
            }

            return str;
        }

        const unscaled_str = try self.unscaled.toString(allocator);
        defer allocator.free(unscaled_str);

        var result = std.ArrayList(u8).init(allocator);
        errdefer result.deinit();

        var str = unscaled_str;
        var negative = false;
        if (str[0] == '-') {
            negative = true;
            str = str[1..];
        }

        if (negative) {
            try result.append('-');
        }

        const scale_usize: usize = @intCast(self.scale);

        if (str.len <= scale_usize) {
            try result.appendSlice("0.");
            for (0..scale_usize - str.len) |_| {
                try result.append('0');
            }
            try result.appendSlice(str);
        } else {
            const decimal_pos = str.len - scale_usize;
            try result.appendSlice(str[0..decimal_pos]);
            try result.append('.');
            try result.appendSlice(str[decimal_pos..]);
        }

        return result.toOwnedSlice();
    }

    /// Convert to f64
    pub fn toFloat(self: *const BigDecimal) !f64 {
        const str = try self.toString(self.allocator);
        defer self.allocator.free(str);
        return std.fmt.parseFloat(f64, str) catch return error.InvalidFormat;
    }

    /// Format for printing
    pub fn format(self: BigDecimal, comptime fmt: []const u8, options: std.fmt.FormatOptions, writer: anytype) !void {
        _ = fmt;
        _ = options;

        const str = self.toString(self.allocator) catch return;
        defer self.allocator.free(str);
        try writer.writeAll(str);
    }
};

// ============================================================================
// Tests
// ============================================================================

test "BigInt from int" {
    var bi = try BigInt.fromInt(std.testing.allocator, 12345);
    defer bi.deinit();

    try std.testing.expectEqual(@as(?i64, 12345), bi.toInt());
}

test "BigInt from negative int" {
    var bi = try BigInt.fromInt(std.testing.allocator, -12345);
    defer bi.deinit();

    try std.testing.expectEqual(@as(?i64, -12345), bi.toInt());
    try std.testing.expect(bi.isNegative());
}

test "BigInt from string" {
    var bi = try BigInt.fromString(std.testing.allocator, "12345678901234567890");
    defer bi.deinit();

    const str = try bi.toString(std.testing.allocator);
    defer std.testing.allocator.free(str);

    try std.testing.expectEqualStrings("12345678901234567890", str);
}

test "BigInt add" {
    var a = try BigInt.fromInt(std.testing.allocator, 100);
    defer a.deinit();
    var b = try BigInt.fromInt(std.testing.allocator, 200);
    defer b.deinit();

    var sum = try a.add(&b);
    defer sum.deinit();

    try std.testing.expectEqual(@as(?i64, 300), sum.toInt());
}

test "BigInt multiply" {
    var a = try BigInt.fromInt(std.testing.allocator, 12345);
    defer a.deinit();
    var b = try BigInt.fromInt(std.testing.allocator, 67890);
    defer b.deinit();

    var prod = try a.multiply(&b);
    defer prod.deinit();

    try std.testing.expectEqual(@as(?i64, 838102050), prod.toInt());
}

test "BigInt divide" {
    var a = try BigInt.fromInt(std.testing.allocator, 1000);
    defer a.deinit();
    var b = try BigInt.fromInt(std.testing.allocator, 7);
    defer b.deinit();

    var quot = try a.divide(&b);
    defer quot.deinit();

    try std.testing.expectEqual(@as(?i64, 142), quot.toInt());
}

test "BigInt power" {
    var base = try BigInt.fromInt(std.testing.allocator, 2);
    defer base.deinit();

    var result = try base.pow(10);
    defer result.deinit();

    try std.testing.expectEqual(@as(?i64, 1024), result.toInt());
}

test "BigDecimal from string" {
    var bd = try BigDecimal.fromString(std.testing.allocator, "123.456");
    defer bd.deinit();

    const str = try bd.toString(std.testing.allocator);
    defer std.testing.allocator.free(str);

    try std.testing.expectEqualStrings("123.456", str);
}

test "BigDecimal add" {
    var a = try BigDecimal.fromString(std.testing.allocator, "10.5");
    defer a.deinit();
    var b = try BigDecimal.fromString(std.testing.allocator, "20.25");
    defer b.deinit();

    var sum = try a.add(&b);
    defer sum.deinit();

    const str = try sum.toString(std.testing.allocator);
    defer std.testing.allocator.free(str);

    try std.testing.expectEqualStrings("30.75", str);
}

test "BigDecimal multiply" {
    var a = try BigDecimal.fromString(std.testing.allocator, "12.5");
    defer a.deinit();
    var b = try BigDecimal.fromString(std.testing.allocator, "4.0");
    defer b.deinit();

    var prod = try a.multiply(&b);
    defer prod.deinit();

    const str = try prod.toString(std.testing.allocator);
    defer std.testing.allocator.free(str);

    try std.testing.expectEqualStrings("50.00", str);
}

test "BigDecimal round" {
    var bd = try BigDecimal.fromString(std.testing.allocator, "3.14159");
    defer bd.deinit();

    var rounded = try bd.round(2);
    defer rounded.deinit();

    const str = try rounded.toString(std.testing.allocator);
    defer std.testing.allocator.free(str);

    try std.testing.expectEqualStrings("3.14", str);
}
