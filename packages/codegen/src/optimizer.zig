// Multi-Pass Optimization Framework
// Implements various optimization passes for improving code generation

const std = @import("std");
const ast = @import("ast");

/// Optimization level
pub const OptLevel = enum {
    none, // -O0: No optimizations
    basic, // -O1: Basic optimizations
    standard, // -O2: Standard optimizations
    aggressive, // -O3: Aggressive optimizations
};

/// Intermediate Representation (IR) for optimization
pub const IR = struct {
    pub const Value = union(enum) {
        constant: i64,
        register: u8,
        stack_slot: u8,
        global: []const u8,

        pub fn hash(self: Value) u64 {
            var hasher = std.hash.Wyhash.init(0);
            std.hash.autoHash(&hasher, @intFromEnum(self));
            switch (self) {
                .constant => |c| std.hash.autoHash(&hasher, c),
                .register => |r| std.hash.autoHash(&hasher, r),
                .stack_slot => |s| std.hash.autoHash(&hasher, s),
                .global => |g| hasher.update(g),
            }
            return hasher.final();
        }

        pub fn eql(self: Value, other: Value) bool {
            if (@as(@typeInfo(Value).@"union".tag_type.?, self) != @as(@typeInfo(Value).@"union".tag_type.?, other)) {
                return false;
            }
            return switch (self) {
                .constant => |c| c == other.constant,
                .register => |r| r == other.register,
                .stack_slot => |s| s == other.stack_slot,
                .global => |g| std.mem.eql(u8, g, other.global),
            };
        }
    };

    // Common operation types
    pub const BinOp = struct { dest: Value, lhs: Value, rhs: Value, is_unsigned: bool = false };
    pub const MemOp = struct { dest: Value, addr: Value, offset: i32 };
    pub const StoreOp = struct { addr: Value, offset: i32, value: Value };
    pub const MoveOp = struct { dest: Value, src: Value };
    pub const VecOp = struct { dest: Value, lhs: Value, rhs: Value, width: u8 };

    pub const Instruction = union(enum) {
        // Arithmetic
        add: BinOp,
        sub: BinOp,
        mul: BinOp,
        div: BinOp,

        // Bitwise
        and_: BinOp,
        or_: BinOp,
        xor: BinOp,
        shl: BinOp,
        shr: BinOp,

        // Memory
        load: MemOp,
        store: StoreOp,
        move: MoveOp,

        // Control flow
        jump: struct { target: usize },
        branch: struct { condition: Value, true_target: usize, false_target: usize },
        call: struct { func: []const u8, args: []const Value, dest: ?Value },
        ret: struct { value: ?Value },

        // Comparisons
        cmp_eq: BinOp,
        cmp_ne: BinOp,
        cmp_lt: BinOp,
        cmp_le: BinOp,
        cmp_gt: BinOp,
        cmp_ge: BinOp,

        // SIMD operations
        vec_add: VecOp,
        vec_mul: VecOp,
        vec_load: struct { dest: Value, addr: Value, width: u8 },
        vec_store: struct { addr: Value, value: Value, width: u8 },

        // Special
        nop: void,
    };

    pub const BasicBlock = struct {
        id: usize,
        instructions: std.ArrayList(Instruction),
        predecessors: std.ArrayList(usize),
        successors: std.ArrayList(usize),
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, id: usize) BasicBlock {
            return .{
                .id = id,
                .instructions = std.ArrayList(Instruction).empty,
                .predecessors = std.ArrayList(usize).empty,
                .successors = std.ArrayList(usize).empty,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *BasicBlock, allocator: std.mem.Allocator) void {
            self.instructions.deinit(allocator);
            self.predecessors.deinit(allocator);
            self.successors.deinit(allocator);
        }
    };

    pub const Function = struct {
        name: []const u8,
        blocks: std.ArrayList(BasicBlock),
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, name: []const u8) Function {
            return .{
                .name = name,
                .blocks = std.ArrayList(BasicBlock).empty,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Function, allocator: std.mem.Allocator) void {
            for (self.blocks.items) |*block| {
                block.deinit(allocator);
            }
            self.blocks.deinit(allocator);
        }
    };
};

/// Optimization Pass interface
pub const Pass = struct {
    name: []const u8,
    run: *const fn (func: *IR.Function) anyerror!bool,
};

/// Instruction-scheduling pass adapter.
///
/// Wraps `InstructionScheduler.optimize` so it can be plugged into the normal
/// pass pipeline. Defaults to the x64 latency model — this is fine even when
/// targeting other archs because the schedule is a *suggestion*; the back end
/// re-validates dependencies before emitting bytes.
pub fn instructionScheduling(func: *IR.Function) !bool {
    const scheduler_mod = @import("instruction_scheduler.zig");
    var scheduler = scheduler_mod.InstructionScheduler.init(func.allocator, .x64);
    return try scheduler.optimize(func);
}

/// SIMD vectorization pass adapter.
///
/// Plugs the loop / SLP vectorizer into the standard pass pipeline. Defaults
/// to AVX2 because that's what every x64 chip from the last decade supports;
/// the underlying analysis still emits SSE2 fallbacks for the chunks that
/// don't fit AVX widths.
pub fn vectorize(func: *IR.Function) !bool {
    const vec_mod = @import("vectorizer.zig");
    var vec = vec_mod.Vectorizer.init(func.allocator, .avx2);
    return try vec.optimize(func);
}

/// Dead Code Elimination
pub fn deadCodeElimination(func: *IR.Function) !bool {
    var changed = false;

    const ValueContext = struct {
        pub fn hash(self: @This(), v: IR.Value) u64 {
            _ = self;
            return v.hash();
        }
        pub fn eql(self: @This(), a: IR.Value, b: IR.Value) bool {
            _ = self;
            return a.eql(b);
        }
    };

    // Mark used values
    var used = std.HashMap(IR.Value, void, ValueContext, std.hash_map.default_max_load_percentage).init(func.allocator);
    defer used.deinit();

    // First pass: mark all values that are used
    for (func.blocks.items) |*block| {
        for (block.instructions.items) |inst| {
            switch (inst) {
                .add, .sub, .mul, .div, .and_, .or_, .xor, .shl, .shr => |op| {
                    try used.put(op.lhs, {});
                    try used.put(op.rhs, {});
                },
                .load => |op| try used.put(op.addr, {}),
                .store => |op| {
                    try used.put(op.addr, {});
                    try used.put(op.value, {});
                },
                .move => |op| try used.put(op.src, {}),
                .branch => |op| try used.put(op.condition, {}),
                .ret => |op| {
                    if (op.value) |val| try used.put(val, {});
                },
                .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |op| {
                    try used.put(op.lhs, {});
                    try used.put(op.rhs, {});
                },
                .vec_add, .vec_mul => |op| {
                    try used.put(op.lhs, {});
                    try used.put(op.rhs, {});
                },
                .vec_load => |op| try used.put(op.addr, {}),
                .vec_store => |op| {
                    try used.put(op.addr, {});
                    try used.put(op.value, {});
                },
                .call => |op| {
                    for (op.args) |arg| try used.put(arg, {});
                },
                else => {},
            }
        }
    }

    // Second pass: remove instructions that define unused values
    for (func.blocks.items) |*block| {
        var i: usize = 0;
        while (i < block.instructions.items.len) {
            const inst = block.instructions.items[i];
            var remove = false;

            switch (inst) {
                // Preserve trapping `.div`, `.load`, `.vec_load`, and any instruction
                // writing to non-register destinations (`.global`, `.stack_slot`).
                .add, .sub, .mul, .and_, .or_, .xor, .shl, .shr => |op| {
                    if (op.dest == .register and !used.contains(op.dest)) remove = true;
                },
                .move => |op| {
                    if (op.dest == .register and !used.contains(op.dest)) remove = true;
                },
                .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |op| {
                    if (op.dest == .register and !used.contains(op.dest)) remove = true;
                },
                .vec_add, .vec_mul => |op| {
                    if (op.dest == .register and !used.contains(op.dest)) remove = true;
                },
                else => {},
            }

            if (remove) {
                _ = block.instructions.orderedRemove(i);
                changed = true;
            } else {
                i += 1;
            }
        }
    }

    return changed;
}

/// Constant Folding
pub fn constantFolding(func: *IR.Function) !bool {
    var changed = false;

    for (func.blocks.items) |*block| {
        for (block.instructions.items, 0..) |*inst, i| {
            switch (inst.*) {
                .add => |op| {
                    if (op.lhs == .constant and op.rhs == .constant) {
                        if (std.math.add(i64, op.lhs.constant, op.rhs.constant)) |sum| {
                            inst.* = .{ .move = .{ .dest = op.dest, .src = .{ .constant = sum } } };
                            changed = true;
                        } else |_| {}
                    }
                },
                .sub => |op| {
                    if (op.lhs == .constant and op.rhs == .constant) {
                        if (std.math.sub(i64, op.lhs.constant, op.rhs.constant)) |diff| {
                            inst.* = .{ .move = .{ .dest = op.dest, .src = .{ .constant = diff } } };
                            changed = true;
                        } else |_| {}
                    }
                },
                .mul => |op| {
                    if (op.lhs == .constant and op.rhs == .constant) {
                        if (std.math.mul(i64, op.lhs.constant, op.rhs.constant)) |prod| {
                            inst.* = .{ .move = .{ .dest = op.dest, .src = .{ .constant = prod } } };
                            changed = true;
                        } else |_| {}
                    }
                },
                .div => |op| {
                    if (op.lhs == .constant and op.rhs == .constant and op.rhs.constant != 0 and
                        !(op.lhs.constant == std.math.minInt(i64) and op.rhs.constant == -1))
                    {
                        inst.* = .{ .move = .{
                            .dest = op.dest,
                            .src = .{ .constant = @divTrunc(op.lhs.constant, op.rhs.constant) },
                        } };
                        changed = true;
                    }
                },
                else => {},
            }
            _ = i;
        }
    }

    return changed;
}

fn instDest(inst: IR.Instruction) ?IR.Value {
    return switch (inst) {
        .add, .sub, .mul, .div, .and_, .or_, .xor, .shl, .shr => |op| op.dest,
        .load => |op| op.dest,
        .move => |op| op.dest,
        .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |op| op.dest,
        .vec_add, .vec_mul => |op| op.dest,
        .vec_load => |op| op.dest,
        .call => |op| op.dest,
        else => null,
    };
}

/// Common Subexpression Elimination (structural keys + kill invalidation on register writes)
pub fn commonSubexpressionElimination(func: *IR.Function) !bool {
    var changed = false;

    const ExprKey = struct {
        tag: std.meta.Tag(IR.Instruction),
        lhs: IR.Value,
        rhs: IR.Value,
        is_unsigned: bool,
    };
    const ExprEntry = struct {
        key: ExprKey,
        dest_reg: u8,
    };

    var expressions = std.ArrayList(ExprEntry).empty;
    defer expressions.deinit(func.allocator);

    for (func.blocks.items) |*block| {
        expressions.clearRetainingCapacity();

        for (block.instructions.items) |*inst| {
            switch (inst.*) {
                .add, .sub, .mul, .div => |op| {
                    const key = ExprKey{
                        .tag = std.meta.activeTag(inst.*),
                        .lhs = op.lhs,
                        .rhs = op.rhs,
                        .is_unsigned = op.is_unsigned,
                    };
                    var matched_reg: ?u8 = null;
                    if (op.dest == .register) {
                        for (expressions.items) |e| {
                            if (e.key.tag == key.tag and e.key.is_unsigned == key.is_unsigned and
                                e.key.lhs.eql(key.lhs) and e.key.rhs.eql(key.rhs))
                            {
                                matched_reg = e.dest_reg;
                                break;
                            }
                        }
                    }

                    // Invalidate any cached expressions whose dest/lhs/rhs is overwritten by op.dest.
                    var k: usize = 0;
                    while (k < expressions.items.len) {
                        const e = expressions.items[k];
                        const killed = (op.dest == .register and e.dest_reg == op.dest.register) or
                            e.key.lhs.eql(op.dest) or e.key.rhs.eql(op.dest);
                        if (killed) {
                            _ = expressions.swapRemove(k);
                        } else {
                            k += 1;
                        }
                    }

                    if (matched_reg) |prev_reg| {
                        inst.* = .{ .move = .{
                            .dest = op.dest,
                            .src = .{ .register = prev_reg },
                        } };
                        changed = true;
                    } else if (op.dest == .register and !op.lhs.eql(op.dest) and !op.rhs.eql(op.dest)) {
                        try expressions.append(func.allocator, .{ .key = key, .dest_reg = op.dest.register });
                    }
                },
                .store, .vec_store => {
                    // Stores may alias globals or stack slots; invalidate memory-dependent entries.
                    var k: usize = 0;
                    while (k < expressions.items.len) {
                        const e = expressions.items[k];
                        const mem_dep = (e.key.lhs == .global or e.key.lhs == .stack_slot or
                            e.key.rhs == .global or e.key.rhs == .stack_slot);
                        if (mem_dep) {
                            _ = expressions.swapRemove(k);
                        } else {
                            k += 1;
                        }
                    }
                },
                .call => {
                    // A call may clobber caller-saved state / globals; conservatively clear.
                    expressions.clearRetainingCapacity();
                },
                else => {
                    if (instDest(inst.*)) |dest| {
                        var k: usize = 0;
                        while (k < expressions.items.len) {
                            const e = expressions.items[k];
                            const killed = (dest == .register and e.dest_reg == dest.register) or
                                e.key.lhs.eql(dest) or e.key.rhs.eql(dest);
                            if (killed) {
                                _ = expressions.swapRemove(k);
                            } else {
                                k += 1;
                            }
                        }
                    }
                },
            }
        }
    }

    return changed;
}

/// Copy Propagation (with kill invalidation on every register overwrite or call)
pub fn copyPropagation(func: *IR.Function) !bool {
    var changed = false;

    const CopyEntry = struct {
        dest: IR.Value,
        src: IR.Value,
    };
    var copies = std.ArrayList(CopyEntry).empty;
    defer copies.deinit(func.allocator);

    const lookupCopy = struct {
        fn get(list: []const CopyEntry, val: IR.Value) ?IR.Value {
            for (list) |e| {
                if (e.dest.eql(val)) return e.src;
            }
            return null;
        }
    }.get;

    const killValue = struct {
        fn kill(list: *std.ArrayList(CopyEntry), target: IR.Value) void {
            var k: usize = 0;
            while (k < list.items.len) {
                if (list.items[k].dest.eql(target) or list.items[k].src.eql(target)) {
                    _ = list.swapRemove(k);
                } else {
                    k += 1;
                }
            }
        }
    }.kill;

    for (func.blocks.items) |*block| {
        copies.clearRetainingCapacity();

        for (block.instructions.items) |*inst| {
            // Propagate known copies into operands FIRST, then invalidate killed definitions.
            switch (inst.*) {
                .add, .sub, .mul, .div, .and_, .or_, .xor, .shl, .shr, .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => |*op| {
                    if (lookupCopy(copies.items, op.lhs)) |src| {
                        op.lhs = src;
                        changed = true;
                    }
                    if (lookupCopy(copies.items, op.rhs)) |src| {
                        op.rhs = src;
                        changed = true;
                    }
                    killValue(&copies, op.dest);
                },
                .vec_add, .vec_mul => |*op| {
                    if (lookupCopy(copies.items, op.lhs)) |src| {
                        op.lhs = src;
                        changed = true;
                    }
                    if (lookupCopy(copies.items, op.rhs)) |src| {
                        op.rhs = src;
                        changed = true;
                    }
                    killValue(&copies, op.dest);
                },
                .load => |*op| {
                    if (lookupCopy(copies.items, op.addr)) |src| {
                        op.addr = src;
                        changed = true;
                    }
                    killValue(&copies, op.dest);
                },
                .vec_load => |*op| {
                    if (lookupCopy(copies.items, op.addr)) |src| {
                        op.addr = src;
                        changed = true;
                    }
                    killValue(&copies, op.dest);
                },
                .store => |*op| {
                    if (lookupCopy(copies.items, op.addr)) |src| {
                        op.addr = src;
                        changed = true;
                    }
                    if (lookupCopy(copies.items, op.value)) |src| {
                        op.value = src;
                        changed = true;
                    }
                    var k: usize = 0;
                    while (k < copies.items.len) {
                        const e = copies.items[k];
                        if (e.dest == .global or e.dest == .stack_slot or e.src == .global or e.src == .stack_slot) {
                            _ = copies.swapRemove(k);
                        } else {
                            k += 1;
                        }
                    }
                },
                .vec_store => |*op| {
                    if (lookupCopy(copies.items, op.addr)) |src| {
                        op.addr = src;
                        changed = true;
                    }
                    if (lookupCopy(copies.items, op.value)) |src| {
                        op.value = src;
                        changed = true;
                    }
                    var k: usize = 0;
                    while (k < copies.items.len) {
                        const e = copies.items[k];
                        if (e.dest == .global or e.dest == .stack_slot or e.src == .global or e.src == .stack_slot) {
                            _ = copies.swapRemove(k);
                        } else {
                            k += 1;
                        }
                    }
                },
                .branch => |*op| {
                    if (lookupCopy(copies.items, op.condition)) |src| {
                        op.condition = src;
                        changed = true;
                    }
                },
                .ret => |*op| {
                    if (op.value) |v| {
                        if (lookupCopy(copies.items, v)) |src| {
                            op.value = src;
                            changed = true;
                        }
                    }
                },
                .move => |op| {
                    const effective_src = lookupCopy(copies.items, op.src) orelse op.src;
                    if (!effective_src.eql(op.src)) {
                        inst.* = .{ .move = .{ .dest = op.dest, .src = effective_src } };
                        changed = true;
                    }
                    killValue(&copies, op.dest);
                    if (!op.dest.eql(effective_src)) {
                        try copies.append(func.allocator, .{ .dest = op.dest, .src = effective_src });
                    }
                },
                .call => {
                    // Calls may clobber registers/memory; clear copy map conservatively.
                    copies.clearRetainingCapacity();
                },
                else => {},
            }
        }
    }

    return changed;
}

/// Strength Reduction (replace expensive ops with cheaper ones)
pub fn strengthReduction(func: *IR.Function) !bool {
    var changed = false;

    for (func.blocks.items) |*block| {
        for (block.instructions.items) |*inst| {
            switch (inst.*) {
                .mul => |op| {
                    // Replace multiplication by power of 2 with shift
                    if (op.rhs == .constant) {
                        const val = op.rhs.constant;
                        if (val > 0 and (val & (val - 1)) == 0) {
                            // It's a power of 2
                            const shift = @ctz(val);
                            inst.* = .{ .shl = .{
                                .dest = op.dest,
                                .lhs = op.lhs,
                                .rhs = .{ .constant = shift },
                            } };
                            changed = true;
                        }
                    }
                },
                .div => |op| {
                    // Replace UNSIGNED division by power of 2 with shift.
                    // Signed division rounds toward zero while logical
                    // right-shift rounds toward negative infinity, so this
                    // optimization is only valid for unsigned operands.
                    if (op.rhs == .constant and op.is_unsigned) {
                        const val = op.rhs.constant;
                        if (val > 0 and (val & (val - 1)) == 0) {
                            const shift = @ctz(val);
                            inst.* = .{ .shr = .{
                                .dest = op.dest,
                                .lhs = op.lhs,
                                .rhs = .{ .constant = shift },
                            } };
                            changed = true;
                        }
                    }
                },
                else => {},
            }
        }
    }

    return changed;
}

/// Loop-Invariant Code Motion
pub fn loopInvariantCodeMotion(func: *IR.Function) !bool {
    // This is a simplified version - full LICM requires loop detection
    _ = func;
    return false;
}

/// Optimizer with configurable passes
pub const Optimizer = struct {
    allocator: std.mem.Allocator,
    opt_level: OptLevel,
    passes: std.ArrayList(Pass),

    pub fn init(allocator: std.mem.Allocator, opt_level: OptLevel) !Optimizer {
        var optimizer = Optimizer{
            .allocator = allocator,
            .opt_level = opt_level,
            .passes = std.ArrayList(Pass).empty,
        };

        // Configure passes based on optimization level
        switch (opt_level) {
            .none => {},
            .basic => {
                try optimizer.passes.append(allocator, .{ .name = "constant-folding", .run = constantFolding });
                try optimizer.passes.append(allocator, .{ .name = "dce", .run = deadCodeElimination });
            },
            .standard => {
                try optimizer.passes.append(allocator, .{ .name = "constant-folding", .run = constantFolding });
                try optimizer.passes.append(allocator, .{ .name = "strength-reduction", .run = strengthReduction });
                try optimizer.passes.append(allocator, .{ .name = "cse", .run = commonSubexpressionElimination });
                try optimizer.passes.append(allocator, .{ .name = "copy-propagation", .run = copyPropagation });
                try optimizer.passes.append(allocator, .{ .name = "dce", .run = deadCodeElimination });
                // Schedule last so it sees the final instruction stream after
                // simplification — reduces work and avoids invalidating earlier
                // passes' assumptions about ordering.
                try optimizer.passes.append(allocator, .{ .name = "instruction-scheduling", .run = instructionScheduling });
            },
            .aggressive => {
                try optimizer.passes.append(allocator, .{ .name = "constant-folding", .run = constantFolding });
                try optimizer.passes.append(allocator, .{ .name = "strength-reduction", .run = strengthReduction });
                try optimizer.passes.append(allocator, .{ .name = "cse", .run = commonSubexpressionElimination });
                try optimizer.passes.append(allocator, .{ .name = "copy-propagation", .run = copyPropagation });
                try optimizer.passes.append(allocator, .{ .name = "dce", .run = deadCodeElimination });
                try optimizer.passes.append(allocator, .{ .name = "licm", .run = loopInvariantCodeMotion });
                // Run passes multiple times for aggressive optimization
                try optimizer.passes.append(allocator, .{ .name = "constant-folding", .run = constantFolding });
                try optimizer.passes.append(allocator, .{ .name = "dce", .run = deadCodeElimination });
                try optimizer.passes.append(allocator, .{ .name = "vectorize", .run = vectorize });
                try optimizer.passes.append(allocator, .{ .name = "instruction-scheduling", .run = instructionScheduling });
            },
        }

        return optimizer;
    }

    pub fn deinit(self: *Optimizer, allocator: std.mem.Allocator) void {
        self.passes.deinit(allocator);
    }

    /// Run all configured optimization passes on a function
    pub fn optimize(self: *Optimizer, func: *IR.Function) !void {
        for (self.passes.items) |pass| {
            _ = try pass.run(func);
        }
    }

    /// Run optimization passes until fixpoint (no more changes)
    pub fn optimizeToFixpoint(self: *Optimizer, func: *IR.Function, max_iterations: usize) !void {
        var iteration: usize = 0;
        while (iteration < max_iterations) : (iteration += 1) {
            var changed = false;
            for (self.passes.items) |pass| {
                if (try pass.run(func)) {
                    changed = true;
                }
            }
            if (!changed) break;
        }
    }
};

// Tests
test "constant folding" {
    const testing = std.testing;

    var func = IR.Function.init(testing.allocator, "test");
    defer func.deinit(testing.allocator);

    var block = IR.BasicBlock.init(testing.allocator, 0);

    // Add: r0 = 2 + 3
    try block.instructions.append(testing.allocator, .{ .add = .{
        .dest = .{ .register = 0 },
        .lhs = .{ .constant = 2 },
        .rhs = .{ .constant = 3 },
    } });

    try func.blocks.append(testing.allocator, block);

    const changed = try constantFolding(&func);
    try testing.expect(changed);

    // Should be transformed to: r0 = 5
    try testing.expect(func.blocks.items[0].instructions.items[0] == .move);
}

test "strength reduction" {
    const testing = std.testing;

    var func = IR.Function.init(testing.allocator, "test");
    defer func.deinit(testing.allocator);

    var block = IR.BasicBlock.init(testing.allocator, 0);

    // Mul: r0 = r1 * 8
    try block.instructions.append(testing.allocator, .{ .mul = .{
        .dest = .{ .register = 0 },
        .lhs = .{ .register = 1 },
        .rhs = .{ .constant = 8 },
    } });

    try func.blocks.append(testing.allocator, block);

    const changed = try strengthReduction(&func);
    try testing.expect(changed);

    // Should be transformed to: r0 = r1 << 3
    try testing.expect(func.blocks.items[0].instructions.items[0] == .shl);
}

test "optimizer" {
    const testing = std.testing;

    var optimizer = try Optimizer.init(testing.allocator, .standard);
    defer optimizer.deinit(testing.allocator);

    // .standard pipeline: const-fold, strength-reduction, cse, copy-propagation,
    // dce, instruction-scheduling = 6 passes.
    try testing.expectEqual(@as(usize, 6), optimizer.passes.items.len);

    // Verify the scheduling pass is the *last* one — if it ran before
    // simplification it would waste work and the simplification passes
    // could undo its decisions.
    const last = optimizer.passes.items[optimizer.passes.items.len - 1];
    try testing.expectEqualStrings("instruction-scheduling", last.name);
}

test "optimizer aggressive includes vectorize" {
    const testing = std.testing;

    var opt = try Optimizer.init(testing.allocator, .aggressive);
    defer opt.deinit(testing.allocator);

    // .aggressive should include both the vectorizer and the scheduler.
    var has_vec = false;
    var has_sched = false;
    for (opt.passes.items) |p| {
        if (std.mem.eql(u8, p.name, "vectorize")) has_vec = true;
        if (std.mem.eql(u8, p.name, "instruction-scheduling")) has_sched = true;
    }
    try testing.expect(has_vec);
    try testing.expect(has_sched);
}
