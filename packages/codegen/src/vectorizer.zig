// SIMD Auto-Vectorization
// Converts scalar operations to vector operations

const std = @import("std");
const IR = @import("optimizer.zig").IR;
const LoopAnalysis = @import("loop_optimizer.zig").LoopAnalysis;

/// SIMD width configuration
pub const SIMDWidth = enum(u8) {
    x128 = 16, // SSE, NEON 128-bit
    x256 = 32, // AVX2 256-bit
    x512 = 64, // AVX-512 512-bit

    pub fn getWidth(self: SIMDWidth) u8 {
        return @intFromEnum(self);
    }
};

/// Target SIMD instruction set
pub const SIMDTarget = enum {
    sse,
    sse2,
    avx,
    avx2,
    avx512,
    neon, // ARM NEON
    sve, // ARM SVE (scalable vector extension)
    rvv, // RISC-V Vector extension
};

/// Vectorization opportunity
pub const VectorizationOpportunity = struct {
    /// Basic block containing the opportunity
    block_idx: usize,
    /// Start instruction index
    start_idx: usize,
    /// Number of instructions to vectorize
    count: usize,
    /// Vector width to use
    width: SIMDWidth,
    /// Estimated speedup
    speedup: f32,
};

/// Auto-vectorizer
pub const Vectorizer = struct {
    allocator: std.mem.Allocator,
    target: SIMDTarget,
    /// Minimum loop trip count for vectorization
    min_trip_count: usize,
    /// Enable SLP (Superword-Level Parallelism) vectorization
    enable_slp: bool,

    pub fn init(allocator: std.mem.Allocator, target: SIMDTarget) Vectorizer {
        return .{
            .allocator = allocator,
            .target = target,
            .min_trip_count = 4,
            .enable_slp = true,
        };
    }

    /// Get supported SIMD width for target
    pub fn getSIMDWidth(self: *Vectorizer) SIMDWidth {
        return switch (self.target) {
            .sse, .sse2, .neon => .x128,
            .avx, .avx2 => .x256,
            .avx512 => .x512,
            .sve, .rvv => .x128, // Conservative default
        };
    }

    /// Check if operation is vectorizable
    pub fn isVectorizable(self: *Vectorizer, inst: IR.Instruction) bool {
        _ = self;

        return switch (inst) {
            .add, .sub, .mul => |op| {
                // Can vectorize if both operands are registers or one is a constant
                return (op.lhs == .register or op.lhs == .constant) and
                    (op.rhs == .register or op.rhs == .constant);
            },
            .load, .store => true,
            else => false,
        };
    }

    /// Analyze loops for vectorization opportunities
    pub fn analyzeLoops(self: *Vectorizer, func: *const IR.Function) !std.ArrayList(VectorizationOpportunity) {
        var opportunities = std.ArrayList(VectorizationOpportunity).empty;
        errdefer opportunities.deinit(self.allocator);

        var loop_analysis = LoopAnalysis.init(self.allocator);
        defer loop_analysis.deinit();

        try loop_analysis.analyzeLoops(func);

        for (loop_analysis.loops.items) |*loop| {
            // Check if loop is vectorizable
            if (loop.trip_count) |trip_count| {
                if (trip_count < self.min_trip_count) continue;

                // Analyze loop body for vectorizable patterns
                for (loop.blocks.items) |block_idx| {
                    if (block_idx >= func.blocks.items.len) continue;

                    const block = &func.blocks.items[block_idx];
                    const opp = try self.analyzeBlock(block, block_idx);

                    if (opp) |opportunity| {
                        try opportunities.append(self.allocator, opportunity);
                    }
                }
            }
        }

        return opportunities;
    }

    fn analyzeBlock(
        self: *Vectorizer,
        block: *const IR.BasicBlock,
        block_idx: usize,
    ) !?VectorizationOpportunity {
        // Count consecutive vectorizable instructions
        var start_idx: ?usize = null;
        var count: usize = 0;
        var max_count: usize = 0;
        var max_start: usize = 0;

        for (block.instructions.items, 0..) |inst, idx| {
            if (self.isVectorizable(inst)) {
                if (start_idx == null) {
                    start_idx = idx;
                    count = 1;
                } else {
                    count += 1;
                }

                if (count > max_count) {
                    max_count = count;
                    max_start = start_idx.?;
                }
            } else {
                start_idx = null;
                count = 0;
            }
        }

        // Need at least 4 consecutive vectorizable instructions
        if (max_count >= 4) {
            const width = self.getSIMDWidth();
            const speedup = @as(f32, @floatFromInt(@intFromEnum(width))) / 16.0;

            return VectorizationOpportunity{
                .block_idx = block_idx,
                .start_idx = max_start,
                .count = max_count,
                .width = width,
                .speedup = speedup,
            };
        }

        return null;
    }

    fn instUsesValue(inst: IR.Instruction, val: IR.Value) bool {
        return switch (inst) {
            .add, .sub, .mul, .div, .and_, .or_, .xor, .shl, .shr, .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |op| op.lhs.eql(val) or op.rhs.eql(val),
            .vec_add, .vec_mul => |op| op.lhs.eql(val) or op.rhs.eql(val),
            .load => |op| op.addr.eql(val),
            .vec_load => |op| op.addr.eql(val),
            .store => |op| op.addr.eql(val) or op.value.eql(val),
            .vec_store => |op| op.addr.eql(val) or op.value.eql(val),
            .move => |op| op.src.eql(val),
            .branch => |op| op.condition.eql(val),
            .ret => |op| if (op.value) |v| v.eql(val) else false,
            .call => |op| blk: {
                for (op.args) |a| if (a.eql(val)) break :blk true;
                break :blk false;
            },
            .jump, .nop => false,
        };
    }

    fn instDefinesValue(inst: IR.Instruction, val: IR.Value) bool {
        return switch (inst) {
            .add, .sub, .mul, .div, .and_, .or_, .xor, .shl, .shr, .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |op| op.dest.eql(val),
            .vec_add, .vec_mul => |op| op.dest.eql(val),
            .load => |op| op.dest.eql(val),
            .vec_load => |op| op.dest.eql(val),
            .move => |op| op.dest.eql(val),
            .call => |op| if (op.dest) |d| d.eql(val) else false,
            else => false,
        };
    }

    /// Vectorize a sequence of scalar operations only when memory offsets are zero
    /// and no intra-window RAW/WAR/WAW dependence exists.
    pub fn vectorizeInstructions(
        _: *Vectorizer,
        block: *IR.BasicBlock,
        start_idx: usize,
        count: usize,
        width: SIMDWidth,
    ) !bool {
        if (count == 0 or start_idx + count > block.instructions.items.len) return false;

        // Validate zero memory offsets and no intra-window dependencies before transforming.
        const window = block.instructions.items[start_idx .. start_idx + count];
        for (window, 0..) |inst, wi| {
            switch (inst) {
                .load => |op| if (op.offset != 0) return false,
                .store => |op| if (op.offset != 0) return false,
                .add, .mul => {},
                else => return false,
            }
            const dest_opt: ?IR.Value = switch (inst) {
                .add => |op| op.dest,
                .mul => |op| op.dest,
                .load => |op| op.dest,
                .store => null,
                else => null,
            };
            if (dest_opt) |d| {
                for (window[wi + 1 ..]) |later| {
                    if (instUsesValue(later, d) or instDefinesValue(later, d)) return false;
                }
            }
        }

        const vec_width = width.getWidth();
        var changed = false;

        // Replace scalar operations with vector operations
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const idx = start_idx + i;
            if (idx >= block.instructions.items.len) break;

            const inst = block.instructions.items[idx];

            const vec_inst = switch (inst) {
                .add => |op| IR.Instruction{ .vec_add = .{
                    .dest = op.dest,
                    .lhs = op.lhs,
                    .rhs = op.rhs,
                    .width = vec_width,
                } },
                .mul => |op| IR.Instruction{ .vec_mul = .{
                    .dest = op.dest,
                    .lhs = op.lhs,
                    .rhs = op.rhs,
                    .width = vec_width,
                } },
                .load => |op| IR.Instruction{ .vec_load = .{
                    .dest = op.dest,
                    .addr = op.addr,
                    .width = vec_width,
                } },
                .store => |op| IR.Instruction{ .vec_store = .{
                    .addr = op.addr,
                    .value = op.value,
                    .width = vec_width,
                } },
                else => continue,
            };

            block.instructions.items[idx] = vec_inst;
            changed = true;
        }

        return changed;
    }

    /// SLP (Superword-Level Parallelism) vectorization
    /// Vectorizes independent scalar operations that operate on adjacent memory
    pub fn vectorizeSLP(self: *Vectorizer, block: *IR.BasicBlock) !bool {
        if (!self.enable_slp) return false;

        var changed = false;

        var consecutive_loads = std.ArrayList(usize).empty;
        defer consecutive_loads.deinit(self.allocator);

        var i: usize = 0;
        while (i < block.instructions.items.len) {
            if (block.instructions.items[i] == .load) {
                try consecutive_loads.append(self.allocator, i);

                // Only coalesce 4 consecutive loads into 1 vector load when:
                // 1) first_load.offset == 0 (IR vec_load has no displacement field),
                // 2) destinations are distinct & addresses don't depend on earlier destinations,
                // 3) addresses are strictly contiguous (stride 4 or 8 bytes), and
                // 4) folded scalar load destinations (lanes 1..3) have no live scalar uses afterwards.
                if (consecutive_loads.items.len == 4) {
                    const base_idx = consecutive_loads.items[0];
                    const first_load = block.instructions.items[base_idx].load;
                    var can_vectorize = first_load.offset == 0;
                    var stride: ?i64 = null;
                    if (can_vectorize) {
                        for (0..4) |k| {
                            const lk = block.instructions.items[base_idx + k].load;
                            if (k > 0) {
                                const prev = block.instructions.items[base_idx + k - 1].load;
                                if (!lk.addr.eql(prev.addr)) {
                                    can_vectorize = false;
                                    break;
                                }
                                const diff = lk.offset - prev.offset;
                                if (diff != 4 and diff != 8) {
                                    can_vectorize = false;
                                    break;
                                }
                                if (stride) |st| {
                                    if (st != diff) {
                                        can_vectorize = false;
                                        break;
                                    }
                                } else stride = diff;
                            }
                            for (0..k) |j| {
                                const lj = block.instructions.items[base_idx + j].load;
                                if (lj.dest.eql(lk.dest) or lj.dest.eql(lk.addr)) {
                                    can_vectorize = false;
                                    break;
                                }
                            }
                            if (!can_vectorize) break;
                        }
                    }
                    // Verify lanes 1..3 are not read as scalar registers by subsequent instructions.
                    if (can_vectorize) {
                        for (1..4) |lane| {
                            const lane_dest = block.instructions.items[base_idx + lane].load.dest;
                            for (block.instructions.items[base_idx + 4 ..]) |after_inst| {
                                if (instUsesValue(after_inst, lane_dest)) {
                                    can_vectorize = false;
                                    break;
                                }
                                if (instDefinesValue(after_inst, lane_dest)) break;
                            }
                            if (!can_vectorize) break;
                        }
                    }
                    if (can_vectorize) {
                        block.instructions.items[base_idx] = .{ .vec_load = .{
                            .dest = first_load.dest,
                            .addr = first_load.addr,
                            .width = 4,
                        } };
                        _ = block.instructions.orderedRemove(base_idx + 3);
                        _ = block.instructions.orderedRemove(base_idx + 2);
                        _ = block.instructions.orderedRemove(base_idx + 1);
                        consecutive_loads.clearRetainingCapacity();
                        changed = true;
                        i = base_idx + 1;
                        continue;
                    }
                    consecutive_loads.clearRetainingCapacity();
                }
            } else {
                consecutive_loads.clearRetainingCapacity();
            }
            i += 1;
        }

        return changed;
    }

    /// Main vectorization optimization
    pub fn optimize(self: *Vectorizer, func: *IR.Function) !bool {
        var changed = false;

        // Loop vectorization
        var opportunities = try self.analyzeLoops(func);
        defer opportunities.deinit(self.allocator);

        for (opportunities.items) |opp| {
            if (opp.block_idx >= func.blocks.items.len) continue;

            const block = &func.blocks.items[opp.block_idx];
            const vectorized = try self.vectorizeInstructions(
                block,
                opp.start_idx,
                opp.count,
                opp.width,
            );

            if (vectorized) changed = true;
        }

        // SLP vectorization for straight-line code
        for (func.blocks.items) |*block| {
            const slp_changed = try self.vectorizeSLP(block);
            if (slp_changed) changed = true;
        }

        return changed;
    }
};

// Tests
test "SIMD width selection" {
    const testing = std.testing;

    var vec_sse = Vectorizer.init(testing.allocator, .sse2);
    try testing.expect(vec_sse.getSIMDWidth() == .x128);

    var vec_avx = Vectorizer.init(testing.allocator, .avx2);
    try testing.expect(vec_avx.getSIMDWidth() == .x256);

    var vec_avx512 = Vectorizer.init(testing.allocator, .avx512);
    try testing.expect(vec_avx512.getSIMDWidth() == .x512);
}

test "vectorizable operation detection" {
    const testing = std.testing;

    var vectorizer = Vectorizer.init(testing.allocator, .avx2);

    const add_inst = IR.Instruction{ .add = .{
        .dest = .{ .register = 0 },
        .lhs = .{ .register = 1 },
        .rhs = .{ .register = 2 },
    } };

    try testing.expect(vectorizer.isVectorizable(add_inst));

    const nop_inst = IR.Instruction{ .nop = {} };
    try testing.expect(!vectorizer.isVectorizable(nop_inst));
}

test "instruction vectorization" {
    const testing = std.testing;

    var block = IR.BasicBlock.init(testing.allocator, 0);
    defer block.deinit(testing.allocator);

    // Create 4 independent scalar add instructions (distinct destinations, no RAW/WAW hazard)
    for (0..4) |k| {
        try block.instructions.append(testing.allocator, .{ .add = .{
            .dest = .{ .register = @intCast(k + 3) },
            .lhs = .{ .register = 1 },
            .rhs = .{ .register = 2 },
        } });
    }

    var vectorizer = Vectorizer.init(testing.allocator, .avx2);

    const changed = try vectorizer.vectorizeInstructions(&block, 0, 4, .x256);
    try testing.expect(changed);

    // First instruction should now be vec_add
    try testing.expect(block.instructions.items[0] == .vec_add);

    // WAW hazard (same dest across window) must not be vectorized
    var hazard_block = IR.BasicBlock.init(testing.allocator, 1);
    defer hazard_block.deinit(testing.allocator);
    for (0..4) |_| {
        try hazard_block.instructions.append(testing.allocator, .{ .add = .{
            .dest = .{ .register = 0 },
            .lhs = .{ .register = 1 },
            .rhs = .{ .register = 2 },
        } });
    }
    try testing.expect(!try vectorizer.vectorizeInstructions(&hazard_block, 0, 4, .x256));
}

test "SLP vectorization" {
    const testing = std.testing;

    var block = IR.BasicBlock.init(testing.allocator, 0);
    defer block.deinit(testing.allocator);

    // Create 4 contiguous independent loads from base r4 at offsets 0, 4, 8, 12.
    for (0..4) |k| {
        try block.instructions.append(testing.allocator, .{ .load = .{
            .dest = .{ .register = @intCast(k) },
            .addr = .{ .register = 4 },
            .offset = @intCast(k * 4),
        } });
    }

    var vectorizer = Vectorizer.init(testing.allocator, .avx2);
    const changed = try vectorizer.vectorizeSLP(&block);

    try testing.expect(changed);
    try testing.expectEqual(@as(usize, 1), block.instructions.items.len);
    try testing.expect(block.instructions.items[0] == .vec_load);
}
