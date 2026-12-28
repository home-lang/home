// Function Inlining with Heuristics
// Implements cost-based inlining decisions

const std = @import("std");
const IR = @import("optimizer.zig").IR;

/// Inlining heuristics and thresholds
pub const InliningHeuristics = struct {
    /// Maximum function size to inline (in instructions)
    max_inline_size: usize,
    /// Minimum call site benefit to inline
    min_inline_benefit: i32,
    /// Maximum depth for recursive inlining
    max_inline_depth: usize,
    /// Always inline functions below this size
    always_inline_threshold: usize,
    /// Never inline functions above this size
    never_inline_threshold: usize,

    pub fn default() InliningHeuristics {
        return .{
            .max_inline_size = 50,
            .min_inline_benefit = 10,
            .max_inline_depth = 3,
            .always_inline_threshold = 5,
            .never_inline_threshold = 200,
        };
    }

    pub fn aggressive() InliningHeuristics {
        return .{
            .max_inline_size = 100,
            .min_inline_benefit = 5,
            .max_inline_depth = 5,
            .always_inline_threshold = 10,
            .never_inline_threshold = 500,
        };
    }

    pub fn conservative() InliningHeuristics {
        return .{
            .max_inline_size = 20,
            .min_inline_benefit = 20,
            .max_inline_depth = 2,
            .always_inline_threshold = 3,
            .never_inline_threshold = 100,
        };
    }
};

/// Cost-benefit analysis for inlining
pub const InliningCost = struct {
    /// Cost of calling the function (call overhead)
    call_cost: i32,
    /// Cost of inlining the function (code size increase)
    inline_cost: i32,
    /// Benefit from inlining (optimization opportunities)
    inline_benefit: i32,

    pub fn netBenefit(self: InliningCost) i32 {
        return self.inline_benefit - self.inline_cost + self.call_cost;
    }
};

/// Function inlining optimizer
pub const FunctionInliner = struct {
    allocator: std.mem.Allocator,
    heuristics: InliningHeuristics,
    /// Track inlining depth to prevent excessive recursion
    inline_depth: std.AutoHashMap(usize, usize),

    pub fn init(allocator: std.mem.Allocator, heuristics: InliningHeuristics) FunctionInliner {
        return .{
            .allocator = allocator,
            .heuristics = heuristics,
            .inline_depth = std.AutoHashMap(usize, usize).init(allocator),
        };
    }

    pub fn deinit(self: *FunctionInliner) void {
        self.inline_depth.deinit();
    }

    /// Calculate the size of a function in instructions
    pub fn calculateFunctionSize(self: *FunctionInliner, func: *const IR.Function) usize {
        _ = self;
        var size: usize = 0;
        for (func.blocks.items) |*block| {
            size += block.instructions.items.len;
        }
        return size;
    }

    /// Estimate the cost/benefit of inlining a function
    pub fn analyzeCost(
        self: *FunctionInliner,
        callee: *const IR.Function,
        call_site_block: *const IR.BasicBlock,
    ) InliningCost {
        const func_size = self.calculateFunctionSize(callee);

        // Call cost: overhead of function call (prologue, epilogue, parameter passing)
        const call_cost: i32 = 10;

        // Inline cost: code size increase.
        // Clamp to i32 range to prevent overflow for very large functions.
        const inline_cost: i32 = if (func_size > std.math.maxInt(i32) / 2)
            std.math.maxInt(i32)
        else
            @intCast(func_size * 2);

        // Inline benefit: optimization opportunities
        var inline_benefit: i32 = 0;

        // Benefit from eliminating call overhead
        inline_benefit += call_cost;

        // Benefit from constant propagation opportunities
        // Check if call site has constant arguments
        for (call_site_block.instructions.items) |inst| {
            if (inst == .call) {
                const call_op = inst.call;
                for (call_op.args) |arg| {
                    if (arg == .constant) {
                        inline_benefit += 5; // Constants enable more optimizations
                    }
                }
            }
        }

        // Benefit from reduced register pressure (small functions)
        if (func_size < 10) {
            inline_benefit += 5;
        }

        // Benefit if function is called in a loop (hot path)
        if (self.isInHotPath(call_site_block)) {
            inline_benefit += 15;
        }

        return .{
            .call_cost = call_cost,
            .inline_cost = inline_cost,
            .inline_benefit = inline_benefit,
        };
    }

    fn isInHotPath(self: *FunctionInliner, block: *const IR.BasicBlock) bool {
        _ = self;
        // Simple heuristic: if block has predecessors that include itself, it's in a loop
        for (block.predecessors.items) |pred| {
            if (pred == block.id) return true;
        }
        return false;
    }

    /// Decide whether to inline a function call
    pub fn shouldInline(
        self: *FunctionInliner,
        callee: *const IR.Function,
        call_site_block: *const IR.BasicBlock,
        call_depth: usize,
    ) bool {
        const func_size = self.calculateFunctionSize(callee);

        // Always inline very small functions
        if (func_size <= self.heuristics.always_inline_threshold) {
            return true;
        }

        // Never inline very large functions
        if (func_size >= self.heuristics.never_inline_threshold) {
            return false;
        }

        // Check inlining depth
        if (call_depth >= self.heuristics.max_inline_depth) {
            return false;
        }

        // Cost-benefit analysis
        const cost = self.analyzeCost(callee, call_site_block);
        const net_benefit = cost.netBenefit();

        return net_benefit >= self.heuristics.min_inline_benefit;
    }

    fn maxRegisterInFunc(func: *const IR.Function) ?u8 {
        var max_reg: ?u8 = null;
        const note = struct {
            fn f(m: *?u8, v: IR.Value) void {
                if (v == .register) {
                    m.* = if (m.*) |cur| @max(cur, v.register) else v.register;
                }
            }
        }.f;
        for (func.blocks.items) |*blk| {
            for (blk.instructions.items) |inst| {
                switch (inst) {
                    .add, .sub, .mul, .div, .and_, .or_, .xor, .shl, .shr, .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |op| {
                        note(&max_reg, op.dest);
                        note(&max_reg, op.lhs);
                        note(&max_reg, op.rhs);
                    },
                    .vec_add, .vec_mul => |op| {
                        note(&max_reg, op.dest);
                        note(&max_reg, op.lhs);
                        note(&max_reg, op.rhs);
                    },
                    .load => |op| {
                        note(&max_reg, op.dest);
                        note(&max_reg, op.addr);
                    },
                    .vec_load => |op| {
                        note(&max_reg, op.dest);
                        note(&max_reg, op.addr);
                    },
                    .store => |op| {
                        note(&max_reg, op.addr);
                        note(&max_reg, op.value);
                    },
                    .vec_store => |op| {
                        note(&max_reg, op.addr);
                        note(&max_reg, op.value);
                    },
                    .move => |op| {
                        note(&max_reg, op.dest);
                        note(&max_reg, op.src);
                    },
                    .branch => |op| note(&max_reg, op.condition),
                    .ret => |op| if (op.value) |v| note(&max_reg, v),
                    .call => |op| {
                        if (op.dest) |d| note(&max_reg, d);
                        for (op.args) |a| note(&max_reg, a);
                    },
                    .jump, .nop => {},
                }
            }
        }
        return max_reg;
    }

    fn remapValue(v: IR.Value, reg_offset: u8) IR.Value {
        return switch (v) {
            .register => |r| .{ .register = r + reg_offset },
            else => v,
        };
    }

    /// Inline a function call at a specific call site, remapping callee vregs & block IDs
    /// and rewriting callee `.ret` instructions into moves + jumps to a continuation block.
    pub fn inlineCall(
        self: *FunctionInliner,
        caller: *IR.Function,
        callee: *const IR.Function,
        call_block_idx: usize,
        call_inst_idx: usize,
    ) !bool {
        if (call_block_idx >= caller.blocks.items.len) return false;
        if (callee.blocks.items.len == 0) return false;

        const call_inst = caller.blocks.items[call_block_idx].instructions.items[call_inst_idx];
        if (call_inst != .call) return false;

        // Compute non-overlapping register offset for callee virtual registers.
        const caller_max: usize = if (maxRegisterInFunc(caller)) |m| @as(usize, m) + 1 else 0;
        const callee_max: usize = if (maxRegisterInFunc(callee)) |m| @as(usize, m) else 0;
        if (caller_max + callee_max > 255) return false;
        if (caller_max + call_inst.call.args.len > 255) return false;
        const reg_offset: u8 = @intCast(caller_max);

        // If reg_offset != 0 and callee contains a nested `.call` passing register args,
        // decline to inline because `IR.Instruction.call.args` is a non-owned const slice.
        if (reg_offset != 0) {
            for (callee.blocks.items) |*cb| {
                for (cb.instructions.items) |inst| {
                    if (inst == .call) {
                        for (inst.call.args) |a| {
                            if (a == .register) return false;
                        }
                    }
                }
            }
        }

        // Single-block callee without internal jumps can be spliced directly in place.
        if (callee.blocks.items.len == 1) {
            const cb = &callee.blocks.items[0];
            for (cb.instructions.items, 0..) |inst, idx| {
                if (inst == .jump or inst == .branch) return false;
                if (inst == .ret and idx + 1 != cb.instructions.items.len) return false;
            }

            var call_block = &caller.blocks.items[call_block_idx];
            _ = call_block.instructions.orderedRemove(call_inst_idx);

            var insert_at = call_inst_idx;
            // Bind call arguments into callee parameter registers `0..args.len` remapped by `reg_offset`.
            for (call_inst.call.args, 0..) |arg, arg_i| {
                if (caller_max + arg_i > 255) return false;
                try call_block.instructions.insert(self.allocator, insert_at, .{ .move = .{
                    .dest = .{ .register = reg_offset + @as(u8, @intCast(arg_i)) },
                    .src = arg,
                } });
                insert_at += 1;
            }

            for (cb.instructions.items) |inst| {
                if (inst == .ret) {
                    if (call_inst.call.dest) |dest| {
                        if (inst.ret.value) |rv| {
                            try call_block.instructions.insert(self.allocator, insert_at, .{ .move = .{
                                .dest = dest,
                                .src = remapValue(rv, reg_offset),
                            } });
                            insert_at += 1;
                        }
                    }
                    continue;
                }
                const cloned_inst = try self.cloneInstruction(inst, reg_offset, 0);
                try call_block.instructions.insert(self.allocator, insert_at, cloned_inst);
                insert_at += 1;
            }
            return true;
        }

        // Multi-block callee: split `call_block` at `call_inst_idx` into a continuation block,
        // append remapped callee blocks, and rewrite every callee `.ret` into move + jump to continuation.
        const callee_base_block = caller.blocks.items.len;
        const cont_block_id = callee_base_block + callee.blocks.items.len;

        var cont_block = IR.BasicBlock.init(self.allocator, cont_block_id);
        errdefer cont_block.deinit(self.allocator);
        {
            var call_block = &caller.blocks.items[call_block_idx];
            const tail = call_block.instructions.items[call_inst_idx + 1 ..];
            try cont_block.instructions.appendSlice(self.allocator, tail);
            for (call_block.successors.items) |succ| {
                try cont_block.successors.append(self.allocator, succ);
            }
            call_block.instructions.items.len = call_inst_idx;
            call_block.successors.clearRetainingCapacity();
            try call_block.successors.append(self.allocator, callee_base_block);

            for (call_inst.call.args, 0..) |arg, arg_i| {
                try call_block.instructions.append(self.allocator, .{ .move = .{
                    .dest = .{ .register = reg_offset + @as(u8, @intCast(arg_i)) },
                    .src = arg,
                } });
            }
            try call_block.instructions.append(self.allocator, .{ .jump = .{ .target = callee_base_block } });
        }

        for (callee.blocks.items, 0..) |*cb, bi| {
            var new_blk = IR.BasicBlock.init(self.allocator, callee_base_block + bi);
            errdefer new_blk.deinit(self.allocator);
            for (cb.instructions.items) |inst| {
                if (inst == .ret) {
                    if (call_inst.call.dest) |dest| {
                        if (inst.ret.value) |rv| {
                            try new_blk.instructions.append(self.allocator, .{ .move = .{
                                .dest = dest,
                                .src = remapValue(rv, reg_offset),
                            } });
                        }
                    }
                    try new_blk.instructions.append(self.allocator, .{ .jump = .{ .target = cont_block_id } });
                    try new_blk.successors.append(self.allocator, cont_block_id);
                } else {
                    const cloned_inst = try self.cloneInstruction(inst, reg_offset, callee_base_block);
                    try new_blk.instructions.append(self.allocator, cloned_inst);
                }
            }
            for (cb.successors.items) |succ| {
                try new_blk.successors.append(self.allocator, callee_base_block + succ);
            }
            try caller.blocks.append(self.allocator, new_blk);
        }

        try caller.blocks.append(self.allocator, cont_block);
        return true;
    }

    fn cloneInstruction(self: *FunctionInliner, inst: IR.Instruction, reg_offset: u8, block_offset: usize) !IR.Instruction {
        _ = self;
        return switch (inst) {
            .add => |op| .{ .add = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .sub => |op| .{ .sub = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .mul => |op| .{ .mul = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .div => |op| .{ .div = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .and_ => |op| .{ .and_ = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .or_ => |op| .{ .or_ = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .xor => |op| .{ .xor = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .shl => |op| .{ .shl = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .shr => |op| .{ .shr = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .cmp_eq => |op| .{ .cmp_eq = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .cmp_ne => |op| .{ .cmp_ne = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .cmp_lt => |op| .{ .cmp_lt = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .cmp_le => |op| .{ .cmp_le = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .cmp_gt => |op| .{ .cmp_gt = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .cmp_ge => |op| .{ .cmp_ge = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .is_unsigned = op.is_unsigned } },
            .load => |op| .{ .load = .{ .dest = remapValue(op.dest, reg_offset), .addr = remapValue(op.addr, reg_offset), .offset = op.offset } },
            .store => |op| .{ .store = .{ .addr = remapValue(op.addr, reg_offset), .offset = op.offset, .value = remapValue(op.value, reg_offset) } },
            .move => |op| .{ .move = .{ .dest = remapValue(op.dest, reg_offset), .src = remapValue(op.src, reg_offset) } },
            .vec_add => |op| .{ .vec_add = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .width = op.width } },
            .vec_mul => |op| .{ .vec_mul = .{ .dest = remapValue(op.dest, reg_offset), .lhs = remapValue(op.lhs, reg_offset), .rhs = remapValue(op.rhs, reg_offset), .width = op.width } },
            .vec_load => |op| .{ .vec_load = .{ .dest = remapValue(op.dest, reg_offset), .addr = remapValue(op.addr, reg_offset), .width = op.width } },
            .vec_store => |op| .{ .vec_store = .{ .addr = remapValue(op.addr, reg_offset), .value = remapValue(op.value, reg_offset), .width = op.width } },
            .jump => |op| .{ .jump = .{ .target = op.target + block_offset } },
            .branch => |op| .{ .branch = .{ .condition = remapValue(op.condition, reg_offset), .true_target = op.true_target + block_offset, .false_target = op.false_target + block_offset } },
            .call => |op| .{ .call = .{ .func = op.func, .args = op.args, .dest = if (op.dest) |d| remapValue(d, reg_offset) else null } },
            .ret => |op| .{ .ret = .{ .value = if (op.value) |v| remapValue(v, reg_offset) else null } },
            .nop => .nop,
        };
    }

    /// Perform inlining optimization on entire function using a callee lookup table.
    /// Never fabricates dummy callees or claims `changed = true` without transforming IR.
    pub fn optimizeWithCallees(
        self: *FunctionInliner,
        func: *IR.Function,
        callees: ?*const std.StringHashMap(*const IR.Function),
    ) !bool {
        const table = callees orelse return false;
        var changed = false;

        var block_idx: usize = 0;
        while (block_idx < func.blocks.items.len) : (block_idx += 1) {
            var inst_idx: usize = 0;
            while (inst_idx < func.blocks.items[block_idx].instructions.items.len) {
                const inst = func.blocks.items[block_idx].instructions.items[inst_idx];
                if (inst == .call) {
                    const call_depth = self.inline_depth.get(block_idx) orelse 0;
                    if (table.get(inst.call.func)) |callee| {
                        if (callee != func and self.shouldInline(callee, &func.blocks.items[block_idx], call_depth)) {
                            if (try self.inlineCall(func, callee, block_idx, inst_idx)) {
                                try self.inline_depth.put(block_idx, call_depth + 1);
                                changed = true;
                                continue;
                            }
                        }
                    }
                }
                inst_idx += 1;
            }
        }

        return changed;
    }

    /// Perform inlining optimization on entire function (no-op without a module callee table).
    pub fn optimize(self: *FunctionInliner, func: *IR.Function) !bool {
        return self.optimizeWithCallees(func, null);
    }
};

// Tests
test "inlining heuristics" {
    const testing = std.testing;

    const default_h = InliningHeuristics.default();
    const aggressive_h = InliningHeuristics.aggressive();
    const conservative_h = InliningHeuristics.conservative();

    try testing.expect(aggressive_h.max_inline_size > default_h.max_inline_size);
    try testing.expect(conservative_h.max_inline_size < default_h.max_inline_size);
}

test "function size calculation" {
    const testing = std.testing;

    var func = IR.Function.init(testing.allocator, "test");
    defer func.deinit(testing.allocator);

    var block = IR.BasicBlock.init(testing.allocator, 0);
    try block.instructions.append(testing.allocator, .{ .nop = {} });
    try block.instructions.append(testing.allocator, .{ .nop = {} });
    try func.blocks.append(testing.allocator, block);

    var inliner = FunctionInliner.init(testing.allocator, InliningHeuristics.default());
    defer inliner.deinit();

    const size = inliner.calculateFunctionSize(&func);
    try testing.expect(size == 2);
}

test "inlining decision small function" {
    const testing = std.testing;

    var callee = IR.Function.init(testing.allocator, "small");
    defer callee.deinit(testing.allocator);

    var block = IR.BasicBlock.init(testing.allocator, 0);
    // Very small function - 2 instructions
    try block.instructions.append(testing.allocator, .{ .nop = {} });
    try block.instructions.append(testing.allocator, .{ .nop = {} });
    try callee.blocks.append(testing.allocator, block);

    var call_site = IR.BasicBlock.init(testing.allocator, 0);
    defer call_site.deinit(testing.allocator);

    var inliner = FunctionInliner.init(testing.allocator, InliningHeuristics.default());
    defer inliner.deinit();

    // Small function should always be inlined
    const should_inline = inliner.shouldInline(&callee, &call_site, 0);
    try testing.expect(should_inline);
}

test "inlining decision large function" {
    const testing = std.testing;

    var callee = IR.Function.init(testing.allocator, "large");
    defer callee.deinit(testing.allocator);

    var block = IR.BasicBlock.init(testing.allocator, 0);
    // Very large function - 300 instructions
    for (0..300) |_| {
        try block.instructions.append(testing.allocator, .{ .nop = {} });
    }
    try callee.blocks.append(testing.allocator, block);

    var call_site = IR.BasicBlock.init(testing.allocator, 0);
    defer call_site.deinit(testing.allocator);

    var inliner = FunctionInliner.init(testing.allocator, InliningHeuristics.default());
    defer inliner.deinit();

    // Large function should not be inlined
    const should_inline = inliner.shouldInline(&callee, &call_site, 0);
    try testing.expect(!should_inline);
}

test "cost benefit analysis" {
    const testing = std.testing;

    var callee = IR.Function.init(testing.allocator, "test");
    defer callee.deinit(testing.allocator);

    var block = IR.BasicBlock.init(testing.allocator, 0);
    try block.instructions.append(testing.allocator, .{ .nop = {} });
    try callee.blocks.append(testing.allocator, block);

    var call_site = IR.BasicBlock.init(testing.allocator, 0);
    defer call_site.deinit(testing.allocator);

    var inliner = FunctionInliner.init(testing.allocator, InliningHeuristics.default());
    defer inliner.deinit();

    const cost = inliner.analyzeCost(&callee, &call_site);

    // Call cost should be positive (savings from eliminating call)
    try testing.expect(cost.call_cost > 0);
    // Net benefit calculation should work
    const net = cost.netBenefit();
    _ = net;
}
