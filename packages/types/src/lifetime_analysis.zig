const std = @import("std");
const Type = @import("type_system.zig").Type;
const ast = @import("ast");

/// Lifetime identifier
pub const Lifetime = struct {
    name: []const u8,
    scope_id: u32,

    pub fn init(name: []const u8, scope_id: u32) Lifetime {
        return .{ .name = name, .scope_id = scope_id };
    }

    pub fn static() Lifetime {
        return .{ .name = "static", .scope_id = 0 };
    }

    pub fn equals(self: Lifetime, other: Lifetime) bool {
        return self.scope_id == other.scope_id and std.mem.eql(u8, self.name, other.name);
    }

    /// Check if this lifetime outlives another
    pub fn outlives(self: Lifetime, other: Lifetime) bool {
        // Static lifetime outlives everything
        if (self.scope_id == 0) return true;
        if (other.scope_id == 0) return false;

        // Lower scope_id means outer scope (longer lifetime)
        return self.scope_id <= other.scope_id;
    }
};

/// Type with lifetime annotation
pub const TypeWithLifetime = struct {
    base_type: Type,
    lifetime: Lifetime,
    is_reference: bool,
    is_mutable: bool,

    pub fn init(base: Type, lifetime: Lifetime) TypeWithLifetime {
        return .{
            .base_type = base,
            .lifetime = lifetime,
            .is_reference = false,
            .is_mutable = false,
        };
    }

    pub fn reference(base: Type, lifetime: Lifetime) TypeWithLifetime {
        return .{
            .base_type = base,
            .lifetime = lifetime,
            .is_reference = true,
            .is_mutable = false,
        };
    }

    pub fn mutableReference(base: Type, lifetime: Lifetime) TypeWithLifetime {
        return .{
            .base_type = base,
            .lifetime = lifetime,
            .is_reference = true,
            .is_mutable = true,
        };
    }

    pub fn owned(base: Type) TypeWithLifetime {
        return .{
            .base_type = base,
            .lifetime = Lifetime.static(),
            .is_reference = false,
            .is_mutable = true,
        };
    }
};

/// Lifetime relationship
pub const LifetimeConstraint = struct {
    longer: Lifetime,
    shorter: Lifetime,

    pub fn init(longer: Lifetime, shorter: Lifetime) LifetimeConstraint {
        return .{ .longer = longer, .shorter = shorter };
    }

    pub fn check(self: LifetimeConstraint) bool {
        return self.longer.outlives(self.shorter);
    }
};

/// Variable ownership state
pub const OwnershipState = enum {
    /// Variable owns the value
    Owned,
    /// Variable is a shared reference
    Borrowed,
    /// Variable is a mutable reference
    BorrowedMut,
    /// Value has been moved out
    Moved,
    /// Value has been dropped
    Dropped,

    pub fn canUse(self: OwnershipState) bool {
        return self != .Moved and self != .Dropped;
    }

    pub fn canMove(self: OwnershipState) bool {
        return self == .Owned;
    }

    pub fn canBorrow(self: OwnershipState) bool {
        return self == .Owned or self == .Borrowed;
    }

    pub fn canBorrowMut(self: OwnershipState) bool {
        return self == .Owned;
    }
};

/// Lifetime analysis tracker
pub const LifetimeTracker = struct {
    allocator: std.mem.Allocator,
    /// Current scope depth
    scope_depth: u32,
    /// Next scope ID
    next_scope_id: u32,
    /// Active nested scope stack (for accurate parent-chain outlives checks)
    active_scopes: std.ArrayList(u32),
    /// Map from scope_id -> parent scope_id (0 = static)
    scope_parents: std.AutoHashMap(u32, u32),
    /// Variable lifetimes
    var_lifetimes: std.StringHashMap(Lifetime),
    /// Variable ownership states
    var_ownership: std.StringHashMap(OwnershipState),
    /// Active borrows (var_name -> borrowed_from)
    active_borrows: std.StringHashMap([]const u8),
    /// Lifetime constraints
    constraints: std.ArrayList(LifetimeConstraint),
    /// Errors
    errors: std.ArrayList(LifetimeError),
    /// Warnings
    warnings: std.ArrayList(LifetimeWarning),

    pub fn init(allocator: std.mem.Allocator) LifetimeTracker {
        return .{
            .allocator = allocator,
            .scope_depth = 0,
            .next_scope_id = 1,
            .active_scopes = std.ArrayList(u32).empty,
            .scope_parents = std.AutoHashMap(u32, u32).init(allocator),
            .var_lifetimes = std.StringHashMap(Lifetime).init(allocator),
            .var_ownership = std.StringHashMap(OwnershipState).init(allocator),
            .active_borrows = std.StringHashMap([]const u8).init(allocator),
            .constraints = std.ArrayList(LifetimeConstraint).empty,
            .errors = std.ArrayList(LifetimeError).empty,
            .warnings = std.ArrayList(LifetimeWarning).empty,
        };
    }

    pub fn deinit(self: *LifetimeTracker) void {
        self.active_scopes.deinit(self.allocator);
        self.scope_parents.deinit();
        self.var_lifetimes.deinit();
        self.var_ownership.deinit();
        self.active_borrows.deinit();
        self.constraints.deinit(self.allocator);
        // Errors and warnings hold owned message strings; release them so
        // the test allocator's leak detector stays happy.
        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        self.errors.deinit(self.allocator);
        for (self.warnings.items) |w| {
            self.allocator.free(w.message);
        }
        self.warnings.deinit(self.allocator);
    }

    /// Enter a new scope (records parent link so sibling scopes never falsely outlive each other).
    pub fn enterScope(self: *LifetimeTracker) !u32 {
        const parent: u32 = if (self.active_scopes.items.len > 0)
            self.active_scopes.items[self.active_scopes.items.len - 1]
        else
            0;
        const scope_id = self.next_scope_id;
        try self.scope_parents.put(scope_id, parent);
        errdefer _ = self.scope_parents.remove(scope_id);
        try self.active_scopes.append(self.allocator, scope_id);
        self.scope_depth += 1;
        self.next_scope_id += 1;
        return scope_id;
    }

    /// True iff `longer_scope` is an ancestor of (or equal to) `shorter_scope` in the lexical scope tree.
    pub fn scopeOutlives(self: *const LifetimeTracker, longer_scope: u32, shorter_scope: u32) bool {
        if (longer_scope == 0) return true;
        if (shorter_scope == 0) return false;
        if (longer_scope == shorter_scope) return true;
        var cur = shorter_scope;
        var steps: usize = 0;
        while (steps < 1024) : (steps += 1) {
            const parent = self.scope_parents.get(cur) orelse return false;
            if (parent == longer_scope) return true;
            if (parent == 0) return false;
            cur = parent;
        }
        return false;
    }

    /// Exit current scope
    pub fn exitScope(self: *LifetimeTracker, scope_id: u32) !void {
        // Release borrows whose own lifetime ends with this scope before
        // checking for dangling references: a borrow dying in the same scope
        // as its referent does not outlive it, and must not linger after exit.
        var expired_borrows = std.ArrayList([]const u8).empty;
        defer expired_borrows.deinit(self.allocator);

        var exp_iter = self.active_borrows.iterator();
        while (exp_iter.next()) |borrow| {
            if (self.var_lifetimes.get(borrow.key_ptr.*)) |borrow_lt| {
                if (borrow_lt.scope_id == scope_id) {
                    try expired_borrows.append(self.allocator, borrow.key_ptr.*);
                }
            }
        }
        for (expired_borrows.items) |bname| {
            _ = self.active_borrows.remove(bname);
        }

        // Check for dangling references (remaining borrows outliving this scope)
        // and mark variables declared in this scope as Dropped so subsequent
        // uses or borrows after scope exit are caught.
        var expired_vars = std.ArrayList([]const u8).empty;
        defer expired_vars.deinit(self.allocator);

        var iter = self.var_lifetimes.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.scope_id == scope_id) {
                try expired_vars.append(self.allocator, entry.key_ptr.*);
                // Check if this variable is still borrowed by an outer scope
                var borrow_iter = self.active_borrows.iterator();
                while (borrow_iter.next()) |borrow| {
                    if (std.mem.eql(u8, borrow.value_ptr.*, entry.key_ptr.*)) {
                        try self.addError(.{
                            .kind = .DanglingReference,
                            .message = try std.fmt.allocPrint(
                                self.allocator,
                                "Variable '{s}' goes out of scope but is still borrowed by '{s}'",
                                .{ entry.key_ptr.*, borrow.key_ptr.* },
                            ),
                            .location = null,
                            .variable_name = entry.key_ptr.*,
                        });
                    }
                }
            }
        }

        for (expired_vars.items) |vname| {
            try self.var_ownership.put(vname, .Dropped);
        }

        if (self.active_scopes.items.len > 0 and self.active_scopes.items[self.active_scopes.items.len - 1] == scope_id) {
            _ = self.active_scopes.pop();
        }
        if (self.scope_depth > 0) {
            self.scope_depth -= 1;
        }
    }

    /// Declare a new variable with ownership
    pub fn declareOwned(self: *LifetimeTracker, var_name: []const u8, scope_id: u32) !void {
        const lifetime = Lifetime.init(var_name, scope_id);
        try self.var_lifetimes.put(var_name, lifetime);
        try self.var_ownership.put(var_name, .Owned);
    }

    /// Create a shared borrow
    pub fn createBorrow(
        self: *LifetimeTracker,
        borrow_name: []const u8,
        source_var: []const u8,
        scope_id: u32,
        loc: ast.SourceLocation,
    ) !void {
        const source_state = self.var_ownership.get(source_var) orelse {
            try self.addError(.{
                .kind = .UseOfUndefined,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot borrow undefined variable '{s}'",
                    .{source_var},
                ),
                .location = loc,
                .variable_name = source_var,
            });
            return;
        };

        if (!source_state.canBorrow()) {
            try self.addError(.{
                .kind = .CannotBorrow,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot borrow '{s}' (state: {s})",
                    .{ source_var, @tagName(source_state) },
                ),
                .location = loc,
                .variable_name = source_var,
            });
            return;
        }

        // Check for conflicting mutable borrows
        if (self.hasMutableBorrow(source_var)) {
            try self.addError(.{
                .kind = .ConflictingBorrow,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot create shared borrow while mutable borrow of '{s}' exists",
                    .{source_var},
                ),
                .location = loc,
                .variable_name = source_var,
            });
            return;
        }

        const source_lifetime = self.var_lifetimes.get(source_var).?;
        const borrow_lifetime = Lifetime.init(borrow_name, scope_id);

        try self.var_lifetimes.put(borrow_name, borrow_lifetime);
        try self.var_ownership.put(borrow_name, .Borrowed);
        try self.active_borrows.put(borrow_name, source_var);

        // Add constraint: source must outlive borrow
        try self.constraints.append(self.allocator, LifetimeConstraint.init(source_lifetime, borrow_lifetime));
    }

    /// Create a mutable borrow
    pub fn createBorrowMut(
        self: *LifetimeTracker,
        borrow_name: []const u8,
        source_var: []const u8,
        scope_id: u32,
        loc: ast.SourceLocation,
    ) !void {
        const source_state = self.var_ownership.get(source_var) orelse {
            try self.addError(.{
                .kind = .UseOfUndefined,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot borrow undefined variable '{s}'",
                    .{source_var},
                ),
                .location = loc,
                .variable_name = source_var,
            });
            return;
        };

        if (!source_state.canBorrowMut()) {
            try self.addError(.{
                .kind = .CannotBorrowMut,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot mutably borrow '{s}' (state: {s})",
                    .{ source_var, @tagName(source_state) },
                ),
                .location = loc,
                .variable_name = source_var,
            });
            return;
        }

        // Check for any existing borrows
        if (self.hasAnyBorrow(source_var)) {
            try self.addError(.{
                .kind = .ConflictingBorrow,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot create mutable borrow while other borrows of '{s}' exist",
                    .{source_var},
                ),
                .location = loc,
                .variable_name = source_var,
            });
            return;
        }

        const source_lifetime = self.var_lifetimes.get(source_var).?;
        const borrow_lifetime = Lifetime.init(borrow_name, scope_id);

        try self.var_lifetimes.put(borrow_name, borrow_lifetime);
        try self.var_ownership.put(borrow_name, .BorrowedMut);
        try self.active_borrows.put(borrow_name, source_var);

        try self.constraints.append(self.allocator, LifetimeConstraint.init(source_lifetime, borrow_lifetime));
    }

    /// Move value from one variable to another
    pub fn moveValue(
        self: *LifetimeTracker,
        from: []const u8,
        to: []const u8,
        scope_id: u32,
        loc: ast.SourceLocation,
    ) !void {
        const source_state = self.var_ownership.get(from) orelse {
            try self.addError(.{
                .kind = .UseOfUndefined,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot move from undefined variable '{s}'",
                    .{from},
                ),
                .location = loc,
                .variable_name = from,
            });
            return;
        };

        if (!source_state.canMove()) {
            try self.addError(.{
                .kind = .UseAfterMove,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot move from '{s}' (state: {s})",
                    .{ from, @tagName(source_state) },
                ),
                .location = loc,
                .variable_name = from,
            });
            return;
        }

        if (self.hasAnyBorrow(from)) {
            try self.addError(.{
                .kind = .ConflictingBorrow,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot move '{s}' while it is borrowed",
                    .{from},
                ),
                .location = loc,
                .variable_name = from,
            });
            return;
        }

        // Prevent overwriting a destination variable that currently has active borrows.
        if (self.hasAnyBorrow(to)) {
            try self.addError(.{
                .kind = .ConflictingBorrow,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot overwrite '{s}' while it is borrowed",
                    .{to},
                ),
                .location = loc,
                .variable_name = to,
            });
            return;
        }

        // Mark source as moved
        try self.var_ownership.put(from, .Moved);

        // Create new owned variable
        const new_lifetime = Lifetime.init(to, scope_id);
        try self.var_lifetimes.put(to, new_lifetime);
        try self.var_ownership.put(to, .Owned);
    }

    /// Check if variable can be used
    pub fn checkUse(
        self: *LifetimeTracker,
        var_name: []const u8,
        loc: ast.SourceLocation,
    ) !void {
        const state = self.var_ownership.get(var_name) orelse {
            try self.addError(.{
                .kind = .UseOfUndefined,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Use of undefined variable '{s}'",
                    .{var_name},
                ),
                .location = loc,
                .variable_name = var_name,
            });
            return;
        };

        if (!state.canUse()) {
            const kind: LifetimeError.ErrorKind = if (state == .Dropped) .UseAfterFree else .UseAfterMove;
            const verb = if (state == .Dropped) "drop" else "move";
            try self.addError(.{
                .kind = kind,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Use of variable '{s}' after {s}",
                    .{ var_name, verb },
                ),
                .location = loc,
                .variable_name = var_name,
            });
        }
    }

    /// Check all lifetime constraints using the lexical scope tree (rejecting sibling-scope false outlives!).
    pub fn checkConstraints(self: *LifetimeTracker) !void {
        for (self.constraints.items) |constraint| {
            const ok = if (self.scope_parents.count() > 0)
                self.scopeOutlives(constraint.longer.scope_id, constraint.shorter.scope_id)
            else
                constraint.check();
            if (!ok) {
                try self.addError(.{
                    .kind = .LifetimeViolation,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Lifetime constraint violated: '{s}' does not outlive '{s}'",
                        .{ constraint.longer.name, constraint.shorter.name },
                    ),
                    .location = null,
                    .variable_name = constraint.shorter.name,
                });
            }
        }
    }

    fn hasAnyBorrow(self: *LifetimeTracker, source_var: []const u8) bool {
        var iter = self.active_borrows.iterator();
        while (iter.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*, source_var)) {
                return true;
            }
        }
        return false;
    }

    fn hasMutableBorrow(self: *LifetimeTracker, source_var: []const u8) bool {
        var iter = self.active_borrows.iterator();
        while (iter.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*, source_var)) {
                const state = self.var_ownership.get(entry.key_ptr.*) orelse continue;
                if (state == .BorrowedMut) {
                    return true;
                }
            }
        }
        return false;
    }

    fn addError(self: *LifetimeTracker, err: LifetimeError) !void {
        errdefer self.allocator.free(err.message);
        try self.errors.append(self.allocator, err);
    }

    fn addWarning(self: *LifetimeTracker, warning: LifetimeWarning) !void {
        errdefer self.allocator.free(warning.message);
        try self.warnings.append(self.allocator, warning);
    }

    pub fn hasErrors(self: *LifetimeTracker) bool {
        return self.errors.items.len > 0;
    }
};

/// Lifetime error
pub const LifetimeError = struct {
    kind: ErrorKind,
    message: []const u8,
    location: ?ast.SourceLocation,
    variable_name: []const u8,

    pub const ErrorKind = enum {
        DanglingReference,
        UseAfterMove,
        UseAfterFree,
        ConflictingBorrow,
        CannotBorrow,
        CannotBorrowMut,
        LifetimeViolation,
        UseOfUndefined,
    };
};

/// Lifetime warning
pub const LifetimeWarning = struct {
    message: []const u8,
    location: ?ast.SourceLocation,
};

// ============================================================================
// Tests
// ============================================================================

test "lifetime outlives" {
    const outer = Lifetime.init("outer", 1);
    const inner = Lifetime.init("inner", 2);
    const static = Lifetime.static();

    try std.testing.expect(outer.outlives(inner));
    try std.testing.expect(!inner.outlives(outer));
    try std.testing.expect(static.outlives(outer));
    try std.testing.expect(static.outlives(inner));
}

test "ownership state" {
    const owned = OwnershipState.Owned;
    const moved = OwnershipState.Moved;

    try std.testing.expect(owned.canUse());
    try std.testing.expect(owned.canMove());
    try std.testing.expect(!moved.canUse());
    try std.testing.expect(!moved.canMove());
}

test "lifetime tracker basic" {
    var tracker = LifetimeTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const scope1 = try tracker.enterScope();
    try tracker.declareOwned("x", scope1);

    const state = tracker.var_ownership.get("x");
    try std.testing.expect(state.? == .Owned);
}

test "move detection" {
    var tracker = LifetimeTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const scope1 = try tracker.enterScope();
    try tracker.declareOwned("x", scope1);

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };

    // Move x to y
    try tracker.moveValue("x", "y", scope1, loc);

    // Check that x cannot be used
    try tracker.checkUse("x", loc);

    try std.testing.expect(tracker.hasErrors());
}

test "borrow creation" {
    var tracker = LifetimeTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const scope1 = try tracker.enterScope();
    try tracker.declareOwned("x", scope1);

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };

    // Create shared borrow
    try tracker.createBorrow("r", "x", scope1, loc);

    const state = tracker.var_ownership.get("r");
    try std.testing.expect(state.? == .Borrowed);
}

test "conflicting borrows" {
    var tracker = LifetimeTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const scope1 = try tracker.enterScope();
    try tracker.declareOwned("x", scope1);

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };

    // Create mutable borrow
    try tracker.createBorrowMut("r1", "x", scope1, loc);

    // Try to create another borrow (should fail)
    try tracker.createBorrow("r2", "x", scope1, loc);

    try std.testing.expect(tracker.hasErrors());
}

test "dangling reference detection" {
    var tracker = LifetimeTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const scope1 = try tracker.enterScope();
    try tracker.declareOwned("x", scope1);

    const scope2 = try tracker.enterScope();
    try tracker.declareOwned("y", scope2);

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };

    // Create borrow from y in outer scope
    try tracker.createBorrow("r", "y", scope1, loc);

    // Exit inner scope (y goes out of scope)
    try tracker.exitScope(scope2);

    try std.testing.expect(tracker.hasErrors());
}

test "inner-scope borrow expires cleanly on exitScope" {
    var tracker = LifetimeTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    const outer = try tracker.enterScope();
    try tracker.declareOwned("x", outer);

    const inner = try tracker.enterScope();
    try tracker.createBorrow("r1", "x", inner, loc);
    try tracker.exitScope(inner);
    try std.testing.expect(!tracker.hasErrors());

    // After inner borrow expires, mutable borrow of x in outer scope is valid.
    try tracker.createBorrowMut("r2", "x", outer, loc);
    try std.testing.expect(!tracker.hasErrors());
}

test "cannot move value while borrowed" {
    var tracker = LifetimeTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    const scope1 = try tracker.enterScope();
    try tracker.declareOwned("x", scope1);
    try tracker.createBorrow("r", "x", scope1, loc);

    try tracker.moveValue("x", "y", scope1, loc);
    try std.testing.expect(tracker.hasErrors());
}

test "variable dropped on exitScope cannot be used afterwards" {
    var tracker = LifetimeTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    const inner = try tracker.enterScope();
    try tracker.declareOwned("tmp", inner);
    try tracker.exitScope(inner);
    try std.testing.expect(!tracker.hasErrors());

    try tracker.checkUse("tmp", loc);
    try std.testing.expect(tracker.hasErrors());
    try std.testing.expectEqual(LifetimeError.ErrorKind.UseAfterFree, tracker.errors.items[0].kind);
}

test "sibling scopes do not falsely outlive each other" {
    var tracker = LifetimeTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    const parent = try tracker.enterScope();
    const sib1 = try tracker.enterScope();
    try tracker.exitScope(sib1);
    const sib2 = try tracker.enterScope();
    try tracker.exitScope(sib2);
    try tracker.exitScope(parent);

    try std.testing.expect(tracker.scopeOutlives(parent, sib1));
    try std.testing.expect(tracker.scopeOutlives(parent, sib2));
    try std.testing.expect(!tracker.scopeOutlives(sib1, sib2));
    try std.testing.expect(!tracker.scopeOutlives(sib2, sib1));

    _ = loc;
    try tracker.constraints.append(std.testing.allocator, LifetimeConstraint.init(Lifetime.init("sib1", sib1), Lifetime.init("sib2", sib2)));
    try tracker.checkConstraints();
    try std.testing.expect(tracker.hasErrors());
    try std.testing.expectEqual(LifetimeError.ErrorKind.LifetimeViolation, tracker.errors.items[0].kind);
}
