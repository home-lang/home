const std = @import("std");
const ast = @import("ast");
const Type = @import("type_system.zig").Type;

/// Ownership state of a value
pub const OwnershipState = enum {
    Owned,      // Variable owns the value
    Moved,      // Value has been moved out
    Borrowed,   // Value is borrowed (immutable)
    MutBorrowed, // Value is mutably borrowed
};

/// A single borrow record
pub const BorrowRecord = struct {
    is_mutable: bool,
    location: ast.SourceLocation,
    scope_depth: usize,
};

/// Information about a variable's ownership
pub const OwnershipInfo = struct {
    name: []const u8,
    state: OwnershipState,
    type: Type,
    location: ast.SourceLocation,
    /// Track individual borrows (for better error messages and scope management)
    borrows: std.ArrayList(BorrowRecord),
    /// Track the current scope depth
    scope_depth: usize,
};

pub const OwnershipError = error{
    UseAfterMove,
    MultipleMutableBorrows,
    BorrowWhileMutablyBorrowed,
    MutBorrowWhileBorrowed,
} || std.mem.Allocator.Error;

/// Ownership tracker for borrow checking
pub const OwnershipTracker = struct {
    allocator: std.mem.Allocator,
    variables: std.StringHashMap(OwnershipInfo),
    errors: std.ArrayList(OwnershipErrorInfo),
    /// Current scope depth (increments on entering blocks, decrements on exit)
    current_scope: usize,

    pub const OwnershipErrorInfo = struct {
        message: []const u8,
        loc: ast.SourceLocation,
    };

    pub fn init(allocator: std.mem.Allocator) OwnershipTracker {
        return .{
            .allocator = allocator,
            .variables = std.StringHashMap(OwnershipInfo).init(allocator),
            .errors = std.ArrayList(OwnershipErrorInfo).empty,
            .current_scope = 0,
        };
    }

    pub fn deinit(self: *OwnershipTracker) void {
        var it = self.variables.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.borrows.deinit(self.allocator);
        }
        self.variables.deinit();

        for (self.errors.items) |err_info| {
            self.allocator.free(err_info.message);
        }
        self.errors.deinit(self.allocator);
    }

    /// Discard variable and borrow facts from the previous callable while
    /// preserving accumulated diagnostics. Function and test bodies have
    /// independent local ownership domains; retaining these entries lets a
    /// same-named local inherit a stale Moved state from an earlier body.
    pub fn clearFlowFacts(self: *OwnershipTracker) void {
        var it = self.variables.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.borrows.deinit(self.allocator);
        }
        self.variables.clearRetainingCapacity();
        self.current_scope = 0;
    }

    /// Register a new variable as owned
    pub fn define(self: *OwnershipTracker, name: []const u8, typ: Type, loc: ast.SourceLocation) !void {
        // A repeated declaration replaces the facts, but the map still owns
        // its original key. Keep the value's name tied to that same storage.
        const entry = try self.variables.getOrPut(name);
        if (entry.found_existing) {
            entry.value_ptr.borrows.deinit(self.allocator);
        } else {
            errdefer _ = self.variables.remove(name);
            entry.key_ptr.* = try self.allocator.dupe(u8, name);
        }
        entry.value_ptr.* = .{
            .name = entry.key_ptr.*,
            .state = .Owned,
            .type = typ,
            .location = loc,
            .borrows = std.ArrayList(BorrowRecord).empty,
            .scope_depth = self.current_scope,
        };
    }

    /// Enter a new scope (e.g., function, if block, loop)
    pub fn enterScope(self: *OwnershipTracker) void {
        self.current_scope += 1;
    }

    /// Exit a scope, releasing borrows from this scope
    pub fn exitScope(self: *OwnershipTracker) void {
        if (self.current_scope == 0) return;

        var it = self.variables.iterator();
        while (it.next()) |entry| {
            const info = entry.value_ptr;

            // A moved variable remains moved when inner scopes exit; only
            // borrowed states transition back to Owned once their borrows end.
            if (info.state == .Moved) continue;

            // Remove borrows from the current scope
            var i: usize = 0;
            while (i < info.borrows.items.len) {
                if (info.borrows.items[i].scope_depth >= self.current_scope) {
                    _ = info.borrows.orderedRemove(i);
                } else {
                    i += 1;
                }
            }

            // Update ownership state based on remaining borrows
            if (info.borrows.items.len == 0) {
                info.state = .Owned;
            } else {
                // Check if any remaining borrow is mutable
                var has_mut = false;
                for (info.borrows.items) |b| {
                    if (b.is_mutable) {
                        has_mut = true;
                        break;
                    }
                }
                info.state = if (has_mut) .MutBorrowed else .Borrowed;
            }
        }

        self.current_scope -= 1;
    }

    fn recordError(self: *OwnershipTracker, msg: []const u8, loc: ast.SourceLocation) !void {
        errdefer self.allocator.free(msg);
        try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
    }

    /// Check if a variable can be used (not moved)
    pub fn checkUse(self: *OwnershipTracker, name: []const u8, loc: ast.SourceLocation) !void {
        const info = self.variables.get(name) orelse return;

        if (info.state == .Moved) {
            const msg = try std.fmt.allocPrint(self.allocator, "Use of moved value '{s}'", .{name});
            try self.recordError(msg, loc);
            return error.UseAfterMove;
        }
    }

    /// Mark a variable as moved
    pub fn markMoved(self: *OwnershipTracker, name: []const u8) !void {
        if (self.variables.getPtr(name)) |info| {
            // Only move types that are not Copy (for now, assume all are movable)
            if (self.isMovable(info.type)) {
                info.state = .Moved;
            }
        }
    }

    /// Move a variable (transfer ownership)
    /// This is used when a value is moved by passing to a function or assignment
    pub fn move(self: *OwnershipTracker, name: []const u8, loc: ast.SourceLocation) !void {
        const info = self.variables.getPtr(name) orelse return;

        // Check if already moved
        if (info.state == .Moved) {
            const msg = try std.fmt.allocPrint(
                self.allocator,
                "Use of moved value '{s}' (previously moved at line {d})",
                .{ name, info.location.line },
            );
            try self.recordError(msg, loc);
            return error.UseAfterMove;
        }

        // Check if borrowed (cannot move while borrowed)
        if (info.borrows.items.len > 0) {
            const first_borrow = info.borrows.items[0];
            const borrow_kind = if (first_borrow.is_mutable) "mutably" else "immutably";
            const msg = try std.fmt.allocPrint(
                self.allocator,
                "Cannot move '{s}' because it is borrowed {s} at line {d}",
                .{ name, borrow_kind, first_borrow.location.line },
            );
            try self.recordError(msg, loc);
            return error.MutBorrowWhileBorrowed;
        }

        // Only move types that are not Copy
        if (self.isMovable(info.type)) {
            info.state = .Moved;
            info.location = loc; // Update location to move site
        }
    }

    /// Check if a type is movable (not Copy).
    /// Primitive types and small value types are Copy (not movable).
    /// Heap-allocated and compound types are movable and subject to ownership rules.
    fn isMovable(self: *OwnershipTracker, typ: Type) bool {
        return switch (typ) {
            // Primitive scalar types are implicitly Copy — assigning them copies
            // the bits, so there is no ownership transfer.
            .Int, .I8, .I16, .I32, .I64, .I128,
            .U8, .U16, .U32, .U64, .U128,
            .Float, .F32, .F64,
            .Bool, .Void, .Never,
            => false,

            // References are Copy (the pointer value is copied).
            .Reference, .MutableReference => false,

            // Heap-owning types: String, Array, Map, structs, unions, futures, and Result types
            // transfer ownership on assignment.
            .String, .Array, .Map, .Struct, .Union, .Future, .Result => true,

            // Tuples are movable iff any element type is movable.
            .Tuple => |tup| blk: {
                for (tup.element_types) |elem| {
                    if (self.isMovable(elem)) break :blk true;
                }
                break :blk false;
            },

            // Optional wraps another type — movable iff the inner type is.
            .Optional => |inner| self.isMovable(inner.*),

            // Enums without movable payload data are Copy; with movable data they move.
            .Enum => |e| blk: {
                for (e.variants) |v| {
                    if (v.data_type) |dt| {
                        if (self.isMovable(dt)) break :blk true;
                    }
                }
                break :blk false;
            },

            // Generic / unresolved types — conservatively treat as movable so
            // ownership violations surface early rather than being silently missed.
            .Generic => true,

            // Everything else (type variables, special forms) — default to Copy
            // to avoid false positives in edge cases.
            else => false,
        };
    }

    /// Borrow a variable (immutable or mutable based on parameter)
    /// This is the main borrow method used by the borrow checker
    pub fn borrow(self: *OwnershipTracker, name: []const u8, is_mutable: bool, loc: ast.SourceLocation) !void {
        if (is_mutable) {
            return self.borrowMut(name, loc);
        } else {
            return self.borrowImmut(name, loc);
        }
    }

    /// Borrow a variable immutably
    pub fn borrowImmut(self: *OwnershipTracker, name: []const u8, loc: ast.SourceLocation) !void {
        const info = self.variables.getPtr(name) orelse return;

        switch (info.state) {
            .Owned, .Borrowed => {
                // Can have multiple immutable borrows
                try info.borrows.append(self.allocator, .{
                    .is_mutable = false,
                    .location = loc,
                    .scope_depth = self.current_scope,
                });
                info.state = .Borrowed;
            },
            .MutBorrowed => {
                // Check if there's an active mutable borrow
                for (info.borrows.items) |b| {
                    if (b.is_mutable) {
                        const msg = try std.fmt.allocPrint(
                            self.allocator,
                            "Cannot borrow '{s}' as immutable while it is mutably borrowed at line {d}",
                            .{ name, b.location.line },
                        );
                        try self.recordError(msg, loc);
                        return error.BorrowWhileMutablyBorrowed;
                    }
                }
            },
            .Moved => {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot borrow moved value '{s}' (moved at line {d})",
                    .{ name, info.location.line },
                );
                try self.recordError(msg, loc);
                return error.UseAfterMove;
            },
        }
    }

    /// Borrow a variable mutably
    pub fn borrowMut(self: *OwnershipTracker, name: []const u8, loc: ast.SourceLocation) !void {
        const info = self.variables.getPtr(name) orelse return;

        switch (info.state) {
            .Owned => {
                // No existing borrows, safe to mutably borrow
                try info.borrows.append(self.allocator, .{
                    .is_mutable = true,
                    .location = loc,
                    .scope_depth = self.current_scope,
                });
                info.state = .MutBorrowed;
            },
            .Borrowed => {
                // Report the first conflicting immutable borrow
                const borrow_line: usize = if (info.borrows.items.len > 0) info.borrows.items[0].location.line else info.location.line;
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot borrow '{s}' as mutable while it is borrowed at line {d}",
                    .{ name, borrow_line },
                );
                try self.recordError(msg, loc);
                return error.MutBorrowWhileBorrowed;
            },
            .MutBorrowed => {
                // Report the existing mutable borrow
                for (info.borrows.items) |b| {
                    if (b.is_mutable) {
                        const msg = try std.fmt.allocPrint(
                            self.allocator,
                            "Cannot borrow '{s}' as mutable more than once (first mutable borrow at line {d})",
                            .{ name, b.location.line },
                        );
                        try self.recordError(msg, loc);
                        return error.MultipleMutableBorrows;
                    }
                }
            },
            .Moved => {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot borrow moved value '{s}' (moved at line {d})",
                    .{ name, info.location.line },
                );
                try self.recordError(msg, loc);
                return error.UseAfterMove;
            },
        }
    }

    pub const StateSnapshot = struct {
        states: std.StringHashMap(OwnershipState),

        pub fn deinit(self: *StateSnapshot) void {
            self.states.deinit();
        }
    };

    pub fn snapshotStates(self: *const OwnershipTracker) !StateSnapshot {
        var states = std.StringHashMap(OwnershipState).init(self.allocator);
        errdefer states.deinit();
        var it = self.variables.iterator();
        while (it.next()) |entry| {
            try states.put(entry.key_ptr.*, entry.value_ptr.state);
        }
        return .{ .states = states };
    }

    pub fn restoreStates(self: *OwnershipTracker, snapshot: *const StateSnapshot) void {
        var it = snapshot.states.iterator();
        while (it.next()) |entry| {
            if (self.variables.getPtr(entry.key_ptr.*)) |info| {
                info.state = entry.value_ptr.*;
            }
        }
    }

    pub fn joinMovedFrom(self: *OwnershipTracker, other: *const StateSnapshot) void {
        var it = other.states.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == .Moved) {
                if (self.variables.getPtr(entry.key_ptr.*)) |info| {
                    info.state = .Moved;
                }
            }
        }
    }

    pub fn hasErrors(self: *OwnershipTracker) bool {
        return self.errors.items.len > 0;
    }
};

test "exitScope preserves Moved state and rejects use-after-move" {
    var tracker = OwnershipTracker.init(std.testing.allocator);
    defer tracker.deinit();

    const loc1 = ast.SourceLocation{ .line = 1, .column = 1 };
    const loc2 = ast.SourceLocation{ .line = 2, .column = 1 };
    const loc3 = ast.SourceLocation{ .line = 5, .column = 1 };

    try tracker.define("s", Type.String, loc1);
    try tracker.move("s", loc2);

    tracker.enterScope();
    tracker.exitScope();

    try std.testing.expectError(error.UseAfterMove, tracker.checkUse("s", loc3));
    try std.testing.expect(tracker.hasErrors());
}
