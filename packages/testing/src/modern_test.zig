const std = @import("std");

/// Global test framework instance (set by test runner main)
pub var global_test_framework: ?*ModernTest = null;

pub const Failure = struct {
    test_name: []const u8,
    message: []const u8,
};

/// Module-level test API (used as `t.describe(...)`, `t.it(...)`, etc.)
pub const t = struct {
    pub fn describe(name: []const u8, func: *const fn () anyerror!void) anyerror!void {
        const framework = global_test_framework orelse return error.NoTestFramework;
        try framework.addSuite(name, func);
    }

    pub fn it(name: []const u8, func: *const fn (*ModernTest.Expect) anyerror!void) anyerror!void {
        const framework = global_test_framework orelse return error.NoTestFramework;
        try framework.addTest(name, func);
    }

    pub fn expect(allocator: std.mem.Allocator, value: anytype, failures: *std.ArrayListUnmanaged(Failure)) ModernTest.Expect {
        const val = ModernTest.Expect.Value.fromAny(value);
        return ModernTest.Expect{
            .allocator = allocator,
            .value = val,
            .value_is_bool = val == .bool_val,
            .value_is_error = val == .error_val,
            .failures = failures,
        };
    }
};

const TestFn = *const fn (*ModernTest.Expect) anyerror!void;
const SuiteFn = *const fn () anyerror!void;

const TestCase = struct {
    name: []const u8,
    func: TestFn,
    suite: []const u8,
};

const TestSuite = struct {
    name: []const u8,
    func: SuiteFn,
};

pub const Reporter = enum {
    pretty,
    minimal,
    json,
};

pub const Options = struct {
    reporter: Reporter = .pretty,
    verbose: bool = false,
};

pub const Results = struct {
    total: usize,
    passed: usize,
    failed: usize,
    skipped: usize,
};

pub const ModernTest = struct {
    allocator: std.mem.Allocator,
    options: Options,
    suites: std.ArrayListUnmanaged(TestSuite),
    tests: std.ArrayListUnmanaged(TestCase),
    current_suite: []const u8,
    failures: std.ArrayListUnmanaged(Failure),

    pub const Expect = struct {
        pub const Value = union(enum) {
            int_val: i128,
            float_val: f64,
            bool_val: bool,
            string_val: []const u8,
            error_val: void,
            other_val: void,

            pub fn fromAny(v: anytype) Value {
                const T = @TypeOf(v);
                return switch (@typeInfo(T)) {
                    .bool => .{ .bool_val = v },
                    .comptime_int => .{ .int_val = @as(i128, v) },
                    .int => .{ .int_val = @as(i128, @intCast(v)) },
                    .comptime_float => .{ .float_val = @as(f64, v) },
                    .float => .{ .float_val = @as(f64, @floatCast(v)) },
                    .pointer => |ptr| blk: {
                        if (ptr.size == .slice and ptr.child == u8) {
                            break :blk .{ .string_val = v };
                        }
                        if (ptr.size == .one) {
                            const child_info = @typeInfo(ptr.child);
                            if (child_info == .array and child_info.array.child == u8) {
                                break :blk .{ .string_val = v[0..] };
                            }
                        }
                        break :blk .{ .other_val = {} };
                    },
                    .error_union => if (v) |payload| fromAny(payload) else |_| .{ .error_val = {} },
                    else => .{ .other_val = {} },
                };
            }

            pub fn eql(a: Value, b: Value) bool {
                return switch (a) {
                    .int_val => |av| switch (b) {
                        .int_val => |bv| av == bv,
                        .float_val => |bv| @as(f64, @floatFromInt(av)) == bv,
                        else => false,
                    },
                    .float_val => |av| switch (b) {
                        .float_val => |bv| !std.math.isNan(av) and !std.math.isNan(bv) and av == bv,
                        .int_val => |bv| !std.math.isNan(av) and av == @as(f64, @floatFromInt(bv)),
                        else => false,
                    },
                    .bool_val => |av| switch (b) {
                        .bool_val => |bv| av == bv,
                        else => false,
                    },
                    .string_val => |av| switch (b) {
                        .string_val => |bv| std.mem.eql(u8, av, bv),
                        else => false,
                    },
                    .error_val => b == .error_val,
                    .other_val => false,
                };
            }

            pub fn isTruthy(v: Value) bool {
                return switch (v) {
                    .int_val => |n| n != 0,
                    .float_val => |f| f != 0.0 and !std.math.isNan(f),
                    .bool_val => |b| b,
                    .string_val => |s| s.len > 0,
                    .error_val, .other_val => false,
                };
            }
        };

        allocator: std.mem.Allocator,
        value: Value,
        value_is_bool: bool,
        value_is_error: bool = false,
        failures: *std.ArrayListUnmanaged(Failure),

        pub fn toBeError(self: *Expect) !void {
            if (!self.value_is_error) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected an error",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toBe(self: *Expect, expected: anytype) !void {
            const expected_val = Value.fromAny(expected);
            if (!self.value.eql(expected_val)) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected values to be equal",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toBeGreaterThan(self: *Expect, expected: anytype) !void {
            const expected_val = Value.fromAny(expected);
            const is_gt = switch (self.value) {
                .int_val => |av| switch (expected_val) {
                    .int_val => |bv| av > bv,
                    .float_val => |bv| @as(f64, @floatFromInt(av)) > bv,
                    else => false,
                },
                .float_val => |av| switch (expected_val) {
                    .float_val => |bv| av > bv,
                    .int_val => |bv| av > @as(f64, @floatFromInt(bv)),
                    else => false,
                },
                else => false,
            };
            if (!is_gt) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected value to be greater than",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toBeTruthy(self: *Expect) !void {
            if (!self.value.isTruthy()) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected truthy value",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toBeFalsy(self: *Expect) !void {
            if (self.value.isTruthy()) {
                try self.failures.append(self.allocator, .{
                    .test_name = "assertion",
                    .message = "expected falsy value",
                });
                return error.AssertionFailed;
            }
        }

        pub fn toEqual(self: *Expect, expected: anytype) !void {
            return self.toBe(expected);
        }
    };

    pub fn init(allocator: std.mem.Allocator, options: Options) ModernTest {
        return .{
            .allocator = allocator,
            .options = options,
            .suites = .empty,
            .tests = .empty,
            .current_suite = "",
            .failures = .empty,
        };
    }

    pub fn deinit(self: *ModernTest) void {
        if (global_test_framework == self) global_test_framework = null;
        self.suites.deinit(self.allocator);
        self.tests.deinit(self.allocator);
        self.failures.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn addSuite(self: *ModernTest, name: []const u8, func: SuiteFn) !void {
        const suite_count = self.suites.items.len;
        const test_count = self.tests.items.len;
        errdefer {
            self.suites.shrinkRetainingCapacity(suite_count);
            self.tests.shrinkRetainingCapacity(test_count);
        }

        try self.suites.append(self.allocator, .{ .name = name, .func = func });

        const prev_suite = self.current_suite;
        defer self.current_suite = prev_suite;
        self.current_suite = name;
        try func();
    }

    pub fn addTest(self: *ModernTest, name: []const u8, func: TestFn) !void {
        try self.tests.append(self.allocator, .{
            .name = name,
            .func = func,
            .suite = self.current_suite,
        });
    }

    pub fn run(self: *ModernTest) !Results {
        var passed: usize = 0;
        var failed: usize = 0;
        var current_suite: []const u8 = "";

        for (self.tests.items) |test_case| {
            if (!std.mem.eql(u8, test_case.suite, current_suite)) {
                current_suite = test_case.suite;
                if (self.options.reporter == .pretty) {
                    std.debug.print("\n  {s}\n", .{current_suite});
                }
            }

            var expect_val = Expect{
                .allocator = self.allocator,
                .value = .{ .int_val = 0 },
                .value_is_bool = false,
                .failures = &self.failures,
            };

            const prev_failures = self.failures.items.len;
            var test_failed = false;

            test_case.func(&expect_val) catch |err| {
                if (err == error.OutOfMemory) return err;
                test_failed = true;
                if (err != error.AssertionFailed and self.options.reporter == .pretty) {
                    std.debug.print("    x {s} (error: {})\n", .{ test_case.name, err });
                }
            };

            if (test_failed or self.failures.items.len > prev_failures) {
                failed += 1;
                if (self.options.reporter == .pretty) {
                    std.debug.print("    x {s}\n", .{test_case.name});
                }
            } else {
                passed += 1;
                if (self.options.reporter == .pretty) {
                    std.debug.print("    . {s}\n", .{test_case.name});
                }
            }
        }

        return Results{
            .total = passed + failed,
            .passed = passed,
            .failed = failed,
            .skipped = 0,
        };
    }
};

test {
    std.testing.refAllDecls(@This());
}
