// Register Allocator with Graph Coloring
// Implements live range analysis, interference graph construction, and graph coloring

const std = @import("std");
const IR = @import("optimizer.zig").IR;

/// Register allocation result
pub const RegisterAllocation = struct {
    allocator: std.mem.Allocator,
    /// Maps virtual registers to physical registers (u16 -> u16)
    assignments: std.AutoHashMap(u16, u16),
    /// Spilled registers that need stack slots
    spilled: std.ArrayList(u16),

    pub fn init(allocator: std.mem.Allocator) RegisterAllocation {
        return .{
            .allocator = allocator,
            .assignments = std.AutoHashMap(u16, u16).init(allocator),
            .spilled = std.ArrayList(u16).empty,
        };
    }

    pub fn deinit(self: *RegisterAllocation) void {
        self.assignments.deinit();
        self.spilled.deinit(self.allocator);
    }

    pub fn getPhysicalRegister(self: *const RegisterAllocation, virtual_reg: u16) ?u16 {
        return self.assignments.get(virtual_reg);
    }

    pub fn isSpilled(self: *const RegisterAllocation, virtual_reg: u16) bool {
        for (self.spilled.items) |spill| {
            if (spill == virtual_reg) return true;
        }
        return false;
    }
};

/// Live range for a virtual register
pub const LiveRange = struct {
    start: usize, // First instruction that defines/uses this register
    end: usize, // Last instruction that uses this register
};

/// Interference graph for register allocation
pub const InterferenceGraph = struct {
    allocator: std.mem.Allocator,
    /// Number of virtual registers
    num_registers: usize,
    /// Adjacency matrix for interference
    /// edges[i][j] = true means registers i and j interfere
    edges: [][]bool,

    pub fn init(allocator: std.mem.Allocator, num_registers: usize) !InterferenceGraph {
        const edges = try allocator.alloc([]bool, num_registers);
        var initialized: usize = 0;
        errdefer {
            for (edges[0..initialized]) |row| allocator.free(row);
            allocator.free(edges);
        }
        for (edges) |*row| {
            row.* = try allocator.alloc(bool, num_registers);
            @memset(row.*, false);
            initialized += 1;
        }

        return .{
            .allocator = allocator,
            .num_registers = num_registers,
            .edges = edges,
        };
    }

    pub fn deinit(self: *InterferenceGraph) void {
        for (self.edges) |row| {
            self.allocator.free(row);
        }
        self.allocator.free(self.edges);
    }

    pub fn addEdge(self: *InterferenceGraph, reg1: usize, reg2: usize) void {
        if (reg1 >= self.num_registers or reg2 >= self.num_registers) return;
        self.edges[reg1][reg2] = true;
        self.edges[reg2][reg1] = true;
    }

    pub fn interferes(self: *const InterferenceGraph, reg1: usize, reg2: usize) bool {
        if (reg1 >= self.num_registers or reg2 >= self.num_registers) return false;
        return self.edges[reg1][reg2];
    }

    pub fn degree(self: *const InterferenceGraph, reg: usize) usize {
        if (reg >= self.num_registers) return 0;
        var count: usize = 0;
        for (self.edges[reg]) |edge| {
            if (edge) count += 1;
        }
        return count;
    }
};

/// Graph coloring register allocator
pub const GraphColoringAllocator = struct {
    allocator: std.mem.Allocator,
    /// Number of available physical registers
    num_physical_regs: u8,
    /// Target architecture
    arch: Architecture,

    pub const Architecture = enum {
        x64, // 16 general-purpose registers (rax-r15)
        arm64, // 31 general-purpose registers (x0-x30)
        riscv64, // 32 general-purpose registers (x0-x31)
    };

    pub fn init(allocator: std.mem.Allocator, arch: Architecture) GraphColoringAllocator {
        const num_regs: u8 = switch (arch) {
            .x64 => 14, // Reserve rsp and rbp
            .arm64 => 27, // Reserve sp, x30 (LR), x29 (FP), and x18 (platform register)
            .riscv64 => 30, // Reserve x0 (zero) and sp
        };

        return .{
            .allocator = allocator,
            .num_physical_regs = num_regs,
            .arch = arch,
        };
    }

    const RegSet = std.StaticBitSet(256);

    fn blockUseDef(block: *const IR.BasicBlock, use_set: *RegSet, def_set: *RegSet) void {
        const noteUse = struct {
            fn f(u: *RegSet, d: *const RegSet, v: IR.Value) void {
                if (v == .register and !d.isSet(v.register)) u.set(v.register);
            }
        }.f;
        const noteDef = struct {
            fn f(d: *RegSet, v: IR.Value) void {
                if (v == .register) d.set(v.register);
            }
        }.f;
        for (block.instructions.items) |inst| {
            switch (inst) {
                .add, .sub, .mul, .div, .and_, .or_, .xor, .shl, .shr, .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |op| {
                    noteUse(use_set, def_set, op.lhs);
                    noteUse(use_set, def_set, op.rhs);
                    noteDef(def_set, op.dest);
                },
                .vec_add, .vec_mul => |op| {
                    noteUse(use_set, def_set, op.lhs);
                    noteUse(use_set, def_set, op.rhs);
                    noteDef(def_set, op.dest);
                },
                .load => |op| {
                    noteUse(use_set, def_set, op.addr);
                    noteDef(def_set, op.dest);
                },
                .vec_load => |op| {
                    noteUse(use_set, def_set, op.addr);
                    noteDef(def_set, op.dest);
                },
                .store => |op| {
                    noteUse(use_set, def_set, op.addr);
                    noteUse(use_set, def_set, op.value);
                },
                .vec_store => |op| {
                    noteUse(use_set, def_set, op.addr);
                    noteUse(use_set, def_set, op.value);
                },
                .move => |op| {
                    noteUse(use_set, def_set, op.src);
                    noteDef(def_set, op.dest);
                },
                .call => |op| {
                    for (op.args) |a| noteUse(use_set, def_set, a);
                    if (op.dest) |d| noteDef(def_set, d);
                },
                .branch => |op| noteUse(use_set, def_set, op.condition),
                .ret => |op| if (op.value) |v| noteUse(use_set, def_set, v),
                .jump, .nop => {},
            }
        }
    }

    /// Analyze live ranges for all virtual registers in a function using iterative CFG
    /// liveness dataflow so loop back-edges extend live ranges accurately.
    pub fn analyzeLiveRanges(self: *GraphColoringAllocator, func: *const IR.Function) !std.AutoHashMap(u8, LiveRange) {
        var live_ranges = std.AutoHashMap(u8, LiveRange).init(self.allocator);
        errdefer live_ranges.deinit();

        const num_blocks = func.blocks.items.len;
        const block_starts = try self.allocator.alloc(usize, num_blocks);
        defer self.allocator.free(block_starts);
        const block_ends = try self.allocator.alloc(usize, num_blocks);
        defer self.allocator.free(block_ends);

        var position: usize = 0;
        for (func.blocks.items, 0..) |*block, bi| {
            block_starts[bi] = position + 1;
            for (block.instructions.items) |inst| {
                position += 1;

                // Update live ranges based on instruction
                switch (inst) {
                    .add, .sub, .mul, .div, .and_, .or_, .xor, .shl, .shr => |op| {
                        try self.updateLiveRange(&live_ranges, op.dest, position);
                        try self.updateLiveRange(&live_ranges, op.lhs, position);
                        try self.updateLiveRange(&live_ranges, op.rhs, position);
                    },
                    .load => |op| {
                        try self.updateLiveRange(&live_ranges, op.dest, position);
                        try self.updateLiveRange(&live_ranges, op.addr, position);
                    },
                    .store => |op| {
                        try self.updateLiveRange(&live_ranges, op.addr, position);
                        try self.updateLiveRange(&live_ranges, op.value, position);
                    },
                    .move => |op| {
                        try self.updateLiveRange(&live_ranges, op.dest, position);
                        try self.updateLiveRange(&live_ranges, op.src, position);
                    },
                    .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |op| {
                        try self.updateLiveRange(&live_ranges, op.dest, position);
                        try self.updateLiveRange(&live_ranges, op.lhs, position);
                        try self.updateLiveRange(&live_ranges, op.rhs, position);
                    },
                    .vec_add, .vec_mul => |op| {
                        try self.updateLiveRange(&live_ranges, op.dest, position);
                        try self.updateLiveRange(&live_ranges, op.lhs, position);
                        try self.updateLiveRange(&live_ranges, op.rhs, position);
                    },
                    .vec_load => |op| {
                        try self.updateLiveRange(&live_ranges, op.dest, position);
                        try self.updateLiveRange(&live_ranges, op.addr, position);
                    },
                    .vec_store => |op| {
                        try self.updateLiveRange(&live_ranges, op.addr, position);
                        try self.updateLiveRange(&live_ranges, op.value, position);
                    },
                    .call => |op| {
                        if (op.dest) |d| try self.updateLiveRange(&live_ranges, d, position);
                        for (op.args) |a| try self.updateLiveRange(&live_ranges, a, position);
                    },
                    .branch => |op| try self.updateLiveRange(&live_ranges, op.condition, position),
                    .ret => |op| {
                        if (op.value) |v| try self.updateLiveRange(&live_ranges, v, position);
                    },
                    else => {},
                }
            }
            block_ends[bi] = if (position >= block_starts[bi]) position else block_starts[bi];
        }

        if (num_blocks > 0) {
            const use_sets = try self.allocator.alloc(RegSet, num_blocks);
            defer self.allocator.free(use_sets);
            const def_sets = try self.allocator.alloc(RegSet, num_blocks);
            defer self.allocator.free(def_sets);
            const live_in = try self.allocator.alloc(RegSet, num_blocks);
            defer self.allocator.free(live_in);
            const live_out = try self.allocator.alloc(RegSet, num_blocks);
            defer self.allocator.free(live_out);

            for (func.blocks.items, 0..) |*blk, bi| {
                use_sets[bi] = RegSet.empty;
                def_sets[bi] = RegSet.empty;
                live_in[bi] = RegSet.empty;
                live_out[bi] = RegSet.empty;
                blockUseDef(blk, &use_sets[bi], &def_sets[bi]);
            }

            var changed = true;
            while (changed) {
                changed = false;
                var bi = num_blocks;
                while (bi > 0) {
                    bi -= 1;
                    var new_out = RegSet.empty;
                    for (func.blocks.items[bi].successors.items) |succ| {
                        if (succ < num_blocks) {
                            new_out.setUnion(live_in[succ]);
                        }
                    }
                    // new_in = use[b] U (new_out \ def[b])
                    var new_in = new_out;
                    new_in.setIntersection(def_sets[bi].complement());
                    new_in.setUnion(use_sets[bi]);

                    if (!new_out.eql(live_out[bi]) or !new_in.eql(live_in[bi])) {
                        live_out[bi] = new_out;
                        live_in[bi] = new_in;
                        changed = true;
                    }
                }
            }

            // Extend live ranges across every block where a register is live-in or live-out
            // (ensuring values live across loop back-edges interfere with loop body defs).
            for (0..num_blocks) |bi| {
                if (func.blocks.items[bi].instructions.items.len == 0) continue;
                var live_any = live_in[bi];
                live_any.setUnion(live_out[bi]);
                var it = live_any.iterator(.{});
                while (it.next()) |reg_usize| {
                    const r: u8 = @intCast(reg_usize);
                    try self.updateLiveRange(&live_ranges, .{ .register = r }, block_starts[bi]);
                    try self.updateLiveRange(&live_ranges, .{ .register = r }, block_ends[bi]);
                }
            }
        }

        return live_ranges;
    }

    fn updateLiveRange(
        self: *GraphColoringAllocator,
        live_ranges: *std.AutoHashMap(u8, LiveRange),
        value: IR.Value,
        position: usize,
    ) !void {
        _ = self;
        if (value != .register) return;

        const reg = value.register;
        const entry = try live_ranges.getOrPut(reg);

        if (!entry.found_existing) {
            entry.value_ptr.* = LiveRange{
                .start = position,
                .end = position,
            };
        } else {
            if (position < entry.value_ptr.start) {
                entry.value_ptr.start = position;
            }
            if (position > entry.value_ptr.end) {
                entry.value_ptr.end = position;
            }
        }
    }

    /// Build interference graph from live ranges
    pub fn buildInterferenceGraph(
        self: *GraphColoringAllocator,
        live_ranges: *const std.AutoHashMap(u8, LiveRange),
    ) !InterferenceGraph {
        // Find maximum register number
        var max_reg: usize = 0;
        var it = live_ranges.iterator();
        while (it.next()) |entry| {
            if (entry.key_ptr.* > max_reg) {
                max_reg = entry.key_ptr.*;
            }
        }

        var graph = try InterferenceGraph.init(self.allocator, max_reg + 1);

        // Add edges for overlapping live ranges
        var it1 = live_ranges.iterator();
        while (it1.next()) |entry1| {
            const reg1 = entry1.key_ptr.*;
            const range1 = entry1.value_ptr.*;

            var it2 = live_ranges.iterator();
            while (it2.next()) |entry2| {
                const reg2 = entry2.key_ptr.*;
                if (reg1 >= reg2) continue; // Avoid duplicates

                const range2 = entry2.value_ptr.*;

                // Check if ranges overlap
                if (rangesOverlap(range1, range2)) {
                    graph.addEdge(reg1, reg2);
                }
            }
        }

        return graph;
    }

    fn rangesOverlap(r1: LiveRange, r2: LiveRange) bool {
        return !(r1.end < r2.start or r2.end < r1.start);
    }

    /// Perform graph coloring using Chaitin's algorithm
    pub fn colorGraph(
        self: *GraphColoringAllocator,
        graph: *const InterferenceGraph,
    ) !RegisterAllocation {
        var allocation = RegisterAllocation.init(self.allocator);
        errdefer allocation.deinit();

        // Stack for removal order (u16 to match RegisterAllocation width)
        var stack = std.ArrayList(u16).empty;
        defer stack.deinit(self.allocator);

        // Track which nodes have been removed
        var removed = try self.allocator.alloc(bool, graph.num_registers);
        defer self.allocator.free(removed);
        @memset(removed, false);

        // Maintain residual degrees incrementally (O(N^2) instead of O(N^4) rescans).
        var degrees = try self.allocator.alloc(usize, graph.num_registers);
        defer self.allocator.free(degrees);
        for (0..graph.num_registers) |reg| {
            degrees[reg] = graph.degree(reg);
        }
        var remaining: usize = graph.num_registers;

        // Chaitin/Briggs simplify+spill loop using incremental degree updates.
        while (remaining > 0) {
            var simplified = true;
            while (simplified) {
                simplified = false;
                for (0..graph.num_registers) |reg| {
                    if (removed[reg] or degrees[reg] >= self.num_physical_regs) continue;
                    try stack.append(self.allocator, @intCast(reg));
                    removed[reg] = true;
                    remaining -= 1;
                    for (0..graph.num_registers) |neighbor| {
                        if (!removed[neighbor] and graph.interferes(reg, neighbor)) {
                            degrees[neighbor] -|= 1;
                        }
                    }
                    simplified = true;
                }
            }

            if (remaining == 0) break;

            // Pick a spill candidate: highest residual degree (Chaitin heuristic).
            var spill_candidate: ?u16 = null;
            var spill_degree: usize = 0;
            for (0..graph.num_registers) |reg| {
                if (removed[reg]) continue;
                if (spill_candidate == null or degrees[reg] > spill_degree) {
                    spill_candidate = @intCast(reg);
                    spill_degree = degrees[reg];
                }
            }
            if (spill_candidate) |sc| {
                try stack.append(self.allocator, sc);
                removed[sc] = true;
                remaining -= 1;
                for (0..graph.num_registers) |neighbor| {
                    if (!removed[neighbor] and graph.interferes(sc, neighbor)) {
                        degrees[neighbor] -|= 1;
                    }
                }
            } else break;
        }

        // Coloring: assign colors in reverse order.
        // Use a DynamicBitSet so we are not limited to a fixed number of
        // physical registers.
        while (stack.items.len > 0) {
            const reg = stack.pop() orelse break;

            var used_colors = try std.bit_set.DynamicBitSet.initEmpty(self.allocator, self.num_physical_regs);
            defer used_colors.deinit();

            for (0..graph.num_registers) |neighbor| {
                if (graph.interferes(reg, neighbor)) {
                    if (allocation.assignments.get(@intCast(neighbor))) |color| {
                        used_colors.set(color);
                    }
                }
            }

            // Assign first available color
            var assigned = false;
            for (0..self.num_physical_regs) |color| {
                if (!used_colors.isSet(color)) {
                    try allocation.assignments.put(reg, @intCast(color));
                    assigned = true;
                    break;
                }
            }

            if (!assigned) {
                try allocation.spilled.append(self.allocator, reg);
            }
        }

        return allocation;
    }

    /// Main allocation function
    pub fn allocate(self: *GraphColoringAllocator, func: *const IR.Function) !RegisterAllocation {
        // Step 1: Analyze live ranges
        var live_ranges = try self.analyzeLiveRanges(func);
        defer live_ranges.deinit();

        // Step 2: Build interference graph
        var graph = try self.buildInterferenceGraph(&live_ranges);
        defer graph.deinit();

        // Step 3: Color the graph
        return try self.colorGraph(&graph);
    }
};

/// Live interval for linear-scan register allocation (Poletto & Sarkar).
pub const LinearInterval = struct {
    vreg: u16,
    start: usize,
    end: usize,
};

/// Linear-scan register allocator used by Home's direct native codegen.
///
/// Allocates physical register indices from a fixed target pool (`x64` callee-saved
/// `rbx/r12/r13/r14/r15` by default, or `arm64` `x19..x28`), expiring finished
/// intervals and spilling the active interval with the farthest end point when
/// register pressure exceeds the pool size.
pub const LinearScanAllocator = struct {
    allocator: std.mem.Allocator,
    num_physical_regs: u16,
    arch: GraphColoringAllocator.Architecture,

    const ActiveEntry = struct {
        vreg: u16,
        end: usize,
        phys_reg: u16,
    };

    pub fn init(allocator: std.mem.Allocator, arch: GraphColoringAllocator.Architecture) LinearScanAllocator {
        const pool_size: u16 = switch (arch) {
            .x64 => 5, // callee-saved GPRs: rbx, r12, r13, r14, r15
            .arm64 => 10, // callee-saved GPRs: x19..x28
            .riscv64 => 12, // callee-saved GPRs: s0..s11
        };
        return .{
            .allocator = allocator,
            .num_physical_regs = pool_size,
            .arch = arch,
        };
    }

    pub fn allocate(self: *LinearScanAllocator, intervals_in: []const LinearInterval) !RegisterAllocation {
        var result = RegisterAllocation.init(self.allocator);
        errdefer result.deinit();

        if (intervals_in.len == 0) return result;

        const sorted = try self.allocator.dupe(LinearInterval, intervals_in);
        defer self.allocator.free(sorted);
        std.mem.sort(LinearInterval, sorted, {}, struct {
            fn lessThan(_: void, a: LinearInterval, b: LinearInterval) bool {
                if (a.start != b.start) return a.start < b.start;
                return a.end < b.end;
            }
        }.lessThan);

        var free_regs = std.ArrayList(u16).empty;
        defer free_regs.deinit(self.allocator);
        var r: u16 = self.num_physical_regs;
        while (r > 0) {
            r -= 1;
            try free_regs.append(self.allocator, r);
        }

        var active = std.ArrayList(ActiveEntry).empty;
        defer active.deinit(self.allocator);

        for (sorted) |interval| {
            // Expire all active intervals that ended before `interval.start`.
            var i: usize = 0;
            while (i < active.items.len) {
                if (active.items[i].end <= interval.start) {
                    const freed_reg = active.items[i].phys_reg;
                    _ = active.swapRemove(i);
                    try free_regs.append(self.allocator, freed_reg);
                } else {
                    i += 1;
                }
            }

            if (free_regs.items.len > 0) {
                const phys = free_regs.pop().?;
                try result.assignments.put(interval.vreg, phys);
                try active.append(self.allocator, .{
                    .vreg = interval.vreg,
                    .end = interval.end,
                    .phys_reg = phys,
                });
            } else {
                // Spill heuristic: spill whichever of `interval` or the longest-lived
                // active interval ends farthest in the future.
                var farthest_idx: usize = 0;
                for (active.items, 0..) |entry, idx| {
                    if (entry.end > active.items[farthest_idx].end) {
                        farthest_idx = idx;
                    }
                }
                if (active.items.len > 0 and active.items[farthest_idx].end > interval.end) {
                    const victim = active.items[farthest_idx];
                    _ = result.assignments.remove(victim.vreg);
                    try result.spilled.append(self.allocator, victim.vreg);
                    try result.assignments.put(interval.vreg, victim.phys_reg);
                    active.items[farthest_idx] = .{
                        .vreg = interval.vreg,
                        .end = interval.end,
                        .phys_reg = victim.phys_reg,
                    };
                } else {
                    try result.spilled.append(self.allocator, interval.vreg);
                }
            }
        }

        return result;
    }
};

// Tests
test "linear scan allocator reuses expired registers and spills farthest interval" {
    const testing = std.testing;
    var ls = LinearScanAllocator.init(testing.allocator, .x64);

    // 6 overlapping intervals (exceeds 5 callee-saved x64 regs -> 1 spill),
    // plus a 7th interval after interval 0 expires (reuses freed reg, no extra spill).
    const intervals = [_]LinearInterval{
        .{ .vreg = 0, .start = 0, .end = 4 },
        .{ .vreg = 1, .start = 1, .end = 10 },
        .{ .vreg = 2, .start = 1, .end = 12 },
        .{ .vreg = 3, .start = 1, .end = 15 },
        .{ .vreg = 4, .start = 2, .end = 20 },
        .{ .vreg = 5, .start = 2, .end = 8 }, // displaces vreg 4 (end=20)
        .{ .vreg = 6, .start = 5, .end = 9 }, // reuses vreg 0's freed register
    };

    var alloc = try ls.allocate(&intervals);
    defer alloc.deinit();

    try testing.expectEqual(@as(usize, 1), alloc.spilled.items.len);
    try testing.expect(alloc.isSpilled(4));
    try testing.expect(alloc.getPhysicalRegister(5) != null);
    try testing.expect(alloc.getPhysicalRegister(6) != null);
    try testing.expectEqual(alloc.getPhysicalRegister(0).?, alloc.getPhysicalRegister(6).?);
}

test "live range analysis" {
    const testing = std.testing;

    var func = IR.Function.init(testing.allocator, "test");
    defer func.deinit(testing.allocator);

    var block = IR.BasicBlock.init(testing.allocator, 0);

    // r0 = r1 + r2
    try block.instructions.append(testing.allocator, .{ .add = .{
        .dest = .{ .register = 0 },
        .lhs = .{ .register = 1 },
        .rhs = .{ .register = 2 },
    } });

    // r3 = r0 + r1
    try block.instructions.append(testing.allocator, .{ .add = .{
        .dest = .{ .register = 3 },
        .lhs = .{ .register = 0 },
        .rhs = .{ .register = 1 },
    } });

    try func.blocks.append(testing.allocator, block);

    var allocator = GraphColoringAllocator.init(testing.allocator, .x64);
    var live_ranges = try allocator.analyzeLiveRanges(&func);
    defer live_ranges.deinit();

    try testing.expect(live_ranges.count() == 4); // r0, r1, r2, r3
}

test "interference graph" {
    const testing = std.testing;

    var graph = try InterferenceGraph.init(testing.allocator, 4);
    defer graph.deinit();

    graph.addEdge(0, 1);
    graph.addEdge(1, 2);
    graph.addEdge(2, 3);

    try testing.expect(graph.interferes(0, 1));
    try testing.expect(graph.interferes(1, 0));
    try testing.expect(!graph.interferes(0, 2));
    try testing.expect(graph.degree(1) == 2);
    try testing.expect(graph.degree(0) == 1);
}

test "graph coloring" {
    const testing = std.testing;

    var func = IR.Function.init(testing.allocator, "test");
    defer func.deinit(testing.allocator);

    var block = IR.BasicBlock.init(testing.allocator, 0);

    // Create a simple program with register conflicts
    // r0 = r1 + r2
    try block.instructions.append(testing.allocator, .{ .add = .{
        .dest = .{ .register = 0 },
        .lhs = .{ .register = 1 },
        .rhs = .{ .register = 2 },
    } });

    try func.blocks.append(testing.allocator, block);

    var allocator = GraphColoringAllocator.init(testing.allocator, .x64);
    var allocation = try allocator.allocate(&func);
    defer allocation.deinit();

    // Verify that registers were allocated
    try testing.expect(allocation.assignments.count() >= 1);
}
