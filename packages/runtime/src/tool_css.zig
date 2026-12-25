//! The CSS parser, minifier and printer (`css/`) for Home's tool runtime.
//!
//! The port imports `"bun"`/`"home"`. The full runtime graph cannot be linked
//! into the tool host, so this file is that module: it names the helpers the
//! port uses, from their own source files where those stand alone and as copies
//! of the `home.zig` definitions where they do not. `tool_css_link.zig` is what
//! the bundler calls.
const std = @import("std");
const builtin = @import("builtin");

pub const run = @import("tool_css_link.zig").run;

pub const css = @import("css/css_parser.zig");
pub const meta = @import("meta/meta.zig");
pub const bits = @import("meta/bits.zig");
pub const base64 = @import("base64/base64.zig");
pub const Wyhash11 = @import("wyhash/wyhash.zig").Wyhash11;
pub const wyhash = @import("wyhash/wyhash.zig");
pub const BabyList = @import("collections/baby_list.zig").BabyList;
pub const ComptimeStringMap = @import("collections/comptime_string_map.zig").ComptimeStringMap;
pub const ImportRecord = @import("options_types/import_record.zig").ImportRecord;
pub const ImportKind = @import("options_types/import_record.zig").ImportKind;

pub const OOM = error{OutOfMemory};
pub const JSError = error{ JSError, OutOfMemory, JSTerminated };
pub const default_allocator = std.heap.smp_allocator;
pub const callconv_inline: std.builtin.CallingConvention = if (builtin.mode == .debug) .auto else .@"inline";

pub const Environment = struct {
    pub const isDebug = builtin.mode == .debug;
    pub const allow_assert = isDebug;
    pub const ci_assert = false;
    pub const isWindows = builtin.os.tag == .windows;
};

pub fn assert(ok: bool) void {
    if (comptime Environment.isDebug) std.debug.assert(ok);
}

pub inline fn assert_eql(actual: anytype, expected: anytype) void {
    if (@inComptime()) {
        if (actual != expected) @compileError("values are not equal");
    } else assert(actual == expected);
}

pub inline fn debugAssert(ok: bool) void {
    assert(ok);
}

pub inline fn assertf(ok: bool, comptime format: []const u8, args: anytype) void {
    if (!ok) std.debug.panic(format, args);
}

pub inline fn unreachablePanic(comptime format: []const u8, args: anytype) noreturn {
    std.debug.panic(format, args);
}

pub fn outOfMemory() noreturn {
    @panic("out of memory");
}

fn HandleOomReturn(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |info| info.payload,
        .error_set => noreturn,
        else => T,
    };
}

pub fn handleOom(result: anytype) HandleOomReturn(@TypeOf(result)) {
    return switch (@typeInfo(@TypeOf(result))) {
        .error_union => result catch outOfMemory(),
        .error_set => outOfMemory(),
        else => result,
    };
}

pub fn create(allocator: std.mem.Allocator, comptime Type: type, value: Type) *Type {
    const created = handleOom(allocator.create(Type));
    created.* = value;
    return created;
}

pub inline fn take(val: anytype) ?@typeInfo(@typeInfo(@TypeOf(val)).pointer.child).optional.child {
    if (val.*) |v| {
        val.* = null;
        return v;
    }
    return null;
}

pub fn clear(value_ptr: anytype, allocator: anytype) void {
    const Child = @typeInfo(@TypeOf(value_ptr)).pointer.child;
    switch (@typeInfo(Child)) {
        .optional => |opt| {
            if (value_ptr.*) |*value| {
                if (comptime canDeinit(opt.child)) value.deinit(allocator);
            }
            value_ptr.* = null;
        },
        else => if (comptime canDeinit(Child)) value_ptr.deinit(allocator),
    }
}

fn canDeinit(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "deinit"),
        else => false,
    };
}

pub fn copy(comptime Type: type, dest: []Type, src: []const Type) void {
    @memmove(dest[0..src.len], src);
}

pub fn splitAtMut(comptime T: type, items: []T, index: usize) struct { []T, []T } {
    return .{ items[0..index], items[index..] };
}

pub fn wrappingNegation(value: anytype) @TypeOf(value) {
    return 0 -% value;
}

pub fn clamp(value: anytype, lower: anytype, upper: anytype) @TypeOf(value) {
    const T = @TypeOf(value);
    const min: T = @floatCast(lower);
    const max: T = @floatCast(upper);
    // Not `std.math.clamp`: a NaN has to stay one, as in Bun.
    if (value < min) return min;
    if (value > max) return max;
    return value;
}

pub fn pow(base: f64, exponent: f64) f64 {
    return std.math.pow(f64, base, exponent);
}

/// The C library's `pow`, as Bun uses: `std.math.pow` can differ in the last digit.
pub fn powf(base: anytype, exponent: anytype) @TypeOf(base) {
    const T = @TypeOf(base);
    const libc = struct {
        extern "c" fn powf(f32, f32) f32;
        extern "c" fn pow(f64, f64) f64;
    };
    const power = if (@typeInfo(@TypeOf(exponent)) == .int or @typeInfo(@TypeOf(exponent)) == .comptime_int) @as(T, @floatFromInt(exponent)) else @as(T, @floatCast(exponent));
    return switch (T) {
        f32 => libc.powf(base, power),
        f64 => libc.pow(base, power),
        else => @compileError("powf: unsupported type " ++ @typeName(T)),
    };
}

pub fn intFromFloat(comptime Int: type, value: anytype) Int {
    if (std.math.isNan(value)) return 0;
    const min_int = std.math.minInt(Int);
    const max_int = std.math.maxInt(Int);
    const truncated = @trunc(value);
    if (truncated > @as(f64, @floatFromInt(max_int))) return max_int;
    if (truncated < @as(f64, @floatFromInt(min_int))) return min_int;
    return @intFromFloat(truncated);
}

pub fn ComptimeEnumMap(comptime T: type) type {
    @setEvalBranchQuota(50_000);
    const values = std.enums.values(T);
    var entries: [values.len]struct { [:0]const u8, T } = undefined;
    for (values, &entries) |value, *entry| {
        entry.* = .{ @tagName(value), value };
    }
    return ComptimeStringMap(T, entries);
}

pub inline fn writeAnyToHasher(hasher: anytype, thing: anytype) void {
    hasher.update(std.mem.asBytes(&thing));
}

pub const StringArrayHashMapContext = struct {
    pub fn hash(_: @This(), s: []const u8) u32 {
        return @truncate(std.hash.Wyhash.hash(0, s));
    }

    pub fn eql(_: @This(), a: []const u8, b: []const u8, _: usize) bool {
        return std.mem.eql(u8, a, b);
    }
};

pub fn StringArrayHashMapUnmanaged(comptime Type: type) type {
    return std.ArrayHashMapUnmanaged([]const u8, Type, StringArrayHashMapContext, true);
}

pub fn StackFallbackAllocator(comptime size: usize) type {
    return struct {
        const Self = @This();
        const Fixed = std.heap.FixedBufferAllocator;

        buffer: [size]u8 = undefined,
        fixed_buffer_allocator: Fixed = undefined,
        fallback_allocator: std.mem.Allocator,

        pub fn get(self: *Self) std.mem.Allocator {
            self.fixed_buffer_allocator = Fixed.init(self.buffer[0..]);
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return Fixed.alloc(&self.fixed_buffer_allocator, len, alignment, ra) orelse
                self.fallback_allocator.rawAlloc(len, alignment, ra);
        }

        fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.fixed_buffer_allocator.ownsPtr(buf.ptr)) return Fixed.resize(&self.fixed_buffer_allocator, buf, alignment, new_len, ra);
            return self.fallback_allocator.rawResize(buf, alignment, new_len, ra);
        }

        fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.fixed_buffer_allocator.ownsPtr(buf.ptr)) return Fixed.remap(&self.fixed_buffer_allocator, buf, alignment, new_len, ra);
            return self.fallback_allocator.rawRemap(buf, alignment, new_len, ra);
        }

        fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.fixed_buffer_allocator.ownsPtr(buf.ptr)) return Fixed.free(&self.fixed_buffer_allocator, buf, alignment, ra);
            return self.fallback_allocator.rawFree(buf, alignment, ra);
        }
    };
}

pub fn stackFallback(comptime size: usize, fallback: std.mem.Allocator) StackFallbackAllocator(size) {
    return .{ .fallback_allocator = fallback };
}

/// Only the debug-build target overrides in `css/targets.zig` read this.
pub fn getenvZAnyCase(key: [:0]const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.c.environ[i]) |line_z| : (i += 1) {
        const line = std.mem.sliceTo(line_z, 0);
        const key_end = std.mem.indexOfScalar(u8, line, '=') orelse line.len;
        if (std.ascii.eqlIgnoreCase(line[0..key_end], key)) return line[@min(key_end + 1, line.len)..];
    }
    return null;
}

/// `bun.jsc.Node.Maybe` (`runtime/node.zig`) without its system-call and
/// JavaScript conversions.
pub fn Maybe(comptime ReturnTypeT: type, comptime ErrorTypeT: type) type {
    return union(Tag) {
        pub const ErrorType = ErrorTypeT;
        pub const ReturnType = ReturnTypeT;
        pub const Tag = enum { err, result };

        err: ErrorType,
        result: ReturnType,

        pub const success: @This() = .{ .result = std.mem.zeroes(ReturnType) };

        pub inline fn unwrapOr(this: @This(), default_value: ReturnType) ReturnType {
            return switch (this) {
                .result => |v| v,
                .err => default_value,
            };
        }

        pub inline fn initErr(e: ErrorType) Maybe(ReturnType, ErrorType) {
            return .{ .err = e };
        }

        pub inline fn initResult(result: ReturnType) Maybe(ReturnType, ErrorType) {
            return .{ .result = result };
        }

        pub inline fn asErr(this: *const @This()) ?ErrorType {
            return if (this.* == .err) this.err else null;
        }

        pub inline fn asValue(this: *const @This()) ?ReturnType {
            return if (this.* == .result) this.result else null;
        }

        pub inline fn isOk(this: *const @This()) bool {
            return this.* == .result;
        }

        pub inline fn isErr(this: *const @This()) bool {
            return this.* == .err;
        }

        pub inline fn mapErr(this: @This(), comptime E: type, err_fn: *const fn (ErrorTypeT) E) Maybe(ReturnType, E) {
            return switch (this) {
                .result => |v| .{ .result = v },
                .err => |e| .{ .err = err_fn(e) },
            };
        }

        pub inline fn toCssResult(this: @This()) Maybe(ReturnType, css.ParseError(css.ParserError)) {
            if (ErrorTypeT != css.BasicParseError) @compileError("expected a BasicParseError");
            return switch (this) {
                .result => |v| .{ .result = v },
                .err => |e| .{ .err = e.intoDefaultParseError() },
            };
        }
    };
}

pub const jsc = struct {
    pub const Node = struct {
        pub const Maybe = tool_css.Maybe;
    };
};

const tool_css = @This();

pub const allocators = struct {
    pub fn asStd(allocator: std.mem.Allocator) std.mem.Allocator {
        return allocator;
    }
};

pub const safety = struct {
    pub const CheckedAllocator = @import("safety/alloc.zig").CheckedAllocator;
};

pub const analytics = struct {
    pub const Features = struct {
        pub var todo_panic: usize = 0;
    };
};

pub const Output = struct {
    pub fn panic(comptime format: []const u8, args: anytype) noreturn {
        std.debug.panic(format, args);
    }

    /// Debug logging, which only Bun's debug builds print.
    pub fn scoped(comptime _: anytype, comptime _: anytype) fn (comptime []const u8, anytype) void {
        return struct {
            fn log(comptime _: []const u8, _: anytype) void {}
        }.log;
    }
};

pub const options = struct {
    pub const Loader = enum(u8) { css, file };
};

pub const transpiler = struct {
    pub const options = struct {
        pub const Target = enum { browser, bun, bun_macro, node, bake_server_components_ssr };
    };
};

pub const ast = struct {
    pub const Index = @import("ast/base.zig").Index;
    pub const Ref = @import("ast/base.zig").Ref;
    pub const Symbol = @import("ast/symbol.zig");
    pub const ImportItemStatus = enum(u2) { none, generated, missing };
    pub const G = struct {
        pub const NamespaceAlias = struct {
            namespace_ref: Ref,
            alias: []const u8,
            was_originally_property_access: bool = false,
            import_record_index: u32 = std.math.maxInt(u32),
        };
    };
};

pub const bundle_v2 = struct {
    pub const Index = ast.Index;
    pub const Ref = ast.Ref;
    pub const MangledProps = std.AutoArrayHashMapUnmanaged(Ref, []const u8);

    pub fn cheapPrefixNormalizer(prefix: []const u8, suffix: []const u8) [2][]const u8 {
        if (prefix.len == 0) {
            const bare = if (std.mem.startsWith(u8, suffix, "./")) suffix[2..] else suffix;
            return .{ if (std.mem.startsWith(u8, bare, "../")) "" else "./", bare };
        }
        const prefix_slash = strings.endsWithChar(prefix, '/') or (Environment.isWindows and strings.endsWithChar(prefix, '\\'));
        const suffix_slash = strings.startsWithChar(suffix, '/') or (Environment.isWindows and strings.startsWithChar(suffix, '\\'));
        if (prefix_slash and suffix_slash) return .{ prefix, suffix[1..] };
        return .{ prefix, if (std.mem.startsWith(u8, suffix, "./")) suffix[2..] else suffix };
    }
};

pub const fs = struct {
    pub const Path = struct {
        text: []const u8,
        pretty: []const u8,
        namespace: []const u8 = "file",

        pub fn init(text: []const u8) Path {
            return .{ .text = text, .pretty = text };
        }
    };
};

pub const path = struct {
    pub const Platform = enum {
        auto,

        pub fn isAbsolute(_: Platform, file: []const u8) bool {
            return std.fs.path.isAbsolute(file);
        }
    };

    threadlocal var relative_buffer: [16 * 1024]u8 = undefined;

    /// Both paths are absolute and normalized. The result lasts until the next
    /// call on this thread, as with `bun.path.relative`.
    pub fn relative(from: []const u8, to: []const u8) []const u8 {
        var from_parts = std.mem.tokenizeAny(u8, from, separators);
        var to_parts = std.mem.tokenizeAny(u8, to, separators);
        while (true) {
            const from_rest = from_parts;
            const to_rest = to_parts;
            const a = from_parts.next();
            const b = to_parts.next();
            if (a != null and b != null and std.mem.eql(u8, a.?, b.?)) continue;
            from_parts = from_rest;
            to_parts = to_rest;
            break;
        }
        var writer = std.Io.Writer.fixed(&relative_buffer);
        var first = true;
        while (from_parts.next()) |_| {
            writer.writeAll(if (first) ".." else "/..") catch return to;
            first = false;
        }
        while (to_parts.next()) |part| {
            if (!first) writer.writeByte('/') catch return to;
            writer.writeAll(part) catch return to;
            first = false;
        }
        return writer.buffered();
    }

    const separators = if (Environment.isWindows) "/\\" else "/";
};

pub const logger = struct {
    pub const Loc = struct {
        start: i32 = -1,

        pub const Empty = Loc{ .start = -1 };

        pub inline fn eql(loc: Loc, other: Loc) bool {
            return loc.start == other.start;
        }
    };

    pub const Range = struct {
        loc: Loc = Loc.Empty,
        len: i32 = 0,

        pub const None = none;
        pub const none = Range{};
    };

    pub const Location = struct {
        file: []const u8,
        namespace: []const u8 = "file",
        line: i32 = 0,
        column: i32 = 0,
        line_text: ?[]const u8 = null,
    };

    pub const Data = struct {
        text: []const u8,
        location: ?Location = null,
    };

    /// Collects the warnings of one stylesheet.
    pub const Log = struct {
        warnings: std.ArrayListUnmanaged(Data) = .empty,

        pub fn addWarningFmtLineCol(log: *Log, file: []const u8, line: u32, col: u32, allocator: std.mem.Allocator, comptime text: []const u8, args: anytype) OOM!void {
            return log.addWarningFmtLineColWithNotes(file, line, col, allocator, text, args, &.{});
        }

        pub fn addWarningFmtLineColWithNotes(log: *Log, file: []const u8, line: u32, col: u32, allocator: std.mem.Allocator, comptime text: []const u8, args: anytype, _: []const Data) OOM!void {
            try log.warnings.append(allocator, .{
                .text = try std.fmt.allocPrint(allocator, text, args),
                .location = .{ .file = file, .line = @intCast(line), .column = @intCast(col) },
            });
        }
    };
};

pub const fmt = struct {
    pub const FormatDouble = struct {
        /// `Number.prototype.toString`: the shortest digits that read back as
        /// the same double, in the notation ECMAScript chooses for them.
        pub fn dtoa(buf: *[124]u8, number: f64) []const u8 {
            if (std.math.isNan(number)) return "NaN";
            if (std.math.isInf(number)) return if (number < 0) "-Infinity" else "Infinity";
            if (number == 0) return write(buf, "0", .{});

            var scratch: [64]u8 = undefined;
            const shortest = std.fmt.bufPrint(&scratch, "{e}", .{@abs(number)}) catch unreachable;
            const split = std.mem.indexOfScalar(u8, shortest, 'e').?;
            const point = (std.fmt.parseInt(i32, shortest[split + 1 ..], 10) catch unreachable) + 1;
            var digit_buf: [32]u8 = undefined;
            var count: usize = 0;
            for (shortest[0..split]) |c| {
                if (c == '.') continue;
                digit_buf[count] = c;
                count += 1;
            }
            const digits = digit_buf[0..count];
            const len: i32 = @intCast(count);
            const sign = if (number < 0) "-" else "";
            const zeros = "000000000000000000000";

            if (point > 0 and point <= 21) {
                const whole: usize = @intCast(point);
                if (len <= point) return write(buf, "{s}{s}{s}", .{ sign, digits, zeros[0 .. whole - count] });
                return write(buf, "{s}{s}.{s}", .{ sign, digits[0..whole], digits[whole..] });
            }
            if (point > -6 and point <= 0) return write(buf, "{s}0.{s}{s}", .{ sign, zeros[0..@intCast(-point)], digits });
            const exponent = point - 1;
            return write(buf, "{s}{s}{s}{s}e{s}{d}", .{
                sign,                           digits[0..1],   if (count > 1) "." else "", digits[1..],
                if (exponent < 0) "-" else "+", @abs(exponent),
            });
        }

        fn write(buf: *[124]u8, comptime format: []const u8, args: anytype) []const u8 {
            return std.fmt.bufPrint(buf, format, args) catch unreachable;
        }
    };
};

pub const strings = struct {
    const unicode = @import("tool_glob_support").unicode;

    pub const unicode_replacement = 0xFFFD;
    pub const decodeWTF8RuneT = unicode.decodeWTF8RuneT;
    pub const encodeUTF8Comptime = unicode.encodeUTF8Comptime;
    pub const utf8ByteSequenceLengthUnsafe = unicode.utf8ByteSequenceLengthUnsafe;

    /// 0 for a byte that cannot start a sequence.
    pub fn utf8ByteSequenceLength(first_byte: u8) u3 {
        return std.unicode.utf8ByteSequenceLength(first_byte) catch 0;
    }

    pub fn eql(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    pub fn eqlComptime(a: []const u8, comptime b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    pub fn eqlComptimeIgnoreLen(a: anytype, comptime b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    pub fn eqlComptimeCheckLenWithType(comptime T: type, a: []const T, comptime b: []const T, comptime _: bool) bool {
        return std.mem.eql(T, a, b);
    }

    /// Compares `a.len` bytes.
    pub fn eqlCaseInsensitiveASCII(a: []const u8, b: []const u8, comptime check_len: bool) bool {
        if (if (check_len) a.len != b.len else a.len > b.len) return false;
        return std.ascii.eqlIgnoreCase(a, b[0..a.len]);
    }

    pub fn eqlCaseInsensitiveASCIIICheckLength(a: []const u8, b: []const u8) bool {
        return eqlCaseInsensitiveASCII(a, b, true);
    }

    pub fn eqlCaseInsensitiveASCIIIgnoreLength(a: []const u8, b: []const u8) bool {
        return eqlCaseInsensitiveASCII(a, b, false);
    }

    pub fn startsWithCaseInsensitiveAscii(self: []const u8, prefix: []const u8) bool {
        return self.len >= prefix.len and eqlCaseInsensitiveASCII(self[0..prefix.len], prefix, false);
    }

    pub fn startsWith(slice: []const u8, prefix: []const u8) bool {
        return std.mem.startsWith(u8, slice, prefix);
    }

    pub fn hasPrefixComptime(slice: []const u8, comptime prefix: []const u8) bool {
        return std.mem.startsWith(u8, slice, prefix);
    }

    pub fn startsWithChar(slice: []const u8, char: u8) bool {
        return slice.len > 0 and slice[0] == char;
    }

    pub fn endsWithChar(slice: []const u8, char: u8) bool {
        return slice.len > 0 and slice[slice.len - 1] == char;
    }

    pub fn trim(slice: []const u8, comptime values: []const u8) []const u8 {
        return std.mem.trim(u8, slice, values);
    }

    pub fn trimLeadingChar(slice: []const u8, char: u8) []const u8 {
        var i: usize = 0;
        while (i < slice.len and slice[i] == char) i += 1;
        return slice[i..];
    }

    pub fn trimLeadingPattern2(slice: []const u8, comptime byte1: u8, comptime byte2: u8) []const u8 {
        var rest = slice;
        while (rest.len >= 2 and rest[0] == byte1 and rest[1] == byte2) rest = rest[2..];
        return rest;
    }

    pub fn copyLowercase(in: []const u8, out: []u8) []const u8 {
        return std.ascii.lowerString(out, in);
    }

    pub fn indexOfAny(slice: []const u8, comptime needles: []const u8) ?usize {
        return std.mem.indexOfAny(u8, slice, needles);
    }

    pub fn splitFirst(self: []const u8) ?struct { first: u8, rest: []const u8 } {
        return if (self.len == 0) null else .{ .first = self[0], .rest = self[1..] };
    }

    pub fn splitFirstWithExpected(self: []const u8, comptime expected: u8) ?[]const u8 {
        return if (self.len > 0 and self[0] == expected) self[1..] else null;
    }

    /// Whether `idx` is not inside a UTF-8 sequence.
    pub fn isOnCharBoundary(self: []const u8, idx: usize) bool {
        if (idx == 0) return true;
        if (idx >= self.len) return idx == self.len;
        return self[idx] & 0xC0 != 0x80;
    }

    pub fn sortAsc(in: [][]const u8) void {
        std.sort.pdq([]const u8, in, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
    }
};

test "FormatDouble follows Number.prototype.toString" {
    const cases = .{
        .{ 0.0, "0" },                                         .{ -0.0, "0" },                                         .{ 1.0, "1" },
        .{ -1.5, "-1.5" },                                     .{ 100.0, "100" },                                      .{ 0.1, "0.1" },
        .{ 0.000001, "0.000001" },                             .{ 0.0000001, "1e-7" },                                 .{ 1e21, "1e+21" },
        .{ 123456789012345680000.0, "123456789012345680000" }, .{ 1.7976931348623157e308, "1.7976931348623157e+308" }, .{ 5e-324, "5e-324" },
        .{ @as(f64, @as(f32, 0.1)), "0.10000000149011612" },
    };
    inline for (cases) |case| {
        var buf: [124]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], fmt.FormatDouble.dtoa(&buf, case[0]));
    }
}

test "relative paths" {
    try std.testing.expectEqualStrings("b/c.css", path.relative("/a", "/a/b/c.css"));
    try std.testing.expectEqualStrings("../x.css", path.relative("/a/b", "/a/x.css"));
    try std.testing.expectEqualStrings("../../y/z", path.relative("/a/b", "/y/z"));
}

test {
    _ = @import("tool_css_link.zig");
}
