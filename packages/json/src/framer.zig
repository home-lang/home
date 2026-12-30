//! Zero-copy streaming RFC 8259 JSON value framer (RFC 0003 Wave 2).
//!
//! Splits an arbitrary byte stream (NDJSON, concatenated JSON, or chunked HTTP
//! bodies) into complete top-level JSON values:
//! - Emits `.chunk` (zero heap allocations) whenever a full value lies inside
//!   the current input chunk.
//! - Emits `.buffered` only when a value spans across chunk boundaries, bounded
//!   by `max_value_bytes` and `max_depth`.

const std = @import("std");

pub const FramerError = error{
    MaxDepthExceeded,
    ValueTooLarge,
    UnexpectedClosingDelimiter,
    UnterminatedValue,
    OutOfMemory,
};

pub const FramerConfig = struct {
    max_depth: usize = 128,
    max_value_bytes: usize = 1024 * 1024,
};

pub const ValueSpan = union(enum) {
    /// Zero-copy slice directly inside the chunk passed to `next`.
    chunk: []const u8,
    /// Slice inside the framer's internal buffer (valid until next `feed`/`next`).
    buffered: []const u8,

    pub fn bytes(self: ValueSpan) []const u8 {
        return switch (self) {
            .chunk => |s| s,
            .buffered => |s| s,
        };
    }
};

fn isJsonWhitespace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r' or b == '\n';
}

fn isPrimitiveDelimiter(b: u8) bool {
    return isJsonWhitespace(b) or b == '{' or b == '[' or b == '"';
}

pub const JsonFramer = struct {
    allocator: std.mem.Allocator,
    config: FramerConfig,
    buf: std.ArrayList(u8) = .empty,

    // Active value scan state
    active: bool = false,
    is_compound_or_string: bool = false,
    in_string: bool = false,
    escaped: bool = false,
    depth: usize = 0,
    /// Number of bytes seen in the currently active value.
    active_len: usize = 0,
    /// True once the active value had to be copied into `buf` across chunks.
    spilled: bool = false,

    pub fn init(allocator: std.mem.Allocator, config: FramerConfig) JsonFramer {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    pub fn deinit(self: *JsonFramer) void {
        self.buf.deinit(self.allocator);
    }

    fn resetActive(self: *JsonFramer) void {
        self.active = false;
        self.is_compound_or_string = false;
        self.in_string = false;
        self.escaped = false;
        self.depth = 0;
        self.active_len = 0;
        self.spilled = false;
        self.buf.clearRetainingCapacity();
    }

    /// Extract the next complete top-level JSON value from `chunk[cursor.*..]`,
    /// advancing `cursor.*`. Returns `null` when more input bytes are needed.
    pub fn nextValue(self: *JsonFramer, chunk: []const u8, cursor: *usize) FramerError!?ValueSpan {
        var i = cursor.*;

        // Skip inter-value whitespace when idle.
        if (!self.active) {
            while (i < chunk.len and isJsonWhitespace(chunk[i])) : (i += 1) {}
            cursor.* = i;
            if (i >= chunk.len) return null;

            self.active = true;
            self.spilled = false;
            self.active_len = 0;
            self.in_string = false;
            self.escaped = false;
            self.depth = 0;
            const first = chunk[i];
            self.is_compound_or_string = (first == '{' or first == '[' or first == '"');
        }

        const chunk_value_start = i;

        while (i < chunk.len) {
            const b = chunk[i];

            // For top-level primitives (numbers, true, false, null), whitespace
            // or a new compound/string starter terminates the primitive BEFORE `b`.
            if (!self.is_compound_or_string and self.active_len > 0 and isPrimitiveDelimiter(b)) {
                cursor.* = i;
                if (self.spilled) {
                    const out = self.buf.items;
                    self.active = false;
                    self.active_len = 0;
                    self.spilled = false;
                    return .{ .buffered = out };
                } else {
                    const slice = chunk[chunk_value_start..i];
                    self.resetActive();
                    return .{ .chunk = slice };
                }
            }

            self.active_len += 1;
            if (self.active_len > self.config.max_value_bytes) {
                self.resetActive();
                return error.ValueTooLarge;
            }

            if (self.spilled) {
                try self.buf.append(self.allocator, b);
            }

            var complete = false;
            if (self.in_string) {
                if (self.escaped) {
                    self.escaped = false;
                } else if (b == '\\') {
                    self.escaped = true;
                } else if (b == '"') {
                    self.in_string = false;
                    if (self.depth == 0) complete = true;
                }
            } else if (self.is_compound_or_string) {
                switch (b) {
                    '"' => self.in_string = true,
                    '{', '[' => {
                        self.depth += 1;
                        if (self.depth > self.config.max_depth) {
                            self.resetActive();
                            return error.MaxDepthExceeded;
                        }
                    },
                    '}', ']' => {
                        if (self.depth == 0) {
                            self.resetActive();
                            return error.UnexpectedClosingDelimiter;
                        }
                        self.depth -= 1;
                        if (self.depth == 0) complete = true;
                    },
                    else => {},
                }
            }

            i += 1;

            if (complete) {
                cursor.* = i;
                if (self.spilled) {
                    const out = self.buf.items;
                    self.active = false;
                    self.active_len = 0;
                    self.spilled = false;
                    return .{ .buffered = out };
                } else {
                    const slice = chunk[chunk_value_start..i];
                    self.resetActive();
                    return .{ .chunk = slice };
                }
            }
        }

        // Reached end of chunk mid-value: spill remaining bytes into `buf`.
        cursor.* = chunk.len;
        if (!self.spilled and chunk_value_start < chunk.len) {
            self.buf.clearRetainingCapacity();
            try self.buf.appendSlice(self.allocator, chunk[chunk_value_start..]);
            self.spilled = true;
        }
        return null;
    }

    /// Call at EOF to flush a trailing top-level primitive or detect truncation.
    pub fn finish(self: *JsonFramer) FramerError!?ValueSpan {
        if (!self.active) return null;
        if (!self.is_compound_or_string and self.active_len > 0 and self.spilled) {
            const out = self.buf.items;
            self.active = false;
            self.active_len = 0;
            self.spilled = false;
            return .{ .buffered = out };
        }
        self.resetActive();
        return error.UnterminatedValue;
    }
};

test "framer: zero-copy single chunk, 1-byte chunk streaming, and depth/size caps" {
    const alloc = std.testing.allocator;
    var framer = JsonFramer.init(alloc, .{ .max_depth = 4, .max_value_bytes = 64 });
    defer framer.deinit();

    // 1) Zero-copy within a single chunk
    const ndjson = "{\"a\": \"hi\\\"}\"}\n[1,2,3]\n42";
    var cur: usize = 0;

    const v1 = (try framer.nextValue(ndjson, &cur)).?;
    try std.testing.expect(v1 == .chunk);
    try std.testing.expectEqualStrings("{\"a\": \"hi\\\"}\"}", v1.bytes());

    const v2 = (try framer.nextValue(ndjson, &cur)).?;
    try std.testing.expect(v2 == .chunk);
    try std.testing.expectEqualStrings("[1,2,3]", v2.bytes());

    // Trailing `42` has no delimiter until EOF
    try std.testing.expect((try framer.nextValue(ndjson, &cur)) == null);
    const v3 = (try framer.finish()).?;
    try std.testing.expectEqualStrings("42", v3.bytes());

    // 2) Byte-by-byte streaming across chunks produces `.buffered`
    const payload = "{\"k\":[true,null]}";
    var found: ?[]const u8 = null;
    for (0..payload.len) |idx| {
        var c: usize = 0;
        if (try framer.nextValue(payload[idx .. idx + 1], &c)) |span| {
            try std.testing.expect(span == .buffered);
            found = span.bytes();
        }
    }
    try std.testing.expectEqualStrings(payload, found.?);

    // 3) Adversarial nesting exceeds `max_depth = 4`
    var c_bad: usize = 0;
    try std.testing.expectError(error.MaxDepthExceeded, framer.nextValue("[[[[[1]]]]]", &c_bad));

    // 4) Oversized value rejected immediately
    var c_big: usize = 0;
    const oversized = "\"" ++ @as([70]u8, @splat('a')) ++ "\"";
    try std.testing.expectError(error.ValueTooLarge, framer.nextValue(oversized, &c_big));
}
