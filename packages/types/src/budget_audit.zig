const std = @import("std");

/// Summary of transitive heap allocations reachable from a function.
pub const AllocBound = union(enum) {
    exact: u64,
    unbounded,

    pub fn exceeds(self: AllocBound, limit: u32) bool {
        return switch (self) {
            .exact => |n| n > limit,
            .unbounded => true,
        };
    }
};

/// Static call-graph node extracted from a typed Home module.
pub const FunctionBudgetNode = struct {
    name: []const u8,
    /// Declared `@budget(max_heap_allocs: N)` cap, or `null` if unconstrained.
    max_heap_allocs: ?u32 = null,
    /// Number of direct heap allocations performed inside this function body.
    direct_heap_allocs: u32 = 0,
    /// True if this function is an unverified `extern` / dynamic call that may allocate.
    may_allocate_unbounded: bool = false,
    /// Direct callees invoked by this function.
    callees: []const []const u8 = &.{},
};

/// Actionable violation emitted when a function exceeds its `@budget(max_heap_allocs: N)`.
pub const BudgetViolation = struct {
    function_name: []const u8,
    declared_limit: u32,
    observed: AllocBound,
    /// Shortest witness call stack from `function_name` to an allocating leaf/cycle.
    witness_chain: []const []const u8,

    pub fn deinit(self: *BudgetViolation, allocator: std.mem.Allocator) void {
        allocator.free(self.witness_chain);
    }
};

fn findIndex(nodes: []const FunctionBudgetNode, name: []const u8) ?usize {
    for (nodes, 0..) |n, i| {
        if (std.mem.eql(u8, n.name, name)) return i;
    }
    return null;
}

/// Evaluate the transitive heap-allocation bound for `start_idx`, detecting
/// cycles safely: a recursive cycle that performs 0 allocations remains `exact(0)`,
/// whereas any cycle touching a direct allocation or unbounded extern is `.unbounded`.
fn computeTransitive(
    nodes: []const FunctionBudgetNode,
    idx: usize,
    on_stack: []bool,
) AllocBound {
    const node = nodes[idx];
    if (node.may_allocate_unbounded) return .unbounded;

    on_stack[idx] = true;
    defer on_stack[idx] = false;

    var total: u64 = node.direct_heap_allocs;
    var has_cycle = false;

    for (node.callees) |callee_name| {
        const callee_idx = findIndex(nodes, callee_name) orelse {
            // Unknown external callee is conservatively treated as unbounded.
            return .unbounded;
        };
        if (on_stack[callee_idx]) {
            has_cycle = true;
            continue;
        }
        switch (computeTransitive(nodes, callee_idx, on_stack)) {
            .unbounded => return .unbounded,
            .exact => |sub| total +|= sub,
        }
    }

    if (has_cycle and total > 0) return .unbounded;
    return .{ .exact = total };
}

/// BFS to find the shortest witness call path from `start_idx` to an allocating
/// or unknown/unbounded callee.
fn findAllocWitnessChainAlloc(
    allocator: std.mem.Allocator,
    nodes: []const FunctionBudgetNode,
    start_idx: usize,
) ![]const []const u8 {
    var visited = try allocator.alloc(bool, nodes.len);
    defer allocator.free(visited);
    @memset(visited, false);

    var parent = try allocator.alloc(?usize, nodes.len);
    defer allocator.free(parent);
    @memset(parent, null);

    var queue: std.ArrayList(usize) = .empty;
    defer queue.deinit(allocator);

    visited[start_idx] = true;
    try queue.append(allocator, start_idx);

    var target_idx: ?usize = null;
    var unknown_callee: ?[]const u8 = null;
    var head: usize = 0;

    while (head < queue.items.len) : (head += 1) {
        const cur = queue.items[head];
        const node = nodes[cur];
        if (node.direct_heap_allocs > 0 or node.may_allocate_unbounded) {
            target_idx = cur;
            break;
        }
        for (node.callees) |callee_name| {
            const c_idx = findIndex(nodes, callee_name) orelse {
                target_idx = cur;
                unknown_callee = callee_name;
                break;
            };
            if (!visited[c_idx]) {
                visited[c_idx] = true;
                parent[c_idx] = cur;
                try queue.append(allocator, c_idx);
            }
        }
        if (target_idx != null) break;
    }

    var rev: std.ArrayList([]const u8) = .empty;
    defer rev.deinit(allocator);

    if (unknown_callee) |u| {
        try rev.append(allocator, u);
    }

    var walk: ?usize = target_idx orelse start_idx;
    while (walk) |i| {
        try rev.append(allocator, nodes[i].name);
        walk = parent[i];
    }

    const chain = try allocator.alloc([]const u8, rev.items.len);
    for (0..rev.items.len) |i| {
        chain[i] = rev.items[rev.items.len - 1 - i];
    }
    return chain;
}

/// Audit all functions with a declared `@budget(max_heap_allocs: N)` cap.
/// Caller owns the returned slice and must call `deinit` on each violation.
pub fn auditHeapBudgetsAlloc(
    allocator: std.mem.Allocator,
    nodes: []const FunctionBudgetNode,
) ![]BudgetViolation {
    var violations: std.ArrayList(BudgetViolation) = .empty;
    errdefer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    const on_stack = try allocator.alloc(bool, nodes.len);
    defer allocator.free(on_stack);

    for (nodes, 0..) |node, i| {
        const limit = node.max_heap_allocs orelse continue;
        @memset(on_stack, false);
        const observed = computeTransitive(nodes, i, on_stack);
        if (observed.exceeds(limit)) {
            const chain = try findAllocWitnessChainAlloc(allocator, nodes, i);
            try violations.append(allocator, .{
                .function_name = node.name,
                .declared_limit = limit,
                .observed = observed,
                .witness_chain = chain,
            });
        }
    }

    return violations.toOwnedSlice(allocator);
}

test "budget_audit: catches transitive heap allocations with witness stack and permits pure cycles" {
    const alloc = std.testing.allocator;

    const nodes = [_]FunctionBudgetNode{
        .{
            .name = "render_frame",
            .max_heap_allocs = 0,
            .callees = &.{ "update_physics", "format_hud" },
        },
        .{
            .name = "update_physics",
            .max_heap_allocs = 0,
            .callees = &.{"step_joint"},
        },
        .{
            .name = "step_joint",
            .callees = &.{"update_physics"}, // pure zero-alloc mutual recursion
        },
        .{
            .name = "format_hud",
            .callees = &.{"alloc_label"},
        },
        .{
            .name = "alloc_label",
            .direct_heap_allocs = 1,
        },
        .{
            .name = "bounded_ok",
            .max_heap_allocs = 2,
            .direct_heap_allocs = 1,
            .callees = &.{"alloc_label"},
        },
        .{
            .name = "alloc_cycle",
            .max_heap_allocs = 5,
            .direct_heap_allocs = 1,
            .callees = &.{"alloc_cycle"},
        },
    };

    const violations = try auditHeapBudgetsAlloc(alloc, &nodes);
    defer {
        for (violations) |*v| v.deinit(alloc);
        alloc.free(violations);
    }

    // `update_physics` (pure cycle) and `bounded_ok` (total 2 <= 2) must pass.
    // `render_frame` (1 > 0) and `alloc_cycle` (unbounded > 5) must fail.
    try std.testing.expectEqual(@as(usize, 2), violations.len);

    try std.testing.expectEqualStrings("render_frame", violations[0].function_name);
    try std.testing.expectEqual(@as(usize, 3), violations[0].witness_chain.len);
    try std.testing.expectEqualStrings("render_frame", violations[0].witness_chain[0]);
    try std.testing.expectEqualStrings("format_hud", violations[0].witness_chain[1]);
    try std.testing.expectEqualStrings("alloc_label", violations[0].witness_chain[2]);

    try std.testing.expectEqualStrings("alloc_cycle", violations[1].function_name);
    try std.testing.expect(violations[1].observed == .unbounded);
}
