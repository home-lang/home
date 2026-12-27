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
    UseWhileMutablyBorrowed,
    MoveWhileBorrowed,
    MultipleMutableBorrows,
    BorrowWhileMutablyBorrowed,
    MutBorrowWhileBorrowed,
} || std.mem.Allocator.Error;

/// Ownership tracker for borrow checking
pub const OwnershipTracker = struct {
    allocator: std.mem.Allocator,
    variables: std.StringHashMap(OwnershipInfo),
    /// Per-scope stack of shadowed outer variables restored on `exitScope()`
    shadowed: std.ArrayList(ShadowedVar),
    errors: std.ArrayList(OwnershipErrorInfo),
    /// Current scope depth (increments on entering blocks, decrements on exit)
    current_scope: usize,

    const ShadowedVar = struct {
        name: []u8,
        info: OwnershipInfo,
        shadowed_at_scope: usize,
    };

    pub const OwnershipErrorInfo = struct {
        message: []const u8,
        loc: ast.SourceLocation,
    };

    pub fn init(allocator: std.mem.Allocator) OwnershipTracker {
        return .{
            .allocator = allocator,
            .variables = std.StringHashMap(OwnershipInfo).init(allocator),
            .shadowed = std.ArrayList(ShadowedVar).empty,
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

        for (self.shadowed.items) |*s| {
            self.allocator.free(s.name);
            s.info.borrows.deinit(self.allocator);
        }
        self.shadowed.deinit(self.allocator);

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
        for (self.shadowed.items) |*s| {
            self.allocator.free(s.name);
            s.info.borrows.deinit(self.allocator);
        }
        self.shadowed.clearRetainingCapacity();
        self.current_scope = 0;
    }

    /// Register a new variable as owned
    pub fn define(self: *OwnershipTracker, name: []const u8, typ: Type, loc: ast.SourceLocation) !void {
        // When a binding shadows an outer-scope OR same-scope variable, preserve the
        // prior OwnershipInfo (including active borrows and Moved state) in `shadowed`
        // so active borrows are never silently dropped on re-definition.
        const entry = try self.variables.getOrPut(name);
        if (entry.found_existing) {
            const saved_name = try self.allocator.dupe(u8, entry.key_ptr.*);
            errdefer self.allocator.free(saved_name);
            var saved_info = entry.value_ptr.*;
            saved_info.name = saved_name;
            try self.shadowed.append(self.allocator, .{
                .name = saved_name,
                .info = saved_info,
                .shadowed_at_scope = self.current_scope,
            });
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

    /// Snapshot ownership states and active borrows for branch isolation.
    pub const StateSnapshot = struct {
        pub const SavedEntry = struct {
            state: OwnershipState,
            location: ast.SourceLocation,
            borrows: std.ArrayList(BorrowRecord),
        };
        states: std.StringHashMap(SavedEntry),
        allocator: std.mem.Allocator,

        pub fn deinit(self: *StateSnapshot) void {
            var it = self.states.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                entry.value_ptr.borrows.deinit(self.allocator);
            }
            self.states.deinit();
        }
    };

    pub fn snapshotStates(self: *const OwnershipTracker) !StateSnapshot {
        var states = std.StringHashMap(StateSnapshot.SavedEntry).init(self.allocator);
        errdefer {
            var it = states.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                entry.value_ptr.borrows.deinit(self.allocator);
            }
            states.deinit();
        }
        var it = self.variables.iterator();
        while (it.next()) |entry| {
            const k = try self.allocator.dupe(u8, entry.key_ptr.*);
            errdefer self.allocator.free(k);
            var borrows_copy = std.ArrayList(BorrowRecord).empty;
            errdefer borrows_copy.deinit(self.allocator);
            try borrows_copy.appendSlice(self.allocator, entry.value_ptr.borrows.items);
            try states.put(k, .{
                .state = entry.value_ptr.state,
                .location = entry.value_ptr.location,
                .borrows = borrows_copy,
            });
        }
        return .{ .states = states, .allocator = self.allocator };
    }

    pub fn restoreStates(self: *OwnershipTracker, snap: *const StateSnapshot) !void {
        var it = self.variables.iterator();
        while (it.next()) |entry| {
            if (snap.states.get(entry.key_ptr.*)) |saved| {
                entry.value_ptr.state = saved.state;
                entry.value_ptr.location = saved.location;
                entry.value_ptr.borrows.clearRetainingCapacity();
                try entry.value_ptr.borrows.appendSlice(self.allocator, saved.borrows.items);
            }
        }
    }

    fn stateRank(state: OwnershipState) u8 {
        return switch (state) {
            .Owned => 0,
            .Borrowed => 1,
            .MutBorrowed => 2,
            .Moved => 3,
        };
    }

    /// Conservatively join another branch's ownership & borrow state into `self`
    /// using the full lattice (`Owned < Borrowed < MutBorrowed < Moved`) and
    /// merging active `BorrowRecord`s from both branches.
    pub fn joinMovedFrom(self: *OwnershipTracker, other: *const StateSnapshot) !void {
        var it = self.variables.iterator();
        while (it.next()) |entry| {
            if (other.states.get(entry.key_ptr.*)) |saved| {
                if (stateRank(saved.state) > stateRank(entry.value_ptr.state)) {
                    entry.value_ptr.state = saved.state;
                    if (saved.state == .Moved) {
                        entry.value_ptr.location = saved.location;
                    }
                }
                for (saved.borrows.items) |sb| {
                    var exists = false;
                    for (entry.value_ptr.borrows.items) |eb| {
                        if (eb.is_mutable == sb.is_mutable and
                            eb.scope_depth == sb.scope_depth and
                            eb.location.line == sb.location.line and
                            eb.location.column == sb.location.column)
                        {
                            exists = true;
                            break;
                        }
                    }
                    if (!exists) {
                        try entry.value_ptr.borrows.append(self.allocator, sb);
                    }
                }
            }
        }
    }

    /// Enter a new scope (e.g., function, if block, loop)
    pub fn enterScope(self: *OwnershipTracker) void {
        self.current_scope += 1;
    }

    /// Exit a scope, dropping inner-scope bindings in-place (infallibly, zero
    /// heap allocation), restoring shadowed outer variables, and releasing
    /// borrows created at or below this scope.
    pub fn exitScope(self: *OwnershipTracker) void {
        if (self.current_scope == 0) return;

        // Remove expired inner-scope bindings in-place without allocating.
        while (true) {
            var victim_key: ?[]const u8 = null;
            var scan = self.variables.iterator();
            while (scan.next()) |entry| {
                if (entry.value_ptr.scope_depth >= self.current_scope) {
                    victim_key = entry.key_ptr.*;
                    break;
                }
            }
            const key = victim_key orelse break;
            if (self.variables.fetchRemove(key)) |kv| {
                var val = kv.value;
                val.borrows.deinit(self.allocator);
                self.allocator.free(kv.key);
            }
        }

        while (self.shadowed.items.len > 0) {
            const top = self.shadowed.items[self.shadowed.items.len - 1];
            if (top.shadowed_at_scope < self.current_scope) break;
            var restored = self.shadowed.pop().?;
            const gop = self.variables.getOrPut(restored.name) catch {
                self.allocator.free(restored.name);
                restored.info.borrows.deinit(self.allocator);
                continue;
            };
            if (gop.found_existing) {
                gop.value_ptr.borrows.deinit(self.allocator);
                self.allocator.free(restored.name);
                restored.info.name = gop.key_ptr.*;
                gop.value_ptr.* = restored.info;
            } else {
                gop.key_ptr.* = restored.name;
                restored.info.name = restored.name;
                gop.value_ptr.* = restored.info;
            }
        }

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

    /// Check if a variable can be used (not moved and not exclusively mutably borrowed)
    pub fn checkUse(self: *OwnershipTracker, name: []const u8, loc: ast.SourceLocation) !void {
        const info = self.variables.get(name) orelse return;

        if (info.state == .Moved) {
            const msg = try std.fmt.allocPrint(self.allocator, "Use of moved value '{s}'", .{name});
            try self.recordError(msg, loc);
            return error.UseAfterMove;
        }
        if (info.state == .MutBorrowed) {
            const msg = try std.fmt.allocPrint(self.allocator, "Cannot use '{s}' because it is mutably borrowed", .{name});
            try self.recordError(msg, loc);
            return error.UseWhileMutablyBorrowed;
        }
    }

    /// Mark a variable as moved, enforcing active-borrow and double-move checks.
    pub fn markMoved(self: *OwnershipTracker, name: []const u8) !void {
        const info = self.variables.getPtr(name) orelse return;
        if (!self.isMovable(info.type)) return;
        if (info.state == .Moved) {
            const msg = try std.fmt.allocPrint(self.allocator, "Use of moved value '{s}'", .{name});
            try self.recordError(msg, info.location);
            return error.UseAfterMove;
        }
        if (info.state == .Borrowed or info.state == .MutBorrowed or info.borrows.items.len > 0) {
            const msg = try std.fmt.allocPrint(self.allocator, "Cannot move '{s}' because it is borrowed", .{name});
            try self.recordError(msg, info.location);
            return error.MoveWhileBorrowed;
        }
        info.state = .Moved;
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

        // Check if borrowed (check both state and borrow list so joined states never fail open)
        if (info.state == .Borrowed or info.state == .MutBorrowed or info.borrows.items.len > 0) {
            if (info.borrows.items.len > 0) {
                const first_borrow = info.borrows.items[0];
                const borrow_kind = if (first_borrow.is_mutable) "mutably" else "immutably";
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot move '{s}' because it is borrowed {s} at line {d}",
                    .{ name, borrow_kind, first_borrow.location.line },
                );
                try self.recordError(msg, loc);
            } else {
                const borrow_kind = if (info.state == .MutBorrowed) "mutably" else "immutably";
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot move '{s}' because it is borrowed {s}",
                    .{ name, borrow_kind },
                );
                try self.recordError(msg, loc);
            }
            return error.MoveWhileBorrowed;
        }

        // Only move types that are not Copy
        if (self.isMovable(info.type)) {
            info.state = .Moved;
            info.location = loc; // Update location to move site
        }
    }

    /// Check if a type is movable (not Copy).
    /// Primitive types, shared `&T` references, and Copy compounds are Copy.
    /// Mutable references (`&mut T`), heap-owning types, and unknown/advanced
    /// types are movable (affine) to preserve exclusivity and memory safety.
    fn isMovable(self: *OwnershipTracker, typ: Type) bool {
        return switch (typ) {
            // Primitive scalar types are implicitly Copy.
            .Int, .I8, .I16, .I32, .I64, .I128,
            .U8, .U16, .U32, .U64, .U128,
            .Float, .F32, .F64,
            .Bool, .Void, .Never,
            => false,

            // Shared references (`&T`) are Copy; exclusive mutable references
            // (`&mut T`) are strictly affine (Move-only) to prevent aliasing!
            .Reference => false,
            .MutableReference => true,

            // Function pointers are Copy; literals are Copy.
            .Function, .Literal => false,

            // Heap-owning types transfer ownership on assignment.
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

            // Branded wraps a base type — movable iff the base type is.
            .Branded => |b| self.isMovable(b.base_type.*),

            // Intersection is movable iff any constituent type is movable.
            .Intersection => |ix| blk: {
                for (ix.types) |t| {
                    if (self.isMovable(t.*)) break :blk true;
                }
                break :blk false;
            },

            // Enums without movable payload data are Copy; with movable data they move.
            .Enum => |e| blk: {
                for (e.variants) |v| {
                    if (v.data_type) |dt| {
                        if (self.isMovable(dt)) break :blk true;
                    }
                }
                break :blk false;
            },

            // Generic / unresolved / conditional / mapped / unknown types —
            // default conservatively to Move so ownership violations are never missed.
            else => true,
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
                // Fail closed even if `info.borrows` is empty (e.g., after state restoration).
                var mut_line: usize = info.location.line;
                for (info.borrows.items) |b| {
                    if (b.is_mutable) {
                        mut_line = b.location.line;
                        break;
                    }
                }
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot borrow '{s}' as immutable while it is mutably borrowed at line {d}",
                    .{ name, mut_line },
                );
                try self.recordError(msg, loc);
                return error.BorrowWhileMutablyBorrowed;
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
                // Fail closed even if `info.borrows` is empty (e.g., after state restoration).
                var mut_line: usize = info.location.line;
                for (info.borrows.items) |b| {
                    if (b.is_mutable) {
                        mut_line = b.location.line;
                        break;
                    }
                }
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Cannot borrow '{s}' as mutable more than once (first mutable borrow at line {d})",
                    .{ name, mut_line },
                );
                try self.recordError(msg, loc);
                return error.MultipleMutableBorrows;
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
