const std = @import("std");
const Type = @import("type_system.zig").Type;
const ast = @import("ast");

/// Bounds checking mode
pub const BoundsCheckMode = enum(u8) {
    /// No bounds checking (unsafe, fast)
    Unchecked = 0,
    /// Runtime bounds checks (safe, some overhead)
    Runtime = 1,
    /// Compile-time bounds verification (safest)
    CompileTime = 2,
    /// Debug mode only
    Debug = 3,
};

/// Array/slice bounds information
pub const BoundsInfo = struct {
    /// Known length (if constant)
    known_length: ?usize,
    /// Minimum possible length
    min_length: usize,
    /// Maximum possible length
    max_length: ?usize,

    pub fn init(len: ?usize) BoundsInfo {
        if (len) |l| {
            return .{
                .known_length = l,
                .min_length = l,
                .max_length = l,
            };
        }
        return .{
            .known_length = null,
            .min_length = 0,
            .max_length = null,
        };
    }

    pub fn unknown() BoundsInfo {
        return .{
            .known_length = null,
            .min_length = 0,
            .max_length = null,
        };
    }

    pub fn constant(len: usize) BoundsInfo {
        return .{
            .known_length = len,
            .min_length = len,
            .max_length = len,
        };
    }

    /// Check if index is definitely in bounds
    pub fn isInBounds(self: BoundsInfo, index: IndexRange) bool {
        if (self.known_length) |len| {
            return index.min_index >= 0 and @as(i128, index.max_index) < @as(i128, len);
        }
        if (self.min_length > 0) {
            return index.min_index >= 0 and @as(i128, index.max_index) < @as(i128, self.min_length);
        }
        return false;
    }

    /// Check if index might be out of bounds
    pub fn mightBeOutOfBounds(self: BoundsInfo, index: IndexRange) bool {
        if (self.known_length) |len| {
            return @as(i128, index.max_index) >= @as(i128, len) or index.min_index < 0;
        }
        if (self.min_length > 0 and index.min_index >= 0 and @as(i128, index.max_index) < @as(i128, self.min_length)) {
            return false;
        }
        // Unknown length - might be out of bounds
        return true;
    }
};

/// Index range for static analysis
pub const IndexRange = struct {
    min_index: i64,
    max_index: i64,

    pub fn init(min: i64, max: i64) IndexRange {
        return .{ .min_index = min, .max_index = max };
    }

    pub fn constant(index: i64) IndexRange {
        return .{ .min_index = index, .max_index = index };
    }

    pub fn unknown() IndexRange {
        return .{
            .min_index = std.math.minInt(i64),
            .max_index = std.math.maxInt(i64),
        };
    }

    pub fn isDefinitelyValid(self: IndexRange, bounds: BoundsInfo) bool {
        if (bounds.known_length) |len| {
            return self.min_index >= 0 and @as(i128, self.max_index) < @as(i128, len);
        }
        if (bounds.min_length > 0) {
            return self.min_index >= 0 and @as(i128, self.max_index) < @as(i128, bounds.min_length);
        }
        return false;
    }

    pub fn isDefinitelyInvalid(self: IndexRange, bounds: BoundsInfo) bool {
        // Definitely invalid if EVERY value in [min_index, max_index] is negative
        if (self.max_index < 0) return true;

        // Definitely invalid if EVERY value in [min_index, max_index] is >= known or maximum length
        if (bounds.known_length) |len| {
            return @as(i128, self.min_index) >= @as(i128, len);
        }
        if (bounds.max_length) |hi| {
            return @as(i128, self.min_index) >= @as(i128, hi);
        }

        return false;
    }
};

/// Bounds checking tracker
pub const BoundsTracker = struct {
    allocator: std.mem.Allocator,
    /// Default checking mode
    default_mode: BoundsCheckMode,
    /// Array/slice bounds information
    array_bounds: std.StringHashMap(BoundsInfo),
    /// Index ranges for variables
    index_ranges: std.StringHashMap(IndexRange),
    /// Checked indices (after bounds check)
    checked_indices: std.StringHashMap(bool),
    /// Errors found
    errors: std.ArrayList(BoundsError),
    /// Warnings
    warnings: std.ArrayList(BoundsWarning),

    pub fn init(allocator: std.mem.Allocator) BoundsTracker {
        return .{
            .allocator = allocator,
            .default_mode = .Runtime,
            .array_bounds = std.StringHashMap(BoundsInfo).init(allocator),
            .index_ranges = std.StringHashMap(IndexRange).init(allocator),
            .checked_indices = std.StringHashMap(bool).init(allocator),
            .errors = std.ArrayList(BoundsError).empty,
            .warnings = std.ArrayList(BoundsWarning).empty,
        };
    }

    pub fn deinit(self: *BoundsTracker) void {
        self.array_bounds.deinit();
        self.index_ranges.deinit();
        var it = self.checked_indices.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.checked_indices.deinit();
        // Errors hold owned message strings; free before releasing the list.
        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        self.errors.deinit(self.allocator);
        for (self.warnings.items) |w| {
            self.allocator.free(w.message);
        }
        self.warnings.deinit(self.allocator);
    }

    /// Discard bounds facts that belong to the previous function while
    /// preserving diagnostics already collected for the program.
    pub fn clearFlowFacts(self: *BoundsTracker) void {
        self.array_bounds.clearRetainingCapacity();
        self.index_ranges.clearRetainingCapacity();
        var it = self.checked_indices.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.checked_indices.clearRetainingCapacity();
    }

    pub fn forgetBounds(self: *BoundsTracker, array_name: []const u8) void {
        _ = self.array_bounds.remove(array_name);
        // Evict any cached `array_name[...]` check keys so stale bounds checks
        // from before a resize/reassignment are never reused.
        var to_remove = std.ArrayList([]const u8).empty;
        defer to_remove.deinit(self.allocator);
        var it = self.checked_indices.keyIterator();
        while (it.next()) |key| {
            if (key.*.len > array_name.len and
                std.mem.startsWith(u8, key.*, array_name) and
                key.*[array_name.len] == '[')
            {
                to_remove.append(self.allocator, key.*) catch {};
            }
        }
        for (to_remove.items) |k| {
            if (self.checked_indices.fetchRemove(k)) |removed| {
                self.allocator.free(removed.key);
            }
        }
    }

    pub fn errorItems(self: *const BoundsTracker) []const BoundsError {
        return self.errors.items;
    }

    pub fn setMode(self: *BoundsTracker, mode: BoundsCheckMode) void {
        self.default_mode = mode;
    }

    /// Set bounds information for an array
    pub fn setBounds(self: *BoundsTracker, array_name: []const u8, bounds: BoundsInfo) !void {
        try self.array_bounds.put(array_name, bounds);
    }

    /// Get bounds information for an array
    pub fn getBounds(self: *BoundsTracker, array_name: []const u8) BoundsInfo {
        return self.array_bounds.get(array_name) orelse BoundsInfo.unknown();
    }

    /// Set index range for a variable
    pub fn setIndexRange(self: *BoundsTracker, var_name: []const u8, range: IndexRange) !void {
        try self.index_ranges.put(var_name, range);
    }

    /// Get index range for a variable
    pub fn getIndexRange(self: *BoundsTracker, var_name: []const u8) IndexRange {
        return self.index_ranges.get(var_name) orelse IndexRange.unknown();
    }

    /// Render the size of an array's bounds for inclusion in an error message.
    /// Returns an owned string. Caller must free.
    fn renderArraySize(self: *BoundsTracker, bounds: BoundsInfo) ![]const u8 {
        if (bounds.known_length) |len| {
            return try std.fmt.allocPrint(self.allocator, "{d}", .{len});
        }
        if (bounds.max_length) |hi| {
            return try std.fmt.allocPrint(self.allocator, "{d}..{d}", .{ bounds.min_length, hi });
        }
        return try std.fmt.allocPrint(self.allocator, ">={d}", .{bounds.min_length});
    }

    /// Render an index range succinctly: "5" if single, "[2..7]" if a range.
    fn renderIndex(self: *BoundsTracker, index: IndexRange) ![]const u8 {
        if (index.min_index == index.max_index) {
            return try std.fmt.allocPrint(self.allocator, "{d}", .{index.min_index});
        }
        return try std.fmt.allocPrint(
            self.allocator,
            "[{d}..{d}]",
            .{ index.min_index, index.max_index },
        );
    }

    /// Check array access
    pub fn checkAccess(
        self: *BoundsTracker,
        array_name: []const u8,
        index: IndexRange,
        loc: ast.SourceLocation,
    ) !void {
        const bounds = self.getBounds(array_name);

        // Check if definitely out of bounds
        if (index.isDefinitelyInvalid(bounds)) {
            const size_str = try self.renderArraySize(bounds);
            defer self.allocator.free(size_str);
            const idx_str = try self.renderIndex(index);
            defer self.allocator.free(idx_str);
            try self.addError(.{
                .kind = .DefinitelyOutOfBounds,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "index out of bounds: array `{s}` has length {s}, but the index is {s}\n  hint: valid indices for `{s}` are 0..{s}",
                    .{ array_name, size_str, idx_str, array_name, size_str },
                ),
                .location = loc,
                .array_name = array_name,
                .index = index,
            });
            return;
        }

        // Check if definitely in bounds
        if (index.isDefinitelyValid(bounds)) {
            // Definitely safe!
            return;
        }

        // Possibly out of bounds - need runtime check
        if (self.default_mode == .CompileTime or self.default_mode == .Runtime) {
            // Check if already verified
            const check_key = try std.fmt.allocPrint(
                self.allocator,
                "{s}[{}-{}]",
                .{ array_name, index.min_index, index.max_index },
            );
            defer self.allocator.free(check_key);

            if (self.checked_indices.get(check_key)) |_| {
                // Already checked
                return;
            }

            if (bounds.mightBeOutOfBounds(index)) {
                const size_str = try self.renderArraySize(bounds);
                defer self.allocator.free(size_str);
                const idx_str = try self.renderIndex(index);
                defer self.allocator.free(idx_str);
                try self.addError(.{
                    .kind = .PossiblyOutOfBounds,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "potentially out-of-bounds index {s} into array `{s}` (length {s})\n  hint: insert a runtime bounds check or narrow the index type",
                        .{ idx_str, array_name, size_str },
                    ),
                    .location = loc,
                    .array_name = array_name,
                    .index = index,
                });
            }
        }
    }

    /// Record bounds check
    pub fn recordBoundsCheck(
        self: *BoundsTracker,
        array_name: []const u8,
        index: IndexRange,
    ) !void {
        const check_key = try std.fmt.allocPrint(
            self.allocator,
            "{s}[{}-{}]",
            .{ array_name, index.min_index, index.max_index },
        );
        if (self.checked_indices.contains(check_key)) {
            self.allocator.free(check_key);
            return;
        }
        errdefer self.allocator.free(check_key);
        try self.checked_indices.put(check_key, true);
    }

    /// Check slice operation (`arr[start..end]` where `0 <= start <= end <= len`)
    pub fn checkSlice(
        self: *BoundsTracker,
        array_name: []const u8,
        start: IndexRange,
        end: IndexRange,
        loc: ast.SourceLocation,
    ) !BoundsInfo {
        const bounds = self.getBounds(array_name);

        // `start` and `end` in a slice may equal `len` (e.g. `arr[0..len]` or empty `arr[len..len]`).
        // Compare in i128 so `len > maxInt(i64)` never panics in `@intCast`.
        if (bounds.known_length) |len| {
            const len_i128: i128 = @as(i128, len);
            if (start.max_index < 0 or @as(i128, start.min_index) > len_i128 or
                end.max_index < 0 or @as(i128, end.min_index) > len_i128)
            {
                try self.addError(.{
                    .kind = .InvalidSlice,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Invalid slice bounds [{}, {}]..[{}, {}] for array `{s}` of length {d}",
                        .{ start.min_index, start.max_index, end.min_index, end.max_index, array_name, len },
                    ),
                    .location = loc,
                    .array_name = array_name,
                    .index = end,
                });
            }
        } else if (start.max_index < 0 or end.max_index < 0) {
            try self.addError(.{
                .kind = .InvalidSlice,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Negative slice bound on array `{s}`",
                    .{array_name},
                ),
                .location = loc,
                .array_name = array_name,
                .index = start,
            });
        }

        // Check that start <= end
        if (start.min_index > end.max_index) {
            try self.addError(.{
                .kind = .InvalidSlice,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Invalid slice: start [{}, {}] > end [{}, {}]",
                    .{ start.min_index, start.max_index, end.min_index, end.max_index },
                ),
                .location = loc,
                .array_name = array_name,
                .index = start,
            });
        } else if (self.default_mode == .CompileTime or self.default_mode == .Runtime) {
            // Also flag possibly-out-of-bounds slices when upper/lower endpoints
            // are not proven within `0 <= start <= end <= len`.
            const possibly_oob = blk: {
                if (start.min_index < 0 or end.min_index < 0 or start.max_index > end.min_index) {
                    break :blk true;
                }
                if (bounds.known_length) |len| {
                    const len_i128: i128 = @as(i128, len);
                    if (@as(i128, start.max_index) > len_i128 or @as(i128, end.max_index) > len_i128) {
                        break :blk true;
                    }
                } else if (bounds.max_length) |max_len| {
                    const max_i128: i128 = @as(i128, max_len);
                    if (@as(i128, start.max_index) > max_i128 or @as(i128, end.max_index) > max_i128) {
                        break :blk true;
                    }
                }
                break :blk false;
            };
            if (possibly_oob) {
                try self.addError(.{
                    .kind = .PossiblyOutOfBounds,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Potentially out-of-bounds slice [{}, {}]..[{}, {}] on array `{s}`",
                        .{ start.min_index, start.max_index, end.min_index, end.max_index, array_name },
                    ),
                    .location = loc,
                    .array_name = array_name,
                    .index = end,
                });
            }
        }

        // Only report an exact constant known_length when both endpoints are constant.
        // Use i128 subtraction so wide ranges never overflow i64.
        if (start.min_index == start.max_index and end.min_index == end.max_index and
            start.min_index >= 0 and end.min_index >= start.min_index)
        {
            const exact: i128 = @as(i128, end.min_index) - @as(i128, start.min_index);
            return BoundsInfo.constant(@as(usize, @intCast(exact)));
        }

        const min_len: usize = if (end.min_index >= start.max_index and start.max_index >= 0)
            @as(usize, @intCast(@as(i128, end.min_index) - @as(i128, start.max_index)))
        else
            0;
        const max_len: ?usize = if (end.max_index >= start.min_index and start.min_index >= 0)
            @as(usize, @intCast(@as(i128, end.max_index) - @as(i128, start.min_index)))
        else
            null;
        return .{
            .known_length = null,
            .min_length = min_len,
            .max_length = max_len,
        };
    }

    /// Check loop with array iteration
    pub fn checkLoop(
        self: *BoundsTracker,
        array_name: []const u8,
        index_var: []const u8,
        loc: ast.SourceLocation,
    ) !void {
        const bounds = self.getBounds(array_name);

        if (bounds.known_length) |len| {
            if (len == 0) return;
            const upper: i64 = if (len - 1 > @as(usize, std.math.maxInt(i64)))
                std.math.maxInt(i64)
            else
                @as(i64, @intCast(len - 1));
            try self.setIndexRange(index_var, IndexRange.init(0, upper));
        } else {
            try self.addWarning(.{
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Loop over array '{s}' with unknown length - consider bounds checks",
                    .{array_name},
                ),
                .location = loc,
            });
        }
    }

    /// Infer bounds from conditional
    pub fn inferFromConditional(
        self: *BoundsTracker,
        var_name: []const u8,
        operator: ComparisonOp,
        value: i64,
    ) !IndexRange {
        const current = self.getIndexRange(var_name);

        return switch (operator) {
            .LessThan => IndexRange.init(
                current.min_index,
                @min(current.max_index, std.math.sub(i64, value, 1) catch std.math.minInt(i64)),
            ),
            .LessEqual => IndexRange.init(current.min_index, @min(current.max_index, value)),
            .GreaterThan => IndexRange.init(
                @max(current.min_index, std.math.add(i64, value, 1) catch std.math.maxInt(i64)),
                current.max_index,
            ),
            .GreaterEqual => IndexRange.init(@max(current.min_index, value), current.max_index),
            .Equal => IndexRange.constant(value),
            .NotEqual => blk: {
                if (value == current.min_index and current.min_index < current.max_index) {
                    break :blk IndexRange.init(
                        std.math.add(i64, current.min_index, 1) catch current.min_index,
                        current.max_index,
                    );
                }
                if (value == current.max_index and current.min_index < current.max_index) {
                    break :blk IndexRange.init(
                        current.min_index,
                        std.math.sub(i64, current.max_index, 1) catch current.max_index,
                    );
                }
                break :blk current;
            },
        };
    }

    fn addError(self: *BoundsTracker, err: BoundsError) !void {
        errdefer self.allocator.free(err.message);
        try self.errors.append(self.allocator, err);
    }

    fn addWarning(self: *BoundsTracker, warning: BoundsWarning) !void {
        errdefer self.allocator.free(warning.message);
        try self.warnings.append(self.allocator, warning);
    }

    pub fn hasErrors(self: *BoundsTracker) bool {
        return self.errors.items.len > 0;
    }
};

/// Comparison operators for bounds inference
pub const ComparisonOp = enum {
    LessThan,
    LessEqual,
    GreaterThan,
    GreaterEqual,
    Equal,
    NotEqual,
};

/// Bounds checking error
pub const BoundsError = struct {
    kind: ErrorKind,
    message: []const u8,
    location: ast.SourceLocation,
    array_name: []const u8,
    index: IndexRange,

    pub const ErrorKind = enum {
        DefinitelyOutOfBounds,
        PossiblyOutOfBounds,
        NegativeIndex,
        InvalidSlice,
        LengthMismatch,
    };
};

/// Bounds checking warning
pub const BoundsWarning = struct {
    message: []const u8,
    location: ast.SourceLocation,
};

// ============================================================================
// Runtime Bounds Checking Utilities
// ============================================================================

pub const RuntimeBoundsChecks = struct {
    /// Check single index access
    pub fn checkIndex(index: usize, length: usize) !void {
        if (index >= length) {
            return error.IndexOutOfBounds;
        }
    }

    /// Check slice bounds
    pub fn checkSlice(start: usize, end: usize, length: usize) !void {
        if (start > end) {
            return error.InvalidSlice;
        }
        if (end > length) {
            return error.SliceOutOfBounds;
        }
    }

    /// Safe array access (returns error on out of bounds)
    pub fn safeGet(comptime T: type, array: []const T, index: usize) !T {
        try checkIndex(index, array.len);
        return array[index];
    }

    /// Safe array write
    pub fn safeSet(comptime T: type, array: []T, index: usize, value: T) !void {
        try checkIndex(index, array.len);
        array[index] = value;
    }

    /// Safe slice
    pub fn safeSlice(comptime T: type, array: []const T, start: usize, end: usize) ![]const T {
        try checkSlice(start, end, array.len);
        return array[start..end];
    }
};

// ============================================================================
// Static Analysis Helpers
// ============================================================================

pub const StaticAnalysis = struct {
    fn clampI64(v: i128) i64 {
        if (v < std.math.minInt(i64)) return std.math.minInt(i64);
        if (v > std.math.maxInt(i64)) return std.math.maxInt(i64);
        return @intCast(v);
    }

    /// Compute index range from addition (saturating to i64 bounds)
    pub fn rangeAdd(a: IndexRange, b: IndexRange) IndexRange {
        return IndexRange.init(
            clampI64(@as(i128, a.min_index) + @as(i128, b.min_index)),
            clampI64(@as(i128, a.max_index) + @as(i128, b.max_index)),
        );
    }

    /// Compute index range from subtraction (saturating to i64 bounds)
    pub fn rangeSub(a: IndexRange, b: IndexRange) IndexRange {
        return IndexRange.init(
            clampI64(@as(i128, a.min_index) - @as(i128, b.max_index)),
            clampI64(@as(i128, a.max_index) - @as(i128, b.min_index)),
        );
    }

    /// Compute index range from multiplication (sign-exact saturation in i128)
    pub fn rangeMul(a: IndexRange, b: IndexRange) IndexRange {
        const products = [4]i128{
            @as(i128, a.min_index) * @as(i128, b.min_index),
            @as(i128, a.min_index) * @as(i128, b.max_index),
            @as(i128, a.max_index) * @as(i128, b.min_index),
            @as(i128, a.max_index) * @as(i128, b.max_index),
        };

        var min = products[0];
        var max = products[0];
        for (products) |p| {
            min = @min(min, p);
            max = @max(max, p);
        }

        return IndexRange.init(clampI64(min), clampI64(max));
    }

    /// Intersect two ranges (AND condition)
    pub fn rangeIntersect(a: IndexRange, b: IndexRange) IndexRange {
        return IndexRange.init(
            @max(a.min_index, b.min_index),
            @min(a.max_index, b.max_index),
        );
    }

    /// Union two ranges (OR condition)
    pub fn rangeUnion(a: IndexRange, b: IndexRange) IndexRange {
        return IndexRange.init(
            @min(a.min_index, b.min_index),
            @max(a.max_index, b.max_index),
        );
    }
};

// ============================================================================
// Tests
// ============================================================================

test "bounds info constant" {
    const bounds = BoundsInfo.constant(10);

    try std.testing.expect(bounds.known_length.? == 10);
    try std.testing.expect(bounds.min_length == 10);
    try std.testing.expect(bounds.max_length.? == 10);
}

test "index range in bounds" {
    const bounds = BoundsInfo.constant(100);
    const valid_index = IndexRange.constant(50);
    const invalid_index = IndexRange.constant(150);

    try std.testing.expect(bounds.isInBounds(valid_index));
    try std.testing.expect(!bounds.isInBounds(invalid_index));
}

test "definitely out of bounds" {
    const bounds = BoundsInfo.constant(10);
    const index = IndexRange.constant(20);

    try std.testing.expect(index.isDefinitelyInvalid(bounds));
}

test "bounds tracker basic" {
    var tracker = BoundsTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const bounds = BoundsInfo.constant(100);
    try tracker.setBounds("array", bounds);

    const retrieved = tracker.getBounds("array");
    try std.testing.expect(retrieved.known_length.? == 100);
}

test "out of bounds detection" {
    var tracker = BoundsTracker.init(std.testing.allocator);
    defer tracker.deinit();

    tracker.setMode(.CompileTime);

    try tracker.setBounds("arr", BoundsInfo.constant(10));

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    try tracker.checkAccess("arr", IndexRange.constant(15), loc);

    try std.testing.expect(tracker.hasErrors());
}

test "safe in bounds access" {
    var tracker = BoundsTracker.init(std.testing.allocator);
    defer tracker.deinit();

    tracker.setMode(.CompileTime);

    try tracker.setBounds("arr", BoundsInfo.constant(100));

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    try tracker.checkAccess("arr", IndexRange.constant(50), loc);

    try std.testing.expect(!tracker.hasErrors());
}

test "runtime bounds check" {
    const array = [_]i32{ 1, 2, 3, 4, 5 };

    const result1 = try RuntimeBoundsChecks.safeGet(i32, &array, 2);
    try std.testing.expect(result1 == 3);

    const result2 = RuntimeBoundsChecks.safeGet(i32, &array, 10);
    try std.testing.expectError(error.IndexOutOfBounds, result2);
}

test "slice bounds check" {
    const array = [_]i32{ 1, 2, 3, 4, 5 };

    const slice1 = try RuntimeBoundsChecks.safeSlice(i32, &array, 1, 3);
    try std.testing.expect(slice1.len == 2);

    const slice2 = RuntimeBoundsChecks.safeSlice(i32, &array, 3, 1);
    try std.testing.expectError(error.InvalidSlice, slice2);
}

test "index range arithmetic" {
    const a = IndexRange.init(5, 10);
    const b = IndexRange.init(2, 3);

    const sum = StaticAnalysis.rangeAdd(a, b);
    try std.testing.expect(sum.min_index == 7);
    try std.testing.expect(sum.max_index == 13);

    const diff = StaticAnalysis.rangeSub(a, b);
    try std.testing.expect(diff.min_index == 2);
    try std.testing.expect(diff.max_index == 8);
}

test "range intersection" {
    const a = IndexRange.init(0, 10);
    const b = IndexRange.init(5, 15);

    const intersection = StaticAnalysis.rangeIntersect(a, b);
    try std.testing.expect(intersection.min_index == 5);
    try std.testing.expect(intersection.max_index == 10);
}

// =================================================================================
//                       ERROR-MESSAGE RENDERING TESTS
// =================================================================================

test "definitely-out-of-bounds error includes array name and length" {
    const allocator = std.testing.allocator;
    var tracker = BoundsTracker.init(allocator);
    defer tracker.deinit();

    try tracker.setBounds("arr", BoundsInfo.constant(4));

    const loc = ast.SourceLocation{ .line = 7, .column = 3 };
    try tracker.checkAccess("arr", IndexRange.constant(10), loc);

    try std.testing.expectEqual(@as(usize, 1), tracker.errors.items.len);
    const msg = tracker.errors.items[0].message;
    try std.testing.expect(std.mem.indexOf(u8, msg, "arr") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "4") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "10") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "out of bounds") != null);
}

test "in-bounds access produces no error" {
    const allocator = std.testing.allocator;
    var tracker = BoundsTracker.init(allocator);
    defer tracker.deinit();

    try tracker.setBounds("buf", BoundsInfo.constant(8));

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    try tracker.checkAccess("buf", IndexRange.constant(0), loc);
    try tracker.checkAccess("buf", IndexRange.constant(7), loc);

    try std.testing.expectEqual(@as(usize, 0), tracker.errors.items.len);
}

test "possibly-out-of-bounds error suggests runtime check" {
    const allocator = std.testing.allocator;
    var tracker = BoundsTracker.init(allocator);
    defer tracker.deinit();

    try tracker.setBounds("dyn", BoundsInfo.constant(10));

    // Index range that overlaps both inside and outside.
    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    try tracker.checkAccess("dyn", IndexRange.init(8, 12), loc);

    try std.testing.expect(tracker.errors.items.len >= 1);
    const msg = tracker.errors.items[0].message;
    try std.testing.expect(std.mem.indexOf(u8, msg, "dyn") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "hint") != null or
        std.mem.indexOf(u8, msg, "bounds check") != null);
}
