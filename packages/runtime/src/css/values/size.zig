pub const css = @import("../css_parser.zig");
const Result = css.Result;
const Printer = css.Printer;
const PrintErr = css.PrintErr;
const CSSNumberFns = css.css_values.number.CSSNumberFns;
const LengthPercentage = css.css_values.length.LengthPercentage;

/// A generic value that represents a value with two components, e.g. a border radius.
///
/// When serialized, only a single component will be written if both are equal.
pub fn Size2D(comptime T: type) type {
    return struct {
        a: T,
        b: T,

        fn parseVal(input: *css.Parser) Result(T) {
            return switch (T) {
                f32 => return CSSNumberFns.parse(input),
                LengthPercentage => return LengthPercentage.parse(input),
                else => T.parse(input),
            };
        }

        pub fn parse(input: *css.Parser) Result(Size2D(T)) {
            const first = switch (parseVal(input)) {
                .result => |vv| vv,
                .err => |e| return .{ .err = e },
            };
            const second = input.tryParse(parseVal, .{}).unwrapOr(first);
            return .{ .result = Size2D(T){
                .a = first,
                .b = second,
            } };
        }

        pub fn toCss(this: *const Size2D(T), dest: *css.Printer) css.PrintErr!void {
            try valToCss(&this.a, dest);
            if (!valEql(&this.b, &this.a)) {
                try dest.writeStr(" ");
                try valToCss(&this.b, dest);
            }
        }

        pub fn valToCss(val: *const T, dest: *css.Printer) css.PrintErr!void {
            return switch (T) {
                f32 => CSSNumberFns.toCss(val, dest),
                else => val.toCss(dest),
            };
        }

        pub fn isCompatible(this: *const @This(), browsers: bun.css.targets.Browsers) bool {
            return this.a.isCompatible(browsers) and this.b.isCompatible(browsers);
        }

        pub fn deepClone(this: *const @This(), allocator: std.mem.Allocator) @This() {
            return css.implementDeepClone(@This(), this, allocator);
        }

        pub inline fn valEql(lhs: *const T, rhs: *const T) bool {
            return switch (T) {
                f32 => lhs.* == rhs.*,
                else => lhs.eql(rhs),
            };
        }

        pub inline fn eql(lhs: *const @This(), rhs: *const @This()) bool {
            return switch (T) {
                f32 => lhs.a == rhs.b,
                else => lhs.a.eql(&rhs.b),
            };
        }
    };
}

const bun = @import("bun");
const std = @import("std");

test "Size2D(f32) holds two values" {
    const s = Size2D(f32){ .a = 1.0, .b = 2.0 };
    try std.testing.expectEqual(@as(f32, 1.0), s.a);
    try std.testing.expectEqual(@as(f32, 2.0), s.b);
}

test "Size2D(f32).valEql compares directly" {
    const a: f32 = 3.14;
    const b: f32 = 3.14;
    try std.testing.expect(Size2D(f32).valEql(&a, &b));
}

test "Size2D(f32).valEql returns false when unequal" {
    const a: f32 = 1.0;
    const b: f32 = 2.0;
    try std.testing.expect(!Size2D(f32).valEql(&a, &b));
}

test "Size2D(f32).deepClone is a shallow copy" {
    const s = Size2D(f32){ .a = 5.0, .b = 10.0 };
    const cloned = s.deepClone(std.testing.allocator);
    try std.testing.expectEqual(s.a, cloned.a);
    try std.testing.expectEqual(s.b, cloned.b);
}
