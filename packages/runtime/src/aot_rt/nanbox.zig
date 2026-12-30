//! 64-bit NaN-boxed `Value` representation for Home's Zero-JIT AOT Runtime (`libhome-aot-rt`, D017).
//!
//! Bit-for-bit compatible with `pantry/zig-js/src/nanbox.zig`:
//!   - Any non-boxed 64-bit pattern is an IEEE-754 `f64` (with NaN canonicalized to `CANON_NAN`).
//!   - Boxed values occupy the negative quiet-NaN space: `(bits & BOX_MASK) == BOX_MASK`.
//!   - Bits 50..48 carry a 3-bit `Tag`; bits 47..0 carry a 48-bit payload (pointer or bool/int).

const std = @import("std");

pub const BOX_MASK: u64 = 0xFFF8_0000_0000_0000;
pub const CANON_NAN: u64 = 0x7FF8_0000_0000_0000;
pub const TAG_SHIFT: u6 = 48;
pub const PAYLOAD_MASK: u64 = 0x0000_FFFF_FFFF_FFFF;

pub const Tag = enum(u3) {
    object = 1,
    string = 2,
    boolean = 3,
    undefined = 4,
    null = 5,
    closure = 6,
    array = 7,
};

pub const Value = enum(u64) {
    _,

    pub inline fn bits(self: Value) u64 {
        return @intFromEnum(self);
    }

    pub inline fn fromBits(b: u64) Value {
        return @enumFromInt(b);
    }

    inline fn boxed(t: Tag, raw_payload: u64) Value {
        return fromBits(BOX_MASK | (@as(u64, @intFromEnum(t)) << TAG_SHIFT) | (raw_payload & PAYLOAD_MASK));
    }

    pub inline fn fromNumber(n: f64) Value {
        if (std.math.isNan(n)) return fromBits(CANON_NAN);
        return fromBits(@bitCast(n));
    }

    pub inline fn fromI64(n: i64) Value {
        return fromNumber(@floatFromInt(n));
    }

    pub inline fn fromI32(n: i32) Value {
        return fromNumber(@floatFromInt(n));
    }

    pub inline fn fromBool(b: bool) Value {
        return boxed(.boolean, @intFromBool(b));
    }

    pub inline fn undefinedVal() Value {
        return boxed(.undefined, 0);
    }

    pub inline fn nullVal() Value {
        return boxed(.null, 0);
    }

    pub inline fn fromObjectPtr(ptr: *anyopaque) Value {
        return boxed(.object, @intFromPtr(ptr));
    }

    pub inline fn fromStringPtr(ptr: *anyopaque) Value {
        return boxed(.string, @intFromPtr(ptr));
    }

    pub inline fn fromClosurePtr(ptr: *anyopaque) Value {
        return boxed(.closure, @intFromPtr(ptr));
    }

    pub inline fn fromArrayPtr(ptr: *anyopaque) Value {
        return boxed(.array, @intFromPtr(ptr));
    }

    pub inline fn isNumber(self: Value) bool {
        // Negative quiet-NaN bit patterns with rawTag() == 0 (e.g. hardware x86-64
        // indefinite NaN 0xFFF8_0000_0000_0000) are IEEE-754 NaN numbers, not boxed tags.
        return (self.bits() & BOX_MASK) != BOX_MASK or self.rawTag() == 0;
    }

    pub inline fn rawTag(self: Value) u3 {
        return @truncate(self.bits() >> TAG_SHIFT);
    }

    pub inline fn tag(self: Value) ?Tag {
        if (self.isNumber()) return null;
        return switch (self.rawTag()) {
            1 => .object,
            2 => .string,
            3 => .boolean,
            4 => .undefined,
            5 => .null,
            6 => .closure,
            7 => .array,
            else => null,
        };
    }

    pub inline fn isHeapPtr(self: Value) bool {
        const t = self.tag() orelse return false;
        return t == .object or t == .string or t == .closure or t == .array;
    }

    pub inline fn payload(self: Value) u64 {
        return self.bits() & PAYLOAD_MASK;
    }

    pub inline fn asPtr(self: Value, comptime T: type) *T {
        return @ptrFromInt(@as(usize, @intCast(self.payload())));
    }

    /// The cell of a `.string` value, or null when it is a string of compiled code, which starts
    /// with a pointer and a length instead of a GC header.
    pub fn strCell(self: Value) ?*const StrCell {
        const word = self.asPtr(GcHeader).word;
        // Apart from the flag bits, the header of a string cell is one constant. It is far too
        // small to be a pointer.
        const flags: u64 = 0xF0;
        return if (word & ~flags == GcHeader.init(.string, @sizeOf(StrCell), false).word) self.asPtr(StrCell) else null;
    }

    /// The bytes of a `.string` value of either layout.
    pub fn strSlice(self: Value) []const u8 {
        if (self.strCell()) |cell| return cell.slice();
        const raw = self.asPtr(extern struct { ptr: [*]const u8, len: u64 });
        return raw.ptr[0..@intCast(raw.len)];
    }

    pub inline fn asNumber(self: Value) f64 {
        std.debug.assert(self.isNumber());
        return @bitCast(self.bits());
    }

    pub inline fn asBool(self: Value) bool {
        return self.payload() != 0;
    }

    pub fn toBoolean(self: Value) bool {
        if (self.isNumber()) {
            const n = self.asNumber();
            return n != 0.0 and !std.math.isNan(n);
        }
        return switch (self.tag() orelse return false) {
            .undefined, .null => false,
            .boolean => self.asBool(),
            .object, .closure, .array => true,
            .string => blk: {
                break :blk self.strSlice().len > 0;
            },
        };
    }

    pub fn toNumber(self: Value) f64 {
        if (self.isNumber()) return self.asNumber();
        return switch (self.tag() orelse return std.math.nan(f64)) {
            .undefined => std.math.nan(f64),
            .null => 0.0,
            .boolean => if (self.asBool()) 1.0 else 0.0,
            .string => blk: {
                const trimmed = std.mem.trim(u8, self.strSlice(), " \t\r\n");
                if (trimmed.len == 0) break :blk 0.0;
                break :blk std.fmt.parseFloat(f64, trimmed) catch std.math.nan(f64);
            },
            .object, .closure, .array => std.math.nan(f64),
        };
    }

    pub fn strictEquals(a: Value, b: Value) bool {
        if (a.isNumber() and b.isNumber()) {
            return a.asNumber() == b.asNumber();
        }
        if (a.bits() == b.bits()) return true;
        if (a.tag() == .string and b.tag() == .string) {
            if (a.strCell()) |sa| {
                if (b.strCell()) |sb| {
                    if (sa.hash != 0 and sb.hash != 0 and sa.hash != sb.hash) return false;
                }
            }
            return std.mem.eql(u8, a.strSlice(), b.strSlice());
        }
        return false;
    }

    pub fn looseEquals(a: Value, b: Value) bool {
        if (a.isNumber() == b.isNumber() and a.tag() == b.tag()) {
            return strictEquals(a, b);
        }
        const ta = a.tag();
        const tb = b.tag();
        if ((ta == .null and tb == .undefined) or (ta == .undefined and tb == .null)) {
            return true;
        }
        // ECMA-262 §7.2.14: null and undefined ONLY loosely equal each other (never 0, false, or "").
        if (ta == .null or ta == .undefined or tb == .null or tb == .undefined) {
            return false;
        }
        if (a.isNumber() or b.isNumber() or ta == .boolean or tb == .boolean) {
            return a.toNumber() == b.toNumber();
        }
        return false;
    }
};

/// GC cell kind tag stored in the low 4 bits of `GcHeader.flags`.
pub const CellKind = enum(u4) {
    free = 0,
    aot_object = 1,
    string = 2,
    array = 3,
    closure = 4,
    cell = 5,
    promise = 6,
    async_state = 7,
};

/// Common 8-byte GC header prefixed to every heap-allocated AOT runtime object.
pub const GcHeader = extern struct {
    /// Bits 0..3: CellKind
    /// Bit 4: is_static (.rodata, never collected/moved)
    /// Bit 5: marked
    /// Bit 6: forwarded (during moving nursery compaction)
    /// Bit 7: old_gen
    /// Bits 8..31: size_bytes (up to 16 MiB per cell)
    /// Bits 32..63: age / aux
    word: u64 = 0,

    /// Maximum encodable cell size in the 24-bit size field (16 MiB - 1).
    pub const MAX_SIZE_BYTES: u32 = 0x00FF_FFFF;

    pub fn init(cell_kind: CellKind, size_bytes: u32, is_static: bool) GcHeader {
        std.debug.assert(size_bytes <= MAX_SIZE_BYTES);
        var w: u64 = @intFromEnum(cell_kind);
        if (is_static) w |= (1 << 4);
        w |= (@as(u64, size_bytes & MAX_SIZE_BYTES) << 8);
        return .{ .word = w };
    }

    pub inline fn kind(self: GcHeader) CellKind {
        return @enumFromInt(@as(u4, @truncate(self.word & 0xF)));
    }

    pub inline fn isStatic(self: GcHeader) bool {
        return (self.word & (1 << 4)) != 0;
    }

    pub inline fn isMarked(self: GcHeader) bool {
        return (self.word & (1 << 5)) != 0;
    }

    pub inline fn setMarked(self: *GcHeader, m: bool) void {
        if (m) self.word |= (1 << 5) else self.word &= ~@as(u64, 1 << 5);
    }

    pub inline fn isForwarded(self: GcHeader) bool {
        return (self.word & (1 << 6)) != 0;
    }

    pub inline fn setForwarded(self: *GcHeader, f: bool) void {
        if (f) self.word |= (1 << 6) else self.word &= ~@as(u64, 1 << 6);
    }

    pub inline fn sizeBytes(self: GcHeader) u32 {
        return @truncate((self.word >> 8) & 0x00FF_FFFF);
    }
};

/// Read-only `.rodata` OR GC-heap UTF-8 string cell (`Tag.string`).
pub const StrCell = extern struct {
    gc: GcHeader,
    ptr: [*]const u8,
    len: u32,
    hash: u32,

    pub fn initStatic(bytes: []const u8) StrCell {
        return .{
            .gc = GcHeader.init(.string, @sizeOf(StrCell), true),
            .ptr = bytes.ptr,
            .len = @intCast(bytes.len),
            .hash = fnv1a32(bytes),
        };
    }

    pub inline fn slice(self: *const StrCell) []const u8 {
        return self.ptr[0..self.len];
    }
};

pub fn fnv1a32(bytes: []const u8) u32 {
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return if (h == 0) 1 else h;
}

test "nanbox encodes numbers, booleans, null, undefined, and pointers accurately" {
    const testing = std.testing;
    const n = Value.fromNumber(42.5);
    try testing.expect(n.isNumber());
    try testing.expectEqual(@as(f64, 42.5), n.asNumber());
    try testing.expect(n.toBoolean());

    const zero = Value.fromNumber(0.0);
    try testing.expect(!zero.toBoolean());

    const nan = Value.fromNumber(std.math.nan(f64));
    try testing.expect(nan.isNumber());
    try testing.expect(std.math.isNan(nan.asNumber()));
    try testing.expect(!Value.strictEquals(nan, nan));

    try testing.expectEqual(Tag.undefined, Value.undefinedVal().tag().?);
    try testing.expectEqual(Tag.null, Value.nullVal().tag().?);
    try testing.expect(Value.looseEquals(Value.nullVal(), Value.undefinedVal()));
    try testing.expect(!Value.strictEquals(Value.nullVal(), Value.undefinedVal()));

    const compiled: extern struct { ptr: [*]const u8, len: u64 } = .{ .ptr = "hello", .len = 5 };
    const cv = Value.fromStringPtr(@constCast(&compiled));
    var s0 = StrCell.initStatic("hello");
    try testing.expect(cv.strCell() == null);
    try testing.expectEqualStrings("hello", cv.strSlice());
    try testing.expect(cv.toBoolean());
    try testing.expect(Value.strictEquals(cv, Value.fromStringPtr(&s0)));
    var s1 = StrCell.initStatic("hello");
    var s2 = StrCell.initStatic("hello");
    const v1 = Value.fromStringPtr(&s1);
    const v2 = Value.fromStringPtr(&s2);
    try testing.expect(Value.strictEquals(v1, v2));
    try testing.expect(v1.toBoolean());
}
