const std = @import("std");
const Type = @import("type_system.zig").Type;
const ast = @import("ast");

/// Nullability state for variables
pub const Nullability = enum(u8) {
    /// Value is guaranteed non-null
    NonNull = 0,
    /// Value may be null (needs null check)
    Nullable = 1,
    /// Value is definitely null
    Null = 2,
    /// Unknown nullability
    Unknown = 3,

    pub fn toString(self: Nullability) []const u8 {
        return switch (self) {
            .NonNull => "NonNull",
            .Nullable => "Nullable",
            .Null => "Null",
            .Unknown => "Unknown",
        };
    }

    /// Merge two nullability states (union)
    pub fn merge(self: Nullability, other: Nullability) Nullability {
        if (self == .Null and other == .Null) return .Null;
        if (self == .NonNull and other == .NonNull) return .NonNull;
        return .Nullable; // Conservative: might be null
    }

    /// Can this value be safely dereferenced?
    pub fn canDereference(self: Nullability) bool {
        return self == .NonNull;
    }
};

/// Nullable type wrapper
pub const NullableType = struct {
    base_type: Type,
    nullability: Nullability,
    location: ?ast.SourceLocation,

    pub fn init(base: Type, nullability: Nullability) NullableType {
        return .{
            .base_type = base,
            .nullability = nullability,
            .location = null,
        };
    }

    pub fn initWithLocation(base: Type, nullability: Nullability, loc: ast.SourceLocation) NullableType {
        return .{
            .base_type = base,
            .nullability = nullability,
            .location = loc,
        };
    }

    pub fn nonNull(base: Type) NullableType {
        return init(base, .NonNull);
    }

    pub fn nullable(base: Type) NullableType {
        return init(base, .Nullable);
    }

    pub fn canDereference(self: NullableType) bool {
        return self.nullability.canDereference();
    }
};

/// Null safety tracker for program analysis
pub const NullSafetyTracker = struct {
    allocator: std.mem.Allocator,
    /// Nullability state of variables
    var_nullability: std.StringHashMap(Nullability),
    /// Null-checked variables mapped to the scope depth where the check holds
    checked_vars: std.StringHashMap(usize),
    /// Saved nullabilities for variables modified or narrowed inside nested scopes
    scope_saved: std.ArrayList(ScopeSavedEntry),
    /// Function signatures with nullability
    functions: std.StringHashMap(FunctionSignature),
    /// Parameter slices allocated and owned by this tracker (e.g. builtins)
    owned_param_slices: std.ArrayList([]Nullability),
    /// Errors found
    errors: std.ArrayList(NullSafetyError),
    /// Warnings
    warnings: std.ArrayList(NullSafetyWarning),
    /// Scope depth (for tracking null checks)
    scope_depth: usize,

    /// Saved pre-scope nullability entries restored/merged on `exitScope()`.
    const ScopeSavedEntry = struct {
        var_name: []const u8,
        prev_nullability: ?Nullability,
        scope_depth: usize,
    };

    pub fn init(allocator: std.mem.Allocator) NullSafetyTracker {
        return .{
            .allocator = allocator,
            .var_nullability = std.StringHashMap(Nullability).init(allocator),
            .checked_vars = std.StringHashMap(usize).init(allocator),
            .scope_saved = std.ArrayList(ScopeSavedEntry).empty,
            .functions = std.StringHashMap(FunctionSignature).init(allocator),
            .owned_param_slices = std.ArrayList([]Nullability).empty,
            .errors = std.ArrayList(NullSafetyError).empty,
            .warnings = std.ArrayList(NullSafetyWarning).empty,
            .scope_depth = 0,
        };
    }

    pub fn deinit(self: *NullSafetyTracker) void {
        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        for (self.warnings.items) |warn| {
            self.allocator.free(warn.message);
        }
        for (self.owned_param_slices.items) |slice| {
            self.allocator.free(slice);
        }
        self.owned_param_slices.deinit(self.allocator);
        self.var_nullability.deinit();
        self.checked_vars.deinit();
        self.scope_saved.deinit(self.allocator);
        self.functions.deinit();
        self.errors.deinit(self.allocator);
        self.warnings.deinit(self.allocator);
    }

    /// Discard facts that belong to the previous function while preserving
    /// diagnostics already collected for the program.
    pub fn clearFlowFacts(self: *NullSafetyTracker) void {
        self.var_nullability.clearRetainingCapacity();
        self.checked_vars.clearRetainingCapacity();
        self.scope_saved.clearRetainingCapacity();
        self.scope_depth = 0;
    }

    pub fn errorItems(self: *const NullSafetyTracker) []const NullSafetyError {
        return self.errors.items;
    }

    fn saveForCurrentScope(self: *NullSafetyTracker, var_name: []const u8) !void {
        if (self.scope_depth == 0) return;
        for (self.scope_saved.items) |entry| {
            if (entry.scope_depth == self.scope_depth and std.mem.eql(u8, entry.var_name, var_name)) {
                return;
            }
        }
        try self.scope_saved.append(self.allocator, .{
            .var_name = var_name,
            .prev_nullability = self.var_nullability.get(var_name),
            .scope_depth = self.scope_depth,
        });
    }

    /// Set nullability for a variable. Any transition away from NonNull
    /// invalidates prior null-check evidence so subsequent dereferences are
    /// re-checked. Inside nested scopes, saves pre-scope nullability so branch
    /// narrowing/reassignments cannot permanently escape on `exitScope()`.
    pub fn setNullability(self: *NullSafetyTracker, var_name: []const u8, nullability: Nullability) !void {
        try self.saveForCurrentScope(var_name);
        try self.var_nullability.put(var_name, nullability);
        if (nullability != .NonNull) {
            _ = self.checked_vars.remove(var_name);
        }
    }

    /// Get nullability for a variable
    pub fn getNullability(self: *NullSafetyTracker, var_name: []const u8) Nullability {
        return self.var_nullability.get(var_name) orelse .Unknown;
    }

    /// Register a function signature
    pub fn registerFunction(self: *NullSafetyTracker, func: FunctionSignature) !void {
        try self.functions.put(func.name, func);
    }

    /// Check if dereference is safe
    pub fn checkDereference(
        self: *NullSafetyTracker,
        var_name: []const u8,
        loc: ast.SourceLocation,
    ) !void {
        const nullability = self.getNullability(var_name);

        if (!nullability.canDereference()) {
            // Check if variable was null-checked
            if (self.checked_vars.get(var_name)) |_| {
                // Variable was null-checked, it's safe
                return;
            }

            try self.addError(.{
                .kind = .UnsafeDereference,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Unsafe dereference of potentially null variable '{s}' (nullability: {s})",
                    .{ var_name, nullability.toString() },
                ),
                .location = loc,
                .variable_name = var_name,
            });
        }
    }

    /// Check if assignment is safe
    pub fn checkAssignment(
        self: *NullSafetyTracker,
        target_var: []const u8,
        target_nullability: Nullability,
        source_nullability: Nullability,
        loc: ast.SourceLocation,
    ) !void {
        // Cannot assign nullable to non-null without check
        if (target_nullability == .NonNull and source_nullability != .NonNull) {
            try self.addError(.{
                .kind = .NullableToNonNull,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot assign {s} value to non-null variable '{s}' without null check",
                    .{ source_nullability.toString(), target_var },
                ),
                .location = loc,
                .variable_name = target_var,
            });
        }

        // Update variable nullability
        try self.setNullability(target_var, source_nullability);
    }

    /// Record that a variable was null-checked in the current scope
    pub fn recordNullCheck(self: *NullSafetyTracker, var_name: []const u8) !void {
        // Only record expiration if the variable wasn't already `.NonNull` before this check!
        // That way exiting the inner scope never downgrades an already-non-null outer variable.
        const existing = self.var_nullability.get(var_name);
        if (existing != .NonNull) {
            try self.checked_vars.put(var_name, self.scope_depth);
        }

        // Update nullability to non-null in this scope
        try self.setNullability(var_name, .NonNull);
    }

    /// Clear null checks (when exiting scope)
    pub fn clearNullChecks(self: *NullSafetyTracker) void {
        self.checked_vars.clearRetainingCapacity();
    }

    /// Enter a new scope
    pub fn enterScope(self: *NullSafetyTracker) void {
        self.scope_depth += 1;
    }

    /// Exit current scope, expiring null checks and restoring/merging any
    /// nullability changes introduced inside this scope so branch narrowing
    /// or conditional reassignments never leak permanently.
    pub fn exitScope(self: *NullSafetyTracker) void {
        if (self.scope_depth == 0) return;
        const exiting_depth = self.scope_depth;
        self.scope_depth -= 1;

        // Expire checked_vars introduced at exiting_depth (in-place without alloc).
        while (true) {
            var expired_key: ?[]const u8 = null;
            var it = self.checked_vars.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* >= exiting_depth) {
                    expired_key = entry.key_ptr.*;
                    break;
                }
            }
            const k = expired_key orelse break;
            _ = self.checked_vars.remove(k);
        }

        // Restore/merge saved pre-scope nullabilities for variables touched at exiting_depth.
        while (self.scope_saved.items.len > 0) {
            const top = self.scope_saved.items[self.scope_saved.items.len - 1];
            if (top.scope_depth < exiting_depth) break;
            const saved = self.scope_saved.pop().?;
            if (saved.prev_nullability) |prev| {
                const post = self.var_nullability.get(saved.var_name) orelse prev;
                // Merge pre-branch state with branch-end state when a reassignment
                // occurred, or restore exact pre-check state (e.g. `.Null`/`.Unknown`/`.Nullable`).
                const restored = if (prev == .Null or prev == .Unknown)
                    prev
                else
                    Nullability.merge(prev, post);
                self.var_nullability.put(saved.var_name, restored) catch {};
            } else {
                _ = self.var_nullability.remove(saved.var_name);
            }
        }

        if (self.scope_depth == 0) {
            self.clearNullChecks();
        }
    }

    /// Check function call with nullable arguments
    pub fn checkFunctionCall(
        self: *NullSafetyTracker,
        func_name: []const u8,
        args: []const Nullability,
        loc: ast.SourceLocation,
    ) !NullableType {
        const func = self.functions.get(func_name) orelse {
            // Unknown function — conservatively treat return as nullable so callers
            // are forced to null-check.  This prevents silent null dereferences from
            // FFI calls or dynamically resolved functions.
            return NullableType.nullable(Type.Int);
        };

        // Check every supplied argument that corresponds to a declared parameter,
        // even when arity differs (e.g. optional/default/variadic args).
        const check_count = @min(args.len, func.param_nullability.len);
        for (args[0..check_count], func.param_nullability[0..check_count], 0..) |arg_null, expected_null, i| {
            if (expected_null == .NonNull and arg_null != .NonNull) {
                try self.addError(.{
                    .kind = .NullableArgument,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Argument {} to '{s}': cannot pass {s} value to non-null parameter",
                        .{ i, func_name, arg_null.toString() },
                    ),
                    .location = loc,
                    .variable_name = func_name,
                });
            }
        }

        return NullableType.init(func.return_type, func.return_nullability);
    }

    /// Check conditional with null check (`is_null_check == true` means proven non-null;
    /// `is_null_check == false` means false branch where value is narrowed to `.Null`).
    pub fn checkNullConditional(
        self: *NullSafetyTracker,
        var_name: []const u8,
        is_null_check: bool,
        loc: ast.SourceLocation,
    ) !void {
        _ = loc;

        if (is_null_check) {
            try self.recordNullCheck(var_name);
        } else {
            try self.setNullability(var_name, .Null);
        }
    }

    /// Check return statement nullability
    pub fn checkReturn(
        self: *NullSafetyTracker,
        return_nullability: Nullability,
        expected_nullability: Nullability,
        loc: ast.SourceLocation,
    ) !void {
        if (expected_nullability == .NonNull and return_nullability != .NonNull) {
            try self.addError(.{
                .kind = .NullableReturn,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot return {s} value from function expecting non-null return",
                    .{return_nullability.toString()},
                ),
                .location = loc,
                .variable_name = "return",
            });
        }
    }

    /// Warn about redundant null checks
    pub fn warnRedundantCheck(
        self: *NullSafetyTracker,
        var_name: []const u8,
        loc: ast.SourceLocation,
    ) !void {
        const nullability = self.getNullability(var_name);

        if (nullability == .NonNull) {
            try self.addWarning(.{
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Redundant null check: '{s}' is guaranteed non-null",
                    .{var_name},
                ),
                .location = loc,
            });
        }
    }

    fn addError(self: *NullSafetyTracker, err: NullSafetyError) !void {
        errdefer self.allocator.free(err.message);
        try self.errors.append(self.allocator, err);
    }

    fn addWarning(self: *NullSafetyTracker, warning: NullSafetyWarning) !void {
        errdefer self.allocator.free(warning.message);
        try self.warnings.append(self.allocator, warning);
    }

    pub fn hasErrors(self: *NullSafetyTracker) bool {
        return self.errors.items.len > 0;
    }
};

/// Function signature with nullability information
pub const FunctionSignature = struct {
    name: []const u8,
    param_nullability: []const Nullability,
    return_type: Type,
    return_nullability: Nullability,

    pub fn init(
        name: []const u8,
        params: []const Nullability,
        ret_type: Type,
        ret_null: Nullability,
    ) FunctionSignature {
        return .{
            .name = name,
            .param_nullability = params,
            .return_type = ret_type,
            .return_nullability = ret_null,
        };
    }
};

/// Null safety error
pub const NullSafetyError = struct {
    kind: ErrorKind,
    message: []const u8,
    location: ast.SourceLocation,
    variable_name: []const u8,

    pub const ErrorKind = enum {
        UnsafeDereference,
        NullableToNonNull,
        NullableArgument,
        NullableReturn,
        NullPointerAssignment,
    };
};

/// Null safety warning
pub const NullSafetyWarning = struct {
    message: []const u8,
    location: ast.SourceLocation,
};

// ============================================================================
// Null-Safe Type Constructors
// ============================================================================

pub const NullSafeConstructors = struct {
    /// Unwrap a nullable value, aborting the process with a clear message if null.
    /// Equivalent to `value.unwrap()` in user code; the type checker is expected to
    /// have proven the value is Some, but this is the runtime backstop.
    pub fn unwrap(comptime T: type, value: ?T) T {
        return value orelse {
            std.debug.print("panic: called unwrap() on a null/None value (type={s})\n", .{@typeName(T)});
            std.process.exit(101);
        };
    }

    /// Like `unwrap` but with a caller-supplied message. Mirrors Rust's `Option::expect`.
    pub fn expect(comptime T: type, value: ?T, message: []const u8) T {
        return value orelse {
            std.debug.print("panic: {s} (expect on null/None of type {s})\n", .{ message, @typeName(T) });
            std.process.exit(101);
        };
    }

    /// Non-aborting variant: returns `error.NullValue` instead of panicking.
    /// Prefer this in library code; it lets callers decide policy.
    pub fn tryUnwrap(comptime T: type, value: ?T) error{NullValue}!T {
        return value orelse error.NullValue;
    }

    /// Get value or default
    pub fn orDefault(comptime T: type, value: ?T, default: T) T {
        return value orelse default;
    }

    /// Map nullable value
    pub fn map(comptime T: type, comptime U: type, value: ?T, func: fn (T) U) ?U {
        if (value) |v| {
            return func(v);
        }
        return null;
    }

    /// Flat map nullable value
    pub fn flatMap(comptime T: type, comptime U: type, value: ?T, func: fn (T) ?U) ?U {
        if (value) |v| {
            return func(v);
        }
        return null;
    }
};

// ============================================================================
// Built-in Function Signatures
// ============================================================================

pub const BuiltinNullableFunctions = struct {
    pub fn register(tracker: *NullSafetyTracker) !void {
        const allocator = tracker.allocator;

        // String operations
        {
            const params = try allocator.alloc(Nullability, 1);
            errdefer allocator.free(params);
            params[0] = .NonNull; // Requires non-null string
            try tracker.owned_param_slices.append(allocator, params);

            try tracker.registerFunction(FunctionSignature.init(
                "string_length",
                params,
                Type.Int,
                .NonNull, // Always returns non-null length
            ));
        }

        // Optional operations
        {
            const params = try allocator.alloc(Nullability, 1);
            errdefer allocator.free(params);
            params[0] = .Nullable; // Accepts nullable value
            try tracker.owned_param_slices.append(allocator, params);

            try tracker.registerFunction(FunctionSignature.init(
                "is_null",
                params,
                Type.Bool,
                .NonNull, // Always returns non-null bool
            ));
        }

        // Safe unwrap
        {
            const params = try allocator.alloc(Nullability, 2);
            errdefer allocator.free(params);
            params[0] = .Nullable; // Nullable value
            params[1] = .NonNull; // Non-null default
            try tracker.owned_param_slices.append(allocator, params);

            try tracker.registerFunction(FunctionSignature.init(
                "unwrap_or",
                params,
                Type.Int,
                .NonNull, // Always returns non-null (value or default)
            ));
        }
    }
};

// ============================================================================
// Tests
// ============================================================================

test "nullability merging" {
    const non_null = Nullability.NonNull;
    const nullable = Nullability.Nullable;
    const null_val = Nullability.Null;

    try std.testing.expect(non_null.merge(non_null) == .NonNull);
    try std.testing.expect(non_null.merge(nullable) == .Nullable);
    try std.testing.expect(null_val.merge(null_val) == .Null);
}

test "nullable type" {
    const non_null_int = NullableType.nonNull(Type.Int);
    const nullable_int = NullableType.nullable(Type.Int);

    try std.testing.expect(non_null_int.canDereference());
    try std.testing.expect(!nullable_int.canDereference());
}

test "null safety tracker basic" {
    var tracker = NullSafetyTracker.init(std.testing.allocator);
    defer tracker.deinit();

    try tracker.setNullability("ptr", .Nullable);

    const nullability = tracker.getNullability("ptr");
    try std.testing.expect(nullability == .Nullable);
}

test "unsafe dereference detection" {
    var tracker = NullSafetyTracker.init(std.testing.allocator);
    defer tracker.deinit();

    try tracker.setNullability("ptr", .Nullable);

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    try tracker.checkDereference("ptr", loc);

    try std.testing.expect(tracker.hasErrors());
}

test "null check tracking" {
    var tracker = NullSafetyTracker.init(std.testing.allocator);
    defer tracker.deinit();

    try tracker.setNullability("ptr", .Nullable);
    try tracker.recordNullCheck("ptr");

    const nullability = tracker.getNullability("ptr");
    try std.testing.expect(nullability == .NonNull);

    // Now dereference should be safe
    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    try tracker.checkDereference("ptr", loc);

    try std.testing.expect(!tracker.hasErrors());
}

test "nullable to non-null assignment" {
    var tracker = NullSafetyTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };

    try tracker.checkAssignment("var", .NonNull, .Nullable, loc);

    try std.testing.expect(tracker.hasErrors());
}

test "scope management" {
    var tracker = NullSafetyTracker.init(std.testing.allocator);
    defer tracker.deinit();

    tracker.enterScope();
    try tracker.recordNullCheck("ptr");

    tracker.exitScope();

    // Null checks should be cleared
    try std.testing.expect(tracker.checked_vars.count() == 0);
}

test "null-safe constructors" {
    const value: ?i32 = 42;
    const result = NullSafeConstructors.unwrap(i32, value);
    try std.testing.expect(result == 42);

    const default_result = NullSafeConstructors.orDefault(i32, null, 100);
    try std.testing.expect(default_result == 100);
}

test "reassignment to null invalidates prior null check" {
    var tracker = NullSafetyTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const loc = ast.SourceLocation{ .line = 10, .column = 1 };
    try tracker.setNullability("ptr", .Nullable);
    try tracker.recordNullCheck("ptr");
    try tracker.checkDereference("ptr", loc);
    try std.testing.expect(!tracker.hasErrors());

    // Reassign ptr to Null — prior null check must no longer suppress deref error.
    try tracker.checkAssignment("ptr", .Nullable, .Null, loc);
    try tracker.checkDereference("ptr", loc);
    try std.testing.expect(tracker.hasErrors());
}

test "builtin nullable functions clean up without leaks" {
    var tracker = NullSafetyTracker.init(std.testing.allocator);
    defer tracker.deinit();

    try BuiltinNullableFunctions.register(&tracker);
    try std.testing.expect(tracker.functions.get("string_length") != null);
}

test "inner null check on already NonNull variable does not downgrade on exitScope" {
    var tracker = NullSafetyTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    try tracker.setNullability("p", .NonNull);
    tracker.enterScope();
    try tracker.recordNullCheck("p");
    tracker.exitScope();

    try std.testing.expectEqual(Nullability.NonNull, tracker.getNullability("p"));
    try tracker.checkDereference("p", loc);
    try std.testing.expect(!tracker.hasErrors());
}
