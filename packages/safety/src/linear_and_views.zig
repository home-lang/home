//! Lifetime-free ownership extensions inspired by Blood's 16-rule ownership spec (RFC 0003):
//! - `LinearTracker`: must-consume-once (`linear` / `?Discard`) resource safety + `errdefer` unwind coverage
//! - `FieldViewTracker`: per-field live views (Rule 4), interprocedural `mut` call mutation-path
//!   summaries (Rule 5), temporary-empty `mut` places (Rule 8), and scoped arena escape checks (Rule 12).

const std = @import("std");

pub const OwnershipDiagnosticKind = enum {
    linear_not_consumed,
    use_after_consume,
    branch_linear_mismatch,
    live_view,
    mut_place_empty,
    region_escape_return,
};

pub const OwnershipDiagnostic = struct {
    kind: OwnershipDiagnosticKind,
    place: []const u8,
    detail: []const u8,
};

/// Tracks linear (`?Discard`, must-consume-once) bindings across lexical scopes,
/// conditional branches, and `errdefer` unwind handlers.
pub const LinearTracker = struct {
    pub const State = enum { live, consumed };

    pub const Binding = struct {
        name: []const u8,
        state: State = .live,
        scope_depth: usize,
        has_errdefer_cleanup: bool = false,
    };

    allocator: std.mem.Allocator,
    bindings: std.ArrayList(Binding) = .empty,
    scope_depth: usize = 0,
    diagnostics: std.ArrayList(OwnershipDiagnostic) = .empty,

    pub fn init(allocator: std.mem.Allocator) LinearTracker {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LinearTracker) void {
        self.bindings.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
    }

    pub fn enterScope(self: *LinearTracker) void {
        self.scope_depth += 1;
    }

    pub fn declareLinear(self: *LinearTracker, name: []const u8) !void {
        try self.bindings.append(self.allocator, .{
            .name = name,
            .state = .live,
            .scope_depth = self.scope_depth,
        });
    }

    /// Register an `errdefer` cleanup for a linear binding (satisfies error-path exits,
    /// while normal exit must still consume or transfer the binding).
    pub fn registerErrdefer(self: *LinearTracker, name: []const u8) void {
        var i: usize = self.bindings.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.bindings.items[i].name, name)) {
                self.bindings.items[i].has_errdefer_cleanup = true;
                return;
            }
        }
    }

    pub fn consume(self: *LinearTracker, name: []const u8) !void {
        var i: usize = self.bindings.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.bindings.items[i].name, name)) {
                if (self.bindings.items[i].state == .consumed) {
                    try self.diagnostics.append(self.allocator, .{
                        .kind = .use_after_consume,
                        .place = name,
                        .detail = "linear value was already consumed",
                    });
                    return;
                }
                self.bindings.items[i].state = .consumed;
                return;
            }
        }
    }

    /// Exit current scope (`is_error_exit == true` when unwinding via `?` / error return).
    pub fn exitScope(self: *LinearTracker, is_error_exit: bool) !void {
        var i: usize = self.bindings.items.len;
        while (i > 0) {
            i -= 1;
            if (self.bindings.items[i].scope_depth < self.scope_depth) break;
            const b = self.bindings.items[i];
            const ok = b.state == .consumed or (is_error_exit and b.has_errdefer_cleanup);
            if (!ok) {
                try self.diagnostics.append(self.allocator, .{
                    .kind = .linear_not_consumed,
                    .place = b.name,
                    .detail = "linear resource leaves scope without being consumed",
                });
            }
            _ = self.bindings.pop();
        }
        self.scope_depth -|= 1;
    }

    /// Verify two branch exit states agree on linear consumption for every outer binding.
    pub fn checkBranchJoin(self: *LinearTracker, name: []const u8, then_consumed: bool, else_consumed: bool) !void {
        if (then_consumed != else_consumed) {
            try self.diagnostics.append(self.allocator, .{
                .kind = .branch_linear_mismatch,
                .place = name,
                .detail = "linear value consumed on one branch but left live on another",
            });
        }
    }
};

/// Returns true if two dot-separated place paths alias or overlap (`g` overlaps `g.name`,
/// while sibling fields `g.name` and `g.score` are disjoint — Blood Rules 4 & 5).
pub fn placesOverlap(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (a.len < b.len and std.mem.startsWith(u8, b, a) and b[a.len] == '.') return true;
    if (b.len < a.len and std.mem.startsWith(u8, a, b) and a[b.len] == '.') return true;
    return false;
}

/// Lifetime-free view, per-field mutation summary, temp-empty `mut`, and arena escape checker.
pub const FieldViewTracker = struct {
    pub const ViewLoan = struct {
        holder: []const u8,
        source_place: []const u8,
        arena_depth: usize = 0, // > 0 if backed by a scoped Arena
        active: bool = true,
    };

    pub const TempEmptyPlace = struct {
        place: []const u8,
        scope_depth: usize,
        refilled: bool = false,
    };

    allocator: std.mem.Allocator,
    loans: std.ArrayList(ViewLoan) = .empty,
    temp_empties: std.ArrayList(TempEmptyPlace) = .empty,
    scope_depth: usize = 0,
    arena_depth: usize = 0,
    diagnostics: std.ArrayList(OwnershipDiagnostic) = .empty,

    pub fn init(allocator: std.mem.Allocator) FieldViewTracker {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FieldViewTracker) void {
        self.loans.deinit(self.allocator);
        self.temp_empties.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
    }

    pub fn enterScope(self: *FieldViewTracker) void {
        self.scope_depth += 1;
    }

    pub fn enterArena(self: *FieldViewTracker) void {
        self.arena_depth += 1;
    }

    pub fn exitArena(self: *FieldViewTracker) void {
        for (self.loans.items) |*l| {
            if (l.arena_depth == self.arena_depth) l.active = false;
        }
        self.arena_depth -|= 1;
    }

    pub fn createView(self: *FieldViewTracker, holder: []const u8, source_place: []const u8, from_arena: bool) !void {
        try self.loans.append(self.allocator, .{
            .holder = holder,
            .source_place = source_place,
            .arena_depth = if (from_arena) self.arena_depth else 0,
            .active = true,
        });
    }

    /// Rule 3: loan ends immediately at holder's last use.
    pub fn endView(self: *FieldViewTracker, holder: []const u8) void {
        for (self.loans.items) |*l| {
            if (l.active and std.mem.eql(u8, l.holder, holder)) {
                l.active = false;
            }
        }
    }

    /// Rule 4: writing `target_place` fails only if an active view overlaps `target_place`
    /// (sibling fields like `g.score` remain writable while `g.name` is viewed).
    pub fn checkWrite(self: *FieldViewTracker, target_place: []const u8) !void {
        // Refilling a temporarily empty `mut` place marks it full again (Rule 8).
        for (self.temp_empties.items) |*te| {
            if (!te.refilled and std.mem.eql(u8, te.place, target_place)) {
                te.refilled = true;
            }
        }
        for (self.loans.items) |l| {
            if (l.active and placesOverlap(l.source_place, target_place)) {
                try self.diagnostics.append(self.allocator, .{
                    .kind = .live_view,
                    .place = target_place,
                    .detail = "cannot mutate place while an active view borrows it",
                });
                return;
            }
        }
    }

    /// Rule 5: interprocedural `mut` call summary — `callee_mutated_fields` lists only the
    /// field paths mutated by the callee (e.g. `["score"]` on arg `g` -> checks `g.score`).
    pub fn checkMutCall(
        self: *FieldViewTracker,
        arg_place: []const u8,
        callee_mutated_fields: []const []const u8,
    ) !void {
        if (callee_mutated_fields.len == 0) {
            try self.checkWrite(arg_place);
            return;
        }
        for (callee_mutated_fields) |field| {
            var buf: [256]u8 = undefined;
            const full = std.fmt.bufPrint(&buf, "{s}.{s}", .{ arg_place, field }) catch arg_place;
            for (self.loans.items) |l| {
                if (l.active and placesOverlap(l.source_place, full)) {
                    try self.diagnostics.append(self.allocator, .{
                        .kind = .live_view,
                        .place = arg_place,
                        .detail = "mut call modifies a field currently borrowed by a live view",
                    });
                    return;
                }
            }
        }
    }

    /// Rule 8: temporarily move out of a `mut` place; must be refilled before scope exit.
    pub fn markTempEmpty(self: *FieldViewTracker, place: []const u8) !void {
        try self.temp_empties.append(self.allocator, .{
            .place = place,
            .scope_depth = self.scope_depth,
            .refilled = false,
        });
    }

    /// Rule 12: arena-backed views cannot be returned past their `provide { Arena }` block.
    pub fn checkReturnHolder(self: *FieldViewTracker, holder: []const u8) !void {
        for (self.loans.items) |l| {
            if (l.active and std.mem.eql(u8, l.holder, holder) and l.arena_depth > 0) {
                try self.diagnostics.append(self.allocator, .{
                    .kind = .region_escape_return,
                    .place = holder,
                    .detail = "arena-backed view cannot escape its Arena block",
                });
                return;
            }
        }
    }

    pub fn exitScope(self: *FieldViewTracker) !void {
        var i: usize = self.temp_empties.items.len;
        while (i > 0) {
            i -= 1;
            if (self.temp_empties.items[i].scope_depth < self.scope_depth) break;
            const te = self.temp_empties.items[i];
            if (!te.refilled) {
                try self.diagnostics.append(self.allocator, .{
                    .kind = .mut_place_empty,
                    .place = te.place,
                    .detail = "temporarily moved mut place was not refilled before scope exit",
                });
            }
            _ = self.temp_empties.pop();
        }
        self.scope_depth -|= 1;
    }
};

test "LinearTracker: enforces must-consume-once and errdefer unwind coverage" {
    var lt = LinearTracker.init(std.testing.allocator);
    defer lt.deinit();

    // Normal path with unconsumed linear resource -> linear_not_consumed
    lt.enterScope();
    try lt.declareLinear("fd");
    lt.registerErrdefer("fd");
    try lt.exitScope(false);
    try std.testing.expectEqual(@as(usize, 1), lt.diagnostics.items.len);
    try std.testing.expectEqual(OwnershipDiagnosticKind.linear_not_consumed, lt.diagnostics.items[0].kind);

    // Error unwind path covered by errdefer -> clean!
    lt.diagnostics.clearRetainingCapacity();
    lt.enterScope();
    try lt.declareLinear("fd2");
    lt.registerErrdefer("fd2");
    try lt.exitScope(true);
    try std.testing.expectEqual(@as(usize, 0), lt.diagnostics.items.len);

    // Double-consume -> use_after_consume
    lt.enterScope();
    try lt.declareLinear("task");
    try lt.consume("task");
    try lt.consume("task");
    try lt.exitScope(false);
    try std.testing.expectEqual(@as(usize, 1), lt.diagnostics.items.len);
    try std.testing.expectEqual(OwnershipDiagnosticKind.use_after_consume, lt.diagnostics.items[0].kind);
}

test "FieldViewTracker: per-field mutation summaries (Rules 4-5), temp-empty mut (Rule 8), arena escape (Rule 12)" {
    var fv = FieldViewTracker.init(std.testing.allocator);
    defer fv.deinit();

    fv.enterScope();
    try fv.createView("name_v", "g.name", false);

    // Rule 4: sibling write `g.score` is allowed while `g.name` is viewed.
    try fv.checkWrite("g.score");
    try std.testing.expectEqual(@as(usize, 0), fv.diagnostics.items.len);

    // Rule 5: `advance(mut g)` mutates only `score` -> survives!
    try fv.checkMutCall("g", &.{"score"});
    try std.testing.expectEqual(@as(usize, 0), fv.diagnostics.items.len);

    // Rule 5: `rename(mut g)` mutates `name` -> rejected (`live_view`)!
    try fv.checkMutCall("g", &.{"name"});
    try std.testing.expectEqual(@as(usize, 1), fv.diagnostics.items.len);
    try std.testing.expectEqual(OwnershipDiagnosticKind.live_view, fv.diagnostics.items[0].kind);

    // Rule 3: ending loan lets `g.name` be written cleanly.
    fv.diagnostics.clearRetainingCapacity();
    fv.endView("name_v");
    try fv.checkWrite("g.name");
    try std.testing.expectEqual(@as(usize, 0), fv.diagnostics.items.len);

    // Rule 8: temporary-empty `mut` place refilled before exit -> clean.
    try fv.markTempEmpty("p.a");
    try fv.checkWrite("p.a");
    try fv.exitScope();
    try std.testing.expectEqual(@as(usize, 0), fv.diagnostics.items.len);

    // Rule 12: arena-backed view cannot escape return.
    fv.enterArena();
    try fv.createView("slice", "arena_buf", true);
    try fv.checkReturnHolder("slice");
    fv.exitArena();
    try std.testing.expectEqual(@as(usize, 1), fv.diagnostics.items.len);
    try std.testing.expectEqual(OwnershipDiagnosticKind.region_escape_return, fv.diagnostics.items[0].kind);
}
