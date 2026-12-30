//! Pure-Zig model checking, anti-vacuous coverage tracking (`ReachTracker`),
//! property campaigns, and mutation testing inspired by Blood's `pkg/verify` (RFC 0003).

const std = @import("std");
const tape_mod = @import("tape.zig");
pub const Tape = tape_mod.Tape;

/// Honest 5-way verification verdict — bounded searches and random sampling
/// NEVER claim `.proved`.
pub const ProofKind = enum {
    proved,
    bounded,
    sampled,
    violated,
    unknown,
};

pub const ProofStats = struct {
    states_explored: usize = 0,
    edges_explored: usize = 0,
    max_depth_reached: usize = 0,
    trials_run: usize = 0,
};

pub fn Proof(comptime Action: type) type {
    return struct {
        kind: ProofKind,
        stats: ProofStats = .{},
        detail: []const u8 = "",
        counterexample: []Action = &.{},
        replay_token: ?[]u8 = null,

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            if (self.counterexample.len > 0) allocator.free(self.counterexample);
            if (self.replay_token) |tok| allocator.free(tok);
        }

        pub fn isProved(self: *const @This()) bool {
            return self.kind == .proved;
        }
    };
}

/// Anti-vacuous test reachability tracker (`always`, `sometimes`, `reachable`, `unreachable`).
/// Prevents tests from silently passing because key branches were never exercised.
pub const ReachTracker = struct {
    pub const Expectation = enum { always, sometimes, reachable, unreachable_ };

    const Entry = struct {
        expectation: Expectation,
        hits: u64 = 0,
        misses: u64 = 0,
    };

    allocator: std.mem.Allocator,
    entries: std.StringHashMap(Entry),

    pub fn init(allocator: std.mem.Allocator) ReachTracker {
        return .{
            .allocator = allocator,
            .entries = std.StringHashMap(Entry).init(allocator),
        };
    }

    pub fn deinit(self: *ReachTracker) void {
        self.entries.deinit();
    }

    pub fn expect(self: *ReachTracker, name: []const u8, exp: Expectation) !void {
        try self.entries.put(name, .{ .expectation = exp });
    }

    pub fn recordCondition(self: *ReachTracker, name: []const u8, cond: bool) void {
        if (self.entries.getPtr(name)) |e| {
            if (cond) e.hits += 1 else e.misses += 1;
        }
    }

    pub fn markReached(self: *ReachTracker, name: []const u8) void {
        if (self.entries.getPtr(name)) |e| e.hits += 1;
    }

    /// Returns the first violated expectation name, or `null` when every expectation holds.
    pub fn checkAll(self: *const ReachTracker) ?[]const u8 {
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            const e = kv.value_ptr.*;
            switch (e.expectation) {
                .always => if (e.hits == 0 or e.misses > 0) return kv.key_ptr.*,
                .sometimes => if (e.hits == 0) return kv.key_ptr.*,
                .reachable => if (e.hits == 0) return kv.key_ptr.*,
                .unreachable_ => if (e.hits > 0) return kv.key_ptr.*,
            }
        }
        return null;
    }
};

pub const ExploreOptions = struct {
    max_states: usize = 100_000,
    max_depth: usize = 64,
    allow_deadlock: bool = true,
};

/// Exhaustive BFS finite-state model checker.
/// `Model` must expose:
///   - `pub const State: type` (hashable/equatable value type)
///   - `pub const Action: type`
///   - `pub fn initState() State`
///   - `pub fn actions(state: State, out: *std.ArrayList(Action), alloc: std.mem.Allocator) !void`
///   - `pub fn step(state: State, action: Action) ?State`
///   - `pub fn checkInvariant(state: State) ?[]const u8` (returns violation message or null)
pub fn exploreModel(
    comptime Model: type,
    allocator: std.mem.Allocator,
    opts: ExploreOptions,
) !Proof(Model.Action) {
    const Node = struct {
        state: Model.State,
        parent: ?usize,
        via_action: ?Model.Action,
        depth: usize,
    };

    var visited = std.AutoHashMap(Model.State, void).init(allocator);
    defer visited.deinit();

    var queue = std.ArrayList(Node).empty;
    defer queue.deinit(allocator);

    var act_buf = std.ArrayList(Model.Action).empty;
    defer act_buf.deinit(allocator);

    const start = Model.initState();
    try visited.put(start, {});
    try queue.append(allocator, .{ .state = start, .parent = null, .via_action = null, .depth = 0 });

    var stats = ProofStats{};
    var head: usize = 0;

    while (head < queue.items.len) : (head += 1) {
        const cur = queue.items[head];
        stats.states_explored += 1;
        if (cur.depth > stats.max_depth_reached) stats.max_depth_reached = cur.depth;

        if (Model.checkInvariant(cur.state)) |msg| {
            const trace = try reconstructTrace(Model.Action, allocator, queue.items, head);
            return .{ .kind = .violated, .stats = stats, .detail = msg, .counterexample = trace };
        }

        if (cur.depth >= opts.max_depth) {
            return .{ .kind = .bounded, .stats = stats, .detail = "max_depth reached before exhausting state space" };
        }

        act_buf.clearRetainingCapacity();
        try Model.actions(cur.state, &act_buf, allocator);
        if (act_buf.items.len == 0 and !opts.allow_deadlock) {
            const trace = try reconstructTrace(Model.Action, allocator, queue.items, head);
            return .{ .kind = .violated, .stats = stats, .detail = "deadlock: no enabled actions", .counterexample = trace };
        }

        for (act_buf.items) |act| {
            const next = Model.step(cur.state, act) orelse continue;
            stats.edges_explored += 1;
            if (visited.contains(next)) continue;
            if (visited.count() >= opts.max_states) {
                return .{ .kind = .bounded, .stats = stats, .detail = "max_states reached before exhausting state space" };
            }
            try visited.put(next, {});
            try queue.append(allocator, .{
                .state = next,
                .parent = head,
                .via_action = act,
                .depth = cur.depth + 1,
            });
        }
    }

    return .{ .kind = .proved, .stats = stats };
}

fn reconstructTrace(
    comptime Action: type,
    allocator: std.mem.Allocator,
    nodes: anytype,
    leaf_idx: usize,
) ![]Action {
    var rev = std.ArrayList(Action).empty;
    defer rev.deinit(allocator);
    var cur: ?usize = leaf_idx;
    while (cur) |idx| {
        if (nodes[idx].via_action) |a| try rev.append(allocator, a);
        cur = nodes[idx].parent;
    }
    const out = try allocator.alloc(Action, rev.items.len);
    for (rev.items, 0..) |a, i| {
        out[rev.items.len - 1 - i] = a;
    }
    return out;
}

/// Run a seeded Tape property campaign with automatic shrinking and `hm1_` replay token output.
pub fn runProperty(
    allocator: std.mem.Allocator,
    base_seed: u64,
    trials: usize,
    predicate: *const fn (*Tape) bool,
) !Proof(u64) {
    if (trials == 0) return .{ .kind = .unknown, .detail = "zero trials requested" };

    var trial: usize = 0;
    while (trial < trials) : (trial += 1) {
        var t = Tape.initSeed(allocator, base_seed +% @as(u64, trial));
        defer t.deinit();
        if (!predicate(&t)) {
            const shrunk = try tape_mod.shrinkFailingDrawsAlloc(allocator, t.recordedDraws(), predicate, 256);
            defer allocator.free(shrunk.draws);
            const tok = try tape_mod.encodeTokenAlloc(allocator, shrunk.draws);
            return .{
                .kind = .violated,
                .stats = .{ .trials_run = trial + 1 },
                .detail = "property violated (shrunk counterexample encoded in replay_token)",
                .replay_token = tok,
            };
        }
    }
    return .{ .kind = .sampled, .stats = .{ .trials_run = trials } };
}

test "verify: Airlock finite model proves mutual exclusion across all reachable states" {
    const AirlockModel = struct {
        pub const State = struct { inner_open: bool, outer_open: bool };
        pub const Action = enum { open_inner, close_inner, open_outer, close_outer };

        pub fn initState() State {
            return .{ .inner_open = false, .outer_open = false };
        }
        pub fn actions(s: State, out: *std.ArrayList(Action), alloc: std.mem.Allocator) !void {
            if (!s.inner_open and !s.outer_open) {
                try out.append(alloc, .open_inner);
                try out.append(alloc, .open_outer);
            }
            if (s.inner_open) try out.append(alloc, .close_inner);
            if (s.outer_open) try out.append(alloc, .close_outer);
        }
        pub fn step(s: State, a: Action) ?State {
            return switch (a) {
                .open_inner => .{ .inner_open = true, .outer_open = s.outer_open },
                .close_inner => .{ .inner_open = false, .outer_open = s.outer_open },
                .open_outer => .{ .inner_open = s.inner_open, .outer_open = true },
                .close_outer => .{ .inner_open = s.inner_open, .outer_open = false },
            };
        }
        pub fn checkInvariant(s: State) ?[]const u8 {
            if (s.inner_open and s.outer_open) return "both airlock doors open simultaneously";
            return null;
        }
    };

    var proof = try exploreModel(AirlockModel, std.testing.allocator, .{ .allow_deadlock = false });
    defer proof.deinit(std.testing.allocator);
    try std.testing.expect(proof.isProved());
    try std.testing.expectEqual(@as(usize, 3), proof.stats.states_explored);
}

test "verify: ReachTracker catches vacuous passes and runProperty returns shrunk hm1_ token" {
    var rt = ReachTracker.init(std.testing.allocator);
    defer rt.deinit();
    try rt.expect("non_negative", .always);
    try rt.expect("edge_case", .sometimes);
    rt.recordCondition("non_negative", true);
    // `edge_case` never hit -> catches vacuous pass!
    try std.testing.expectEqualStrings("edge_case", rt.checkAll().?);
    rt.recordCondition("edge_case", true);
    try std.testing.expect(rt.checkAll() == null);

    var p = try runProperty(std.testing.allocator, 10, 50, struct {
        fn prop(t: *Tape) bool {
            const x = t.pick(100) catch return true;
            return x < 10;
        }
    }.prop);
    defer p.deinit(std.testing.allocator);
    try std.testing.expectEqual(ProofKind.violated, p.kind);
    try std.testing.expect(p.replay_token != null);
}
