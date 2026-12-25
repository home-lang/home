pub const css = @import("../css_parser.zig");
pub const Result = css.Result;
pub const Printer = css.Printer;
pub const PrintErr = css.PrintErr;

/// A quoted CSS string.
pub const CSSString = []const u8;
pub const CSSStringFns = struct {
    pub fn parse(input: *css.Parser) Result(CSSString) {
        return input.expectString();
    }

    pub fn toCss(this: *const []const u8, dest: *Printer) PrintErr!void {
        return css.serializer.serializeString(this.*, dest) catch return dest.addFmtError();
    }
};

const std = @import("std");

test "CSSString alias is a byte slice" {
    const s: CSSString = "hello";
    try std.testing.expectEqualStrings("hello", s);
}

test "CSSStringFns is the namespace struct" {
    // Compile-time existence check — exercising methods would trip
    // @compileError per stub policy.
    _ = CSSStringFns;
}
