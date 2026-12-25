pub const css = @import("../css_parser.zig");
const Result = css.Result;
const Printer = css.Printer;
const PrintErr = css.PrintErr;
const Calc = css.css_values.calc.Calc;

pub const CSSNumber = f32;
pub const CSSNumberFns = struct {
    pub fn parse(input: *css.Parser) Result(CSSNumber) {
        if (input.tryParse(Calc(f32).parse, .{}).asValue()) |calc_value| {
            switch (calc_value) {
                .value => |v| return .{ .result = v.* },
                .number => |n| return .{ .result = n },
                // Numbers are always compatible, so they will always compute to a value.
                else => return .{ .err = input.newCustomError(css.ParserError.invalid_value) },
            }
        }

        return input.expectNumber();
    }

    pub fn toCss(this: *const CSSNumber, dest: *Printer) PrintErr!void {
        const number: f32 = this.*;
        if (number != 0.0 and @abs(number) < 1.0) {
            var dtoa_buf: [129]u8 = undefined;
            const str, _ = try css.dtoa_short(&dtoa_buf, number, 6);
            if (number < 0.0) {
                try dest.writeChar('-');
                try dest.writeStr(bun.strings.trimLeadingPattern2(str, '-', '0'));
            } else {
                try dest.writeStr(bun.strings.trimLeadingChar(str, '0'));
            }
        } else {
            return css.to_css.float32(number, dest) catch {
                return dest.addFmtError();
            };
        }
    }

    pub fn tryFromAngle(_: css.css_values.angle.Angle) ?CSSNumber {
        return null;
    }

    pub fn sign(this: *const CSSNumber) f32 {
        if (this.* == 0.0) return if (css.signfns.isSignPositive(this.*)) 0.0 else 0.0;
        return css.signfns.signum(this.*);
    }
};

/// A CSS [`<integer>`](https://www.w3.org/TR/css-values-4/#integers) value.
pub const CSSInteger = i32;
pub const CSSIntegerFns = struct {
    pub fn parse(input: *css.Parser) Result(CSSInteger) {
        // TODO: calc??
        return input.expectInteger();
    }
    pub inline fn toCss(this: *const CSSInteger, dest: *Printer) PrintErr!void {
        try css.to_css.integer(i32, this.*, dest);
    }
};

const bun = @import("bun");

const std = @import("std");

test "CSSNumber is an f32 alias" {
    const n: CSSNumber = 1.5;
    try std.testing.expectEqual(@as(f32, 1.5), n);
}

test "CSSInteger is an i32 alias" {
    const n: CSSInteger = -42;
    try std.testing.expectEqual(@as(i32, -42), n);
}

test "CSSNumberFns.sign returns 0 for zero" {
    const z: CSSNumber = 0.0;
    try std.testing.expectEqual(@as(f32, 0.0), CSSNumberFns.sign(&z));
}

test "CSSNumberFns.sign returns 1 for positive" {
    const p: CSSNumber = 7.0;
    try std.testing.expectEqual(@as(f32, 1.0), CSSNumberFns.sign(&p));
}

test "CSSNumberFns.sign returns -1 for negative" {
    const n: CSSNumber = -3.0;
    try std.testing.expectEqual(@as(f32, -1.0), CSSNumberFns.sign(&n));
}
