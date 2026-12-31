//! Whole-Program Fixed-Point SSA Optimization Pipeline (#1086, D017).
//!
//! Runs level-configurable (`-O0`..`-O3`, `-Os`, `-Oz`) whole-program & per-function passes:
//! 1. Interprocedural Function & Method Inlining (single-block non-recursive callees)
//! 2. `mem2reg` (single-store local promotion) + Intra-Block Local Load Forwarding + DSE + Zero-Init Skip
//! 3. Box/Unbox Elimination (`unbox(box(x)) -> x`)
//! 4. Complete Constant Folding (i64, f64, bool, cmp, math intrinsics) & Algebraic Simplification
//! 5. CFG Simplification (constant branch folding, trampoline bypass, unreachable block pruning)
//! 6. Escape-Driven Stack Promotion & Full Scalar Replacement of Aggregates (SROA)
//! 7. Intra-Block Common Subexpression Elimination (CSE / GVN)
//! 8. Loop-Invariant Code Motion (LICM)
//! 9. Redundant `shape_guard` Elimination
//! 10. Direct Tail-Call Optimization & Associative Accumulator Recursion Loopification
//! 11. Fixed-Point Dead Code Elimination (DCE), Hot/Cold Block Splitting & Dead Function Stripping
//! Every pass preserves `ir.verifyFunction` invariants.

const std = @import("std");
const ir = @import("ir.zig");

pub const OptLevel = enum { O0, O1, O2, O3, Os, Oz };

pub const OptStats = struct {
    inlined_calls: usize = 0,
    closures_devirtualized: usize = 0,
    locals_promoted: usize = 0,
    local_loads_forwarded: usize = 0,
    boxes_eliminated: usize = 0,
    constants_folded: usize = 0,
    algebraic_simplified: usize = 0,
    vrp_simplified: usize = 0,
    branches_folded: usize = 0,
    blocks_pruned: usize = 0,
    allocs_stack_promoted: usize = 0,
    loads_forwarded: usize = 0,
    allocs_eliminated: usize = 0,
    cse_eliminated: usize = 0,
    licm_hoisted: usize = 0,
    loops_unswitched: usize = 0,
    loops_unrolled: usize = 0,
    bounds_checks_eliminated: usize = 0,
    loops_vectorized: usize = 0,
    tail_loops_created: usize = 0,
    guards_eliminated: usize = 0,
    dead_insts_removed: usize = 0,
    dead_funcs_stripped: usize = 0,
    strings_gc_freed: usize = 0,
};

pub fn optimizeModule(allocator: std.mem.Allocator, mod: *ir.ModuleIr, level: OptLevel) !OptStats {
    var stats = OptStats{};
    if (level == .O0) return stats;

    const max_rounds: usize = switch (level) {
        .O0 => 0,
        .O1 => 1,
        .O2, .Os, .Oz => 2,
        .O3 => 3,
    };

    for (0..max_rounds) |round| {
        const prev_total = totalChanges(stats);
        for (mod.functions.items) |*f| {
            try devirtualizeClosures(allocator, f, &stats);
        }
        if (round < 2 and (level == .O2 or level == .O3 or level == .Os or level == .Oz)) {
            try inlineSmallFunctions(allocator, mod, level, &stats);
        }
        try foldConstStrings(allocator, mod, &stats);
        for (mod.functions.items) |*f| {
            try optimizeFunctionRound(allocator, f, level, &stats);
        }
        // Second string fold pass catches constants revealed by `foldAndSimplify` in the same round!
        try foldConstStrings(allocator, mod, &stats);
        if (totalChanges(stats) == prev_total) break;
    }

    // Tail-call & accumulator-recursion loopification (runs once after inlining & simplification).
    if (level == .O2 or level == .O3) {
        for (mod.functions.items) |*f| {
            try optimizeTailAndAccumulatorRecursion(allocator, f, &stats);
            try optimizeFunctionRound(allocator, f, level, &stats);
        }
    }

    // Module-level dead function stripping (keep `main` and `__mod_init_*` roots) & unused string GC.
    if (level == .O2 or level == .O3 or level == .Os or level == .Oz) {
        try stripDeadFunctions(allocator, mod, &stats);
    }
    stats.strings_gc_freed += try mod.gcUnusedStrings(allocator);
    for (mod.functions.items) |*f| {
        _ = try f.compactDeadInsts(allocator);
        try ir.verifyFunction(f);
    }

    return stats;
}

pub fn optimizeFunction(allocator: std.mem.Allocator, f: *ir.FunctionIr, level: OptLevel, stats: *OptStats) !void {
    if (level == .O0) return;
    const rounds: usize = if (level == .O3) 3 else if (level == .O1) 1 else 2;
    for (0..rounds) |_| {
        const before = totalChanges(stats.*);
        try optimizeFunctionRound(allocator, f, level, stats);
        if (totalChanges(stats.*) == before) break;
    }
    if (level == .O2 or level == .O3) {
        try optimizeTailAndAccumulatorRecursion(allocator, f, stats);
        try optimizeFunctionRound(allocator, f, level, stats);
    }
}

fn totalChanges(s: OptStats) usize {
    return s.inlined_calls + s.closures_devirtualized + s.locals_promoted +
        s.local_loads_forwarded + s.boxes_eliminated + s.constants_folded +
        s.algebraic_simplified + s.vrp_simplified + s.branches_folded +
        s.blocks_pruned + s.allocs_stack_promoted + s.loads_forwarded +
        s.allocs_eliminated + s.cse_eliminated + s.licm_hoisted +
        s.loops_unswitched + s.loops_unrolled + s.loops_vectorized +
        s.tail_loops_created + s.bounds_checks_eliminated + s.guards_eliminated +
        s.dead_insts_removed;
}

fn optimizeFunctionRound(allocator: std.mem.Allocator, f: *ir.FunctionIr, level: OptLevel, stats: *OptStats) !void {
    try devirtualizeClosures(allocator, f, stats);
    try promoteAndForwardLocals(allocator, f, stats);
    try eliminateBoxUnbox(allocator, f, stats);
    try foldAndSimplify(allocator, f, stats);
    try simplifyCfg(allocator, f, stats);
    if (level == .O2 or level == .O3 or level == .Os or level == .Oz) {
        try propagateValueRanges(allocator, f, stats);
        try eliminateCommonSubexprsAndGuards(allocator, f, stats);
        try promoteNonEscapingObjectsAndSroa(allocator, f, stats);
        try hoistLoopInvariants(allocator, f, stats);
        if (level == .O2 or level == .O3) {
            if (try unswitchInvariantLoops(allocator, f, stats)) {
                try foldAndSimplify(allocator, f, stats);
                try simplifyCfg(allocator, f, stats);
            }
            if (try unrollSmallConstantLoops(allocator, f, stats)) {
                try promoteAndForwardLocals(allocator, f, stats);
                try foldAndSimplify(allocator, f, stats);
            }
        }
        try vectorizeArraySumLoops(allocator, f, stats);
        try eliminateLoopBoundsChecks(allocator, f, stats);
    }
    try deadCodeElimination(allocator, f, stats);
    markColdBlocks(f);
    try ir.verifyFunction(f);
}

// ============================================================================
// Pass 0: Closure Devirtualization (`call_closure(alloc_closure(@f, NONE))` -> `call_static @f`)
// ============================================================================

fn devirtualizeClosures(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    if (n == 0) return;

    // Track single-store `alloc_local` slots holding a zero-capture `alloc_closure`.
    const slot_store_cnt = try allocator.alloc(u32, n);
    defer allocator.free(slot_store_cnt);
    @memset(slot_store_cnt, 0);
    const slot_only_val = try allocator.alloc(ir.ValueId, n);
    defer allocator.free(slot_only_val);
    @memset(slot_only_val, ir.NONE_VAL);

    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        for (blk.insts.items) |iid| {
            const ins = f.insts.items[iid];
            if (!ins.dead and ins.op == .store_local and ins.a != ir.NONE_VAL and ins.a < n) {
                slot_store_cnt[ins.a] += 1;
                slot_only_val[ins.a] = ins.b;
            }
        }
    }

    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        for (blk.insts.items) |iid| {
            const ins = &f.insts.items[iid];
            if (ins.dead or ins.op != .call_closure or ins.a == ir.NONE_VAL) continue;
            var target_id = ins.a;
            if (f.insts.items[target_id].op == .load_local) {
                const slot = f.insts.items[target_id].a;
                if (slot != ir.NONE_VAL and slot < n and slot_store_cnt[slot] == 1 and slot_only_val[slot] != ir.NONE_VAL) {
                    target_id = slot_only_val[slot];
                }
            }
            const clo = f.insts.items[target_id];
            // Zero-capture closure (`clo.a == NONE_VAL`): callee takes no env pointer, so direct `call_static` is exact!
            if (!clo.dead and clo.op == .alloc_closure and clo.a == ir.NONE_VAL) {
                if (clo.symbol) |sym| {
                    ins.op = .call_static;
                    ins.a = ir.NONE_VAL;
                    ins.symbol = try f.internSymbol(sym);
                    stats.closures_devirtualized += 1;
                }
            }
        }
    }
}

fn replaceAllUses(f: *ir.FunctionIr, old_v: ir.ValueId, new_v: ir.ValueId) void {
    if (old_v == new_v) return;
    for (f.insts.items) |*inst| {
        if (inst.a == old_v) inst.a = new_v;
        if (inst.b == old_v) inst.b = new_v;
        if (inst.c == old_v) inst.c = new_v;
    }
    for (f.call_args.items) |*arg| {
        if (arg.* == old_v) arg.* = new_v;
    }
}

fn resolveRemap(remap: []ir.ValueId, v: ir.ValueId) ir.ValueId {
    if (v == ir.NONE_VAL or v >= remap.len) return v;
    var cur = v;
    var steps: usize = 0;
    while (cur != ir.NONE_VAL and cur < remap.len and remap[cur] != ir.NONE_VAL and steps < 64) : (steps += 1) {
        cur = remap[cur];
    }
    if (cur != v) remap[v] = cur;
    return cur;
}

fn applyValueRemap(f: *ir.FunctionIr, remap: []ir.ValueId) void {
    for (f.insts.items) |*inst| {
        if (inst.dead) continue;
        if (inst.a != ir.NONE_VAL) inst.a = resolveRemap(remap, inst.a);
        if (inst.b != ir.NONE_VAL) inst.b = resolveRemap(remap, inst.b);
        if (inst.c != ir.NONE_VAL) inst.c = resolveRemap(remap, inst.c);
    }
    for (f.call_args.items) |*arg| {
        if (arg.* != ir.NONE_VAL) arg.* = resolveRemap(remap, arg.*);
    }
}

// ============================================================================
// Pass 1: Interprocedural Single-Block Function & Method Inlining
// ============================================================================

fn isInlineableCallee(callee: *const ir.FunctionIr) bool {
    var live_blocks: usize = 0;
    var live_count: usize = 0;
    var has_ret = false;
    for (callee.blocks.items) |blk| {
        if (blk.is_dead) continue;
        live_blocks += 1;
        if (live_blocks > 4) return false;
        for (blk.insts.items) |iid| {
            const ins = callee.insts.items[iid];
            if (ins.dead) continue;
            live_count += 1;
            if (live_count > 32 or (live_blocks > 1 and live_count > 24)) return false;
            switch (ins.op) {
                .throw_exc, .catch_exc, .coro_suspend, .load_closure_env, .load_closure_fn => return false,
                .br => {
                    // Require strictly forward edges (acyclic DAG) for multi-block inlining!
                    if (ins.target_block <= blk.id) return false;
                },
                .br_if => {
                    if (ins.target_block <= blk.id or ins.else_block <= blk.id) return false;
                },
                .call_static => {
                    // Disallow directly recursive callees.
                    if (ins.symbol) |sym| {
                        if (std.mem.eql(u8, sym, callee.name)) return false;
                    }
                },
                .ret => has_ret = true,
                else => {},
            }
        }
    }
    return live_blocks >= 1 and has_ret;
}

fn inlineSmallFunctions(allocator: std.mem.Allocator, mod: *ir.ModuleIr, level: OptLevel, stats: *OptStats) !void {
    var name_to_idx = std.StringHashMap(usize).init(allocator);
    defer name_to_idx.deinit();
    for (mod.functions.items, 0..) |*f, idx| {
        try name_to_idx.put(f.name, idx);
    }

    // Count global reference sites per function so `-Os`/`-Oz` can inline single-caller helpers
    // (shrinking binary size once `stripDeadFunctions` removes the out-of-line copy!).
    const call_site_count = try allocator.alloc(u32, mod.functions.items.len);
    defer allocator.free(call_site_count);
    @memset(call_site_count, 0);
    for (mod.functions.items) |*f| {
        for (f.insts.items) |ins| {
            if (ins.dead) continue;
            if (ins.symbol) |sym| {
                if (name_to_idx.get(sym)) |tidx| {
                    call_site_count[tidx] +|= 1;
                }
            }
        }
    }
    const size_mode = (level == .Os or level == .Oz);

    for (mod.functions.items, 0..) |*caller, caller_idx| {
        var live_caller_insts: usize = 0;
        for (caller.insts.items) |ci| {
            if (!ci.dead) live_caller_insts += 1;
        }
        var inlined_in_fn: usize = 0;
        var bi: usize = 0;
        while (bi < caller.blocks.items.len) : (bi += 1) {
            if (caller.blocks.items[bi].is_dead) continue;
            var new_insts: std.ArrayListUnmanaged(ir.InstId) = .empty;
            errdefer new_insts.deinit(caller.allocator);

            var did_inline_blk = false;
            const orig_len = caller.blocks.items[bi].insts.items.len;
            var ii: usize = 0;
            while (ii < orig_len) : (ii += 1) {
                const iid = caller.blocks.items[bi].insts.items[ii];
                const call_inst = caller.insts.items[iid];
                if (call_inst.dead or call_inst.op != .call_static or inlined_in_fn >= 16 or live_caller_insts > 512) {
                    try new_insts.append(caller.allocator, iid);
                    continue;
                }
                const sym = call_inst.symbol orelse {
                    try new_insts.append(caller.allocator, iid);
                    continue;
                };
                const callee_idx = name_to_idx.get(sym) orelse {
                    try new_insts.append(caller.allocator, iid);
                    continue;
                };
                if (callee_idx == caller_idx) {
                    try new_insts.append(caller.allocator, iid);
                    continue;
                }
                const callee = &mod.functions.items[callee_idx];
                // Under -Os/-Oz, only inline single-caller helpers (guaranteed code-size reduction).
                if (size_mode and call_site_count[callee_idx] != 1) {
                    try new_insts.append(caller.allocator, iid);
                    continue;
                }
                if (!isInlineableCallee(callee)) {
                    try new_insts.append(caller.allocator, iid);
                    continue;
                }
                // Avoid inlining if return type mismatches caller's expected call result type (including void vs non-void).
                if (call_inst.ty != .void_t and callee.return_type != call_inst.ty) {
                    try new_insts.append(caller.allocator, iid);
                    continue;
                }

                const call_args = caller.argSlice(call_inst);
                // Verify every passed argument type matches callee's parameter type.
                var arg_types_ok = true;
                for (call_args, 0..) |av, ai| {
                    if (ai < callee.param_types.items.len and caller.insts.items[av].ty != callee.param_types.items[ai]) {
                        arg_types_ok = false;
                        break;
                    }
                }
                if (!arg_types_ok) {
                    try new_insts.append(caller.allocator, iid);
                    continue;
                }

                // Count live blocks in callee and check for throwing/calling ops when inside try/catch.
                var callee_live_blocks: usize = 0;
                var callee_entry: ir.BlockId = 0;
                var callee_may_throw = false;
                for (callee.blocks.items) |cb| {
                    if (!cb.is_dead) {
                        if (callee_live_blocks == 0) callee_entry = cb.id;
                        callee_live_blocks += 1;
                        if (call_inst.catch_block != null) {
                            for (cb.insts.items) |ciid| {
                                const ci = callee.insts.items[ciid];
                                if (!ci.dead and (ci.op == .throw_exc or ci.op == .call_static or ci.op == .call_closure or ci.op == .call_rt or ci.op == .get_prop_ic or ci.op == .set_prop_ic)) {
                                    callee_may_throw = true;
                                }
                            }
                        }
                    }
                }

                if ((callee_live_blocks > 1 and call_inst.catch_block != null) or callee_may_throw) {
                    try new_insts.append(caller.allocator, iid);
                    continue;
                }

                const val_map = try allocator.alloc(ir.ValueId, callee.insts.items.len);
                defer allocator.free(val_map);
                @memset(val_map, ir.NONE_VAL);

                if (callee_live_blocks == 1) {
                    // Single-block zero-CFG-overhead inlining fast path.
                    const cblk = &callee.blocks.items[callee_entry];
                    var ret_val: ir.ValueId = ir.NONE_VAL;
                    for (cblk.insts.items) |ciid| {
                        const ci = callee.insts.items[ciid];
                        if (ci.dead) continue;
                        if (ci.op == .param) {
                            const pidx: usize = @intCast(ci.imm_i64);
                            if (pidx < call_args.len) {
                                val_map[ciid] = call_args[pidx];
                            } else {
                                const fallback_id: ir.ValueId = @intCast(caller.insts.items.len);
                                const fallback: ir.Inst = switch (ci.ty) {
                                    .f64_t => .{ .id = fallback_id, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 },
                                    .i64_t, .i32_t => .{ .id = fallback_id, .op = .const_i64, .ty = ci.ty, .imm_i64 = 0 },
                                    .bool_t => .{ .id = fallback_id, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 },
                                    else => .{ .id = fallback_id, .op = .const_undef, .ty = .nanbox_t },
                                };
                                try caller.insts.append(caller.allocator, fallback);
                                try new_insts.append(caller.allocator, fallback_id);
                                val_map[ciid] = fallback_id;
                            }
                            continue;
                        }
                        if (ci.op == .ret) {
                            ret_val = if (ci.a != ir.NONE_VAL) val_map[ci.a] else ir.NONE_VAL;
                            break;
                        }
                        var cloned = ci;
                        const new_id: ir.ValueId = @intCast(caller.insts.items.len);
                        cloned.id = new_id;
                        if (cloned.a != ir.NONE_VAL) cloned.a = val_map[cloned.a];
                        if (cloned.b != ir.NONE_VAL) cloned.b = val_map[cloned.b];
                        if (cloned.c != ir.NONE_VAL) cloned.c = val_map[cloned.c];
                        if (cloned.symbol) |csym| {
                            cloned.symbol = try caller.internSymbol(csym);
                        }
                        if (cloned.args_len > 0) {
                            const cargs = callee.argSlice(ci);
                            var mapped_args = try allocator.alloc(ir.ValueId, cargs.len);
                            defer allocator.free(mapped_args);
                            for (cargs, 0..) |ca, k| {
                                mapped_args[k] = if (ca < val_map.len and val_map[ca] != ir.NONE_VAL) val_map[ca] else ca;
                            }
                            const span = try caller.emitCallArgs(mapped_args);
                            cloned.args_start = span.start;
                            cloned.args_len = span.len;
                        }
                        try caller.insts.append(caller.allocator, cloned);
                        try new_insts.append(caller.allocator, new_id);
                        val_map[ciid] = new_id;
                    }

                    if (call_inst.ty != .void_t and ret_val != ir.NONE_VAL) {
                        replaceAllUses(caller, iid, ret_val);
                    }
                    caller.insts.items[iid].dead = true;
                    did_inline_blk = true;
                    inlined_in_fn += 1;
                    live_caller_insts += cblk.insts.items.len;
                    stats.inlined_calls += 1;
                } else {
                    // Multi-block acyclic DAG inlining (splits caller block at `call_inst`!).
                    const res_slot: ir.ValueId = if (call_inst.ty != .void_t) blk_rs: {
                        const rsid: ir.ValueId = @intCast(caller.insts.items.len);
                        try caller.insts.append(caller.allocator, .{ .id = rsid, .op = .alloc_local, .ty = call_inst.ty, .imm_i64 = 0 });
                        try new_insts.append(caller.allocator, rsid);
                        break :blk_rs rsid;
                    } else ir.NONE_VAL;

                    const block_map = try allocator.alloc(ir.BlockId, callee.blocks.items.len);
                    defer allocator.free(block_map);
                    @memset(block_map, 0);
                    for (callee.blocks.items) |cb| {
                        if (!cb.is_dead) {
                            block_map[cb.id] = try caller.addBlock();
                        }
                    }
                    const cont_bb = try caller.addBlock();

                    // Jump from caller pre-block into cloned callee entry.
                    const jmp_id: ir.ValueId = @intCast(caller.insts.items.len);
                    try caller.insts.append(caller.allocator, .{ .id = jmp_id, .op = .br, .ty = .void_t, .target_block = block_map[callee_entry] });
                    try new_insts.append(caller.allocator, jmp_id);

                    // Clone every live callee block in forward topological order.
                    for (callee.blocks.items) |cb| {
                        if (cb.is_dead) continue;
                        const dst_bb = block_map[cb.id];
                        for (cb.insts.items) |ciid| {
                            const ci = callee.insts.items[ciid];
                            if (ci.dead) continue;
                            if (ci.op == .param) {
                                const pidx: usize = @intCast(ci.imm_i64);
                                if (pidx < call_args.len) {
                                    val_map[ciid] = call_args[pidx];
                                } else {
                                    const fb_id: ir.ValueId = @intCast(caller.insts.items.len);
                                    const fb: ir.Inst = switch (ci.ty) {
                                        .f64_t => .{ .id = fb_id, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 },
                                        .i64_t, .i32_t => .{ .id = fb_id, .op = .const_i64, .ty = ci.ty, .imm_i64 = 0 },
                                        .bool_t => .{ .id = fb_id, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 },
                                        else => .{ .id = fb_id, .op = .const_undef, .ty = .nanbox_t },
                                    };
                                    try caller.insts.append(caller.allocator, fb);
                                    try caller.blocks.items[dst_bb].insts.append(caller.allocator, fb_id);
                                    val_map[ciid] = fb_id;
                                }
                                continue;
                            }
                            if (ci.op == .ret) {
                                if (res_slot != ir.NONE_VAL and ci.a != ir.NONE_VAL) {
                                    const st_id: ir.ValueId = @intCast(caller.insts.items.len);
                                    try caller.insts.append(caller.allocator, .{ .id = st_id, .op = .store_local, .ty = .void_t, .a = res_slot, .b = val_map[ci.a] });
                                    try caller.blocks.items[dst_bb].insts.append(caller.allocator, st_id);
                                }
                                const br_id: ir.ValueId = @intCast(caller.insts.items.len);
                                try caller.insts.append(caller.allocator, .{ .id = br_id, .op = .br, .ty = .void_t, .target_block = cont_bb });
                                try caller.blocks.items[dst_bb].insts.append(caller.allocator, br_id);
                                break;
                            }
                            var cloned = ci;
                            const new_id: ir.ValueId = @intCast(caller.insts.items.len);
                            cloned.id = new_id;
                            if (cloned.a != ir.NONE_VAL) cloned.a = val_map[cloned.a];
                            if (cloned.b != ir.NONE_VAL) cloned.b = val_map[cloned.b];
                            if (cloned.c != ir.NONE_VAL) cloned.c = val_map[cloned.c];
                            if (cloned.op == .br) {
                                cloned.target_block = block_map[ci.target_block];
                            } else if (cloned.op == .br_if) {
                                cloned.target_block = block_map[ci.target_block];
                                cloned.else_block = block_map[ci.else_block];
                            }
                            if (cloned.symbol) |csym| {
                                cloned.symbol = try caller.internSymbol(csym);
                            }
                            if (cloned.args_len > 0) {
                                const cargs = callee.argSlice(ci);
                                var mapped_args = try allocator.alloc(ir.ValueId, cargs.len);
                                defer allocator.free(mapped_args);
                                for (cargs, 0..) |ca, k| {
                                    mapped_args[k] = if (ca < val_map.len and val_map[ca] != ir.NONE_VAL) val_map[ca] else ca;
                                }
                                const span = try caller.emitCallArgs(mapped_args);
                                cloned.args_start = span.start;
                                cloned.args_len = span.len;
                            }
                            try caller.insts.append(caller.allocator, cloned);
                            try caller.blocks.items[dst_bb].insts.append(caller.allocator, new_id);
                            val_map[ciid] = new_id;
                        }
                    }

                    // Populate `cont_bb`: load return value + move all remaining instructions from `bi`!
                    if (res_slot != ir.NONE_VAL) {
                        const ld_id: ir.ValueId = @intCast(caller.insts.items.len);
                        try caller.insts.append(caller.allocator, .{ .id = ld_id, .op = .load_local, .ty = call_inst.ty, .a = res_slot });
                        try caller.blocks.items[cont_bb].insts.append(caller.allocator, ld_id);
                        replaceAllUses(caller, iid, ld_id);
                    }
                    var rem_i = ii + 1;
                    while (rem_i < orig_len) : (rem_i += 1) {
                        try caller.blocks.items[cont_bb].insts.append(caller.allocator, caller.blocks.items[bi].insts.items[rem_i]);
                    }
                    caller.insts.items[iid].dead = true;
                    did_inline_blk = true;
                    inlined_in_fn += 1;
                    live_caller_insts += 16;
                    stats.inlined_calls += 1;
                    break;
                }
            }

            if (did_inline_blk) {
                caller.blocks.items[bi].insts.deinit(caller.allocator);
                caller.blocks.items[bi].insts = new_insts;
            } else {
                new_insts.deinit(caller.allocator);
            }
        }
    }
}

// ============================================================================
// Pass 2: mem2reg (Single-Store Local Promotion) + Local Forwarding + DSE
// ============================================================================

fn promoteAndForwardLocals(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    if (n == 0) return;

    const store_count = try allocator.alloc(u32, n);
    defer allocator.free(store_count);
    @memset(store_count, 0);

    const load_count = try allocator.alloc(u32, n);
    defer allocator.free(load_count);
    @memset(load_count, 0);

    const only_store_id = try allocator.alloc(ir.ValueId, n);
    defer allocator.free(only_store_id);
    @memset(only_store_id, ir.NONE_VAL);

    const def_block = try allocator.alloc(ir.BlockId, n);
    defer allocator.free(def_block);
    @memset(def_block, 0);

    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        for (blk.insts.items) |iid| {
            const inst = f.insts.items[iid];
            if (inst.dead) continue;
            def_block[iid] = blk.id;
            if (inst.op == .store_local and inst.a != ir.NONE_VAL and inst.a < n) {
                store_count[inst.a] += 1;
                only_store_id[inst.a] = iid;
            } else if (inst.op == .load_local and inst.a != ir.NONE_VAL and inst.a < n) {
                load_count[inst.a] += 1;
            }
        }
    }

    // 0. Dead write-only local elimination: an `alloc_local` never loaded anywhere can drop all stores!
    for (f.insts.items) |*inst| {
        if (inst.dead or inst.op != .alloc_local) continue;
        if (load_count[inst.id] == 0) {
            const slot = inst.id;
            for (f.insts.items) |*other| {
                if (!other.dead and other.op == .store_local and other.a == slot) {
                    other.dead = true;
                    stats.dead_insts_removed += 1;
                }
            }
            inst.dead = true;
            stats.dead_insts_removed += 1;
        }
    }

    // Batched O(I) value-remapping table (eliminates O(I^2) per-replacement full-function scans).
    var remap: ?[]ir.ValueId = null;
    defer if (remap) |r| allocator.free(r);

    // 1. Single-store promotion: if `alloc_local` is stored exactly once in entry block `bb0`
    // (or in the same block as all its loads), promote straight to SSA value!
    for (f.insts.items) |*inst| {
        if (inst.dead or inst.op != .alloc_local) continue;
        const slot = inst.id;
        if (store_count[slot] == 1) {
            const sid = only_store_id[slot];
            const store_inst = f.insts.items[sid];
            if (def_block[sid] == 0 and store_inst.b != ir.NONE_VAL) {
                // Verify no load or throwing op precedes the store in bb0.
                var blocked_before_store = false;
                for (f.blocks.items[0].insts.items) |biid| {
                    if (biid == sid) break;
                    const bi = f.insts.items[biid];
                    if (bi.dead) continue;
                    if ((bi.op == .load_local and bi.a == slot) or bi.catch_block != null or bi.op == .throw_exc or bi.op == .coro_suspend) {
                        blocked_before_store = true;
                        break;
                    }
                }
                if (!blocked_before_store) {
                    const target_val = if (remap) |r| resolveRemap(r, store_inst.b) else store_inst.b;
                    for (f.insts.items) |*other| {
                        if (!other.dead and other.op == .load_local and other.a == slot) {
                            if (remap == null) {
                                const buf = try allocator.alloc(ir.ValueId, n);
                                @memset(buf, ir.NONE_VAL);
                                remap = buf;
                            }
                            remap.?[other.id] = target_val;
                            other.dead = true;
                            stats.local_loads_forwarded += 1;
                        }
                    }
                    f.insts.items[sid].dead = true;
                    inst.dead = true;
                    stats.locals_promoted += 1;
                }
            }
        }
    }
    if (remap) |r| {
        applyValueRemap(f, r);
        @memset(r, ir.NONE_VAL);
    }

    // 2. Intra-block store-to-load forwarding, dead-store elimination, and zero-init skip!
    var known_val = std.AutoHashMap(ir.ValueId, ir.ValueId).init(allocator);
    defer known_val.deinit();
    var unread_store = std.AutoHashMap(ir.ValueId, ir.ValueId).init(allocator);
    defer unread_store.deinit();
    var seen_load = std.AutoHashMap(ir.ValueId, bool).init(allocator);
    defer seen_load.deinit();
    var has_block_remaps = false;

    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        known_val.clearRetainingCapacity();
        unread_store.clearRetainingCapacity();
        seen_load.clearRetainingCapacity();
        var saw_throwing = false;

        for (blk.insts.items) |iid| {
            const inst = &f.insts.items[iid];
            if (inst.dead) continue;
            if (inst.catch_block != null or inst.op == .throw_exc or inst.op == .coro_suspend) {
                saw_throwing = true;
                // A catch handler or coroutine resume can observe prior stores to locals, so they are NOT dead!
                unread_store.clearRetainingCapacity();
            }
            if (inst.op == .store_local and inst.a != ir.NONE_VAL) {
                // If this slot was allocated in this block and never read or exposed to a catch handler yet, skip zero-init!
                if (def_block[inst.a] == blk.id and !seen_load.contains(inst.a) and !saw_throwing) {
                    f.insts.items[inst.a].imm_i64 = 1; // skip zero-init flag
                }
                // Dead store elimination: previous store to same slot in same block without read!
                if (unread_store.get(inst.a)) |prev_sid| {
                    f.insts.items[prev_sid].dead = true;
                    stats.dead_insts_removed += 1;
                }
                const stored_v = if (remap) |r| resolveRemap(r, inst.b) else inst.b;
                try known_val.put(inst.a, stored_v);
                try unread_store.put(inst.a, iid);
            } else if (inst.op == .load_local and inst.a != ir.NONE_VAL) {
                try seen_load.put(inst.a, true);
                _ = unread_store.remove(inst.a);
                if (known_val.get(inst.a)) |val| {
                    if (remap == null) {
                        const buf = try allocator.alloc(ir.ValueId, n);
                        @memset(buf, ir.NONE_VAL);
                        remap = buf;
                    }
                    remap.?[iid] = resolveRemap(remap.?, val);
                    has_block_remaps = true;
                    inst.dead = true;
                    stats.local_loads_forwarded += 1;
                } else {
                    try known_val.put(inst.a, iid);
                }
            }
        }
    }
    if (has_block_remaps) {
        if (remap) |r| applyValueRemap(f, r);
    }
}

// ============================================================================
// Pass 3: Box/Unbox Elimination
// ============================================================================

fn eliminateBoxUnbox(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    if (n == 0) return;
    var remap: ?[]ir.ValueId = null;
    defer if (remap) |r| allocator.free(r);

    for (f.insts.items) |*inst| {
        if (inst.dead or inst.a == ir.NONE_VAL) continue;
        const src_id = if (remap) |r| resolveRemap(r, inst.a) else inst.a;
        const src = f.insts.items[src_id];
        const match = (inst.op == .unbox_i64 and src.op == .box_i64) or
            (inst.op == .unbox_f64 and src.op == .box_f64) or
            (inst.op == .unbox_bool and src.op == .box_bool);
        if (match and src.a != ir.NONE_VAL) {
            if (remap == null) {
                const buf = try allocator.alloc(ir.ValueId, n);
                @memset(buf, ir.NONE_VAL);
                remap = buf;
            }
            const target = resolveRemap(remap.?, src.a);
            remap.?[inst.id] = target;
            inst.dead = true;
            stats.boxes_eliminated += 1;
        }
    }
    if (remap) |r| applyValueRemap(f, r);
}

// ============================================================================
// Pass 4: Complete Constant Folding, Algebraic Identities & Branch Folding
// ============================================================================

fn isExactF64Pow2(v: f64) bool {
    if (!std.math.isFinite(v) or v == 0.0) return false;
    const bits: u64 = @bitCast(v);
    const exp: u64 = (bits >> 52) & 0x7FF;
    const mant: u64 = bits & 0x000F_FFFF_FFFF_FFFF;
    // Normal power of 2 whose reciprocal (2046 - exp) is also normal (exp in 2..2044).
    return mant == 0 and exp >= 2 and exp <= 2044;
}

fn invertCmpOpcode(op: ir.Opcode) ?ir.Opcode {
    return switch (op) {
        .cmp_eq => .cmp_ne,
        .cmp_ne => .cmp_eq,
        .cmp_lt => .cmp_ge,
        .cmp_ge => .cmp_lt,
        .cmp_le => .cmp_gt,
        .cmp_gt => .cmp_le,
        else => null,
    };
}

fn swapCmpOpcode(op: ir.Opcode) ?ir.Opcode {
    return switch (op) {
        .cmp_eq => .cmp_eq,
        .cmp_ne => .cmp_ne,
        .cmp_lt => .cmp_gt,
        .cmp_le => .cmp_ge,
        .cmp_gt => .cmp_lt,
        .cmp_ge => .cmp_le,
        else => null,
    };
}

fn cmpToMask(op: ir.Opcode) ?u3 {
    return switch (op) {
        .cmp_lt => 0b001,
        .cmp_eq => 0b010,
        .cmp_le => 0b011,
        .cmp_gt => 0b100,
        .cmp_ne => 0b101,
        .cmp_ge => 0b110,
        else => null,
    };
}

fn maskToCmp(mask: u3) ?ir.Opcode {
    return switch (mask) {
        0b001 => .cmp_lt,
        0b010 => .cmp_eq,
        0b011 => .cmp_le,
        0b100 => .cmp_gt,
        0b101 => .cmp_ne,
        0b110 => .cmp_ge,
        else => null,
    };
}

fn isKnownNonNeg(f: *const ir.FunctionIr, vid: ir.ValueId, depth: u8) bool {
    if (depth >= 4 or vid == ir.NONE_VAL or vid >= f.insts.items.len) return false;
    const inst = f.insts.items[vid];
    if (inst.dead) return false;
    return switch (inst.op) {
        .const_i64 => inst.imm_i64 >= 0,
        .const_bool, .array_len, .str_len, .math_clz32,
        .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge,
        .str_eq, .str_ends_with => true,
        .bit_and => isKnownNonNeg(f, inst.a, depth + 1) or isKnownNonNeg(f, inst.b, depth + 1),
        .ushr => blk: {
            if (inst.b != ir.NONE_VAL and inst.b < f.insts.items.len) {
                const sh = f.insts.items[inst.b];
                if (sh.op == .const_i64 and sh.imm_i64 >= 1 and sh.imm_i64 <= 63) break :blk true;
            }
            break :blk false;
        },
        .select => isKnownNonNeg(f, inst.b, depth + 1) and isKnownNonNeg(f, inst.c, depth + 1),
        else => false,
    };
}

fn foldAndSimplify(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    if (n == 0) return;

    // Precompute def_block & block-local def_pos for safe dominance checks (e.g. reassociation).
    const def_block = try allocator.alloc(ir.BlockId, n);
    defer allocator.free(def_block);
    @memset(def_block, 0);
    const def_pos = try allocator.alloc(u32, n);
    defer allocator.free(def_pos);
    @memset(def_pos, 0);
    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        for (blk.insts.items, 0..) |iid, bi| {
            def_block[iid] = blk.id;
            def_pos[iid] = @intCast(bi);
        }
    }

    var remap: ?[]ir.ValueId = null;
    defer if (remap) |r| allocator.free(r);

    const recordRemap = struct {
        fn set(alloc: std.mem.Allocator, rm: *?[]ir.ValueId, count: usize, old_v: ir.ValueId, new_v: ir.ValueId) !void {
            if (rm.* == null) {
                const buf = try alloc.alloc(ir.ValueId, count);
                @memset(buf, ir.NONE_VAL);
                rm.* = buf;
            }
            rm.*.?[old_v] = resolveRemap(rm.*.?, new_v);
        }
    }.set;

    var idx: usize = 0;
    while (idx < n) : (idx += 1) {
        const inst = &f.insts.items[idx];
        if (inst.dead) continue;
        // Resolve already-remapped operands on the fly so cascading folds work in 1 O(I) pass!
        if (remap) |r| {
            if (inst.a != ir.NONE_VAL) inst.a = resolveRemap(r, inst.a);
            if (inst.b != ir.NONE_VAL) inst.b = resolveRemap(r, inst.b);
            if (inst.c != ir.NONE_VAL) inst.c = resolveRemap(r, inst.c);
        }

        // Constant branch folding: `br_if(const_bool)` -> `br`.
        if (inst.op == .br_if and inst.a != ir.NONE_VAL) {
            const c = f.insts.items[inst.a];
            if (c.op == .const_bool or c.op == .const_i64) {
                const target = if (c.imm_i64 != 0) inst.target_block else inst.else_block;
                inst.op = .br;
                inst.a = ir.NONE_VAL;
                inst.target_block = target;
                inst.else_block = 0;
                stats.branches_folded += 1;
                continue;
            }
            // Eliminate redundant `!cond` (`cmp_eq(bool, 0)` / `cmp_ne(bool, 0)`) feeding `br_if`!
            if ((c.op == .cmp_eq or c.op == .cmp_ne) and c.a != ir.NONE_VAL and c.b != ir.NONE_VAL and
                f.insts.items[c.a].ty == .bool_t and
                (f.insts.items[c.b].op == .const_i64 or f.insts.items[c.b].op == .const_bool) and
                f.insts.items[c.b].imm_i64 == 0)
            {
                inst.a = c.a;
                if (c.op == .cmp_eq) {
                    const tmp_bb = inst.target_block;
                    inst.target_block = inst.else_block;
                    inst.else_block = tmp_bb;
                }
                stats.algebraic_simplified += 1;
                continue;
            }
        }

        // Branchless `select` simplification (including min/max, negated-bool swap & bool-identity recognition!).
        if (inst.op == .select and inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.c != ir.NONE_VAL) {
            if (inst.b == inst.c) {
                try recordRemap(allocator, &remap, n, inst.id, inst.b);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            const cond = f.insts.items[inst.a];
            if (cond.op == .const_bool or cond.op == .const_i64) {
                try recordRemap(allocator, &remap, n, inst.id, if (cond.imm_i64 != 0) inst.b else inst.c);
                inst.dead = true;
                stats.constants_folded += 1;
                continue;
            }
            // `!bool ? a : b` (`select(cmp_eq(b, 0), a, b)`) -> `select(b, b_arm, a_arm)`!
            if ((cond.op == .cmp_eq or cond.op == .cmp_ne) and cond.a != ir.NONE_VAL and cond.b != ir.NONE_VAL and
                f.insts.items[cond.a].ty == .bool_t and
                (f.insts.items[cond.b].op == .const_i64 or f.insts.items[cond.b].op == .const_bool) and
                f.insts.items[cond.b].imm_i64 == 0)
            {
                inst.a = cond.a;
                if (cond.op == .cmp_eq) {
                    const tmp_v = inst.b;
                    inst.b = inst.c;
                    inst.c = tmp_v;
                }
                stats.algebraic_simplified += 1;
                continue;
            }
            // Nested duplicate-condition pruning:
            //   `c ? (c ? a : b) : d` -> `c ? a : d`
            //   `c ? a : (c ? b : d)` -> `c ? a : d`
            {
                const b_inst = f.insts.items[inst.b];
                if (b_inst.op == .select and b_inst.a == inst.a and b_inst.b != ir.NONE_VAL) {
                    inst.b = b_inst.b;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                const c_inst = f.insts.items[inst.c];
                if (c_inst.op == .select and c_inst.a == inst.a and c_inst.c != ir.NONE_VAL) {
                    inst.c = c_inst.c;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            // `cond ? 1 : 0` when `cond` is already `bool_t` and result is `bool_t` -> `cond`,
            // and `cond ? 0 : 1` when `cond` is a non-FP comparison -> inverted comparison!
            if (inst.ty == .bool_t and cond.ty == .bool_t) {
                const bi = f.insts.items[inst.b];
                const ci = f.insts.items[inst.c];
                if ((bi.op == .const_i64 or bi.op == .const_bool) and bi.imm_i64 == 1 and
                    (ci.op == .const_i64 or ci.op == .const_bool) and ci.imm_i64 == 0)
                {
                    try recordRemap(allocator, &remap, n, inst.id, inst.a);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if ((bi.op == .const_i64 or bi.op == .const_bool) and bi.imm_i64 == 0 and
                    (ci.op == .const_i64 or ci.op == .const_bool) and ci.imm_i64 == 1)
                {
                    if (invertCmpOpcode(cond.op)) |inv_op| {
                        if (cond.a != ir.NONE_VAL and cond.b != ir.NONE_VAL and
                            f.insts.items[cond.a].ty != .f64_t and f.insts.items[cond.b].ty != .f64_t)
                        {
                            inst.op = inv_op;
                            inst.a = cond.a;
                            inst.b = cond.b;
                            inst.c = ir.NONE_VAL;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                    }
                }
                // Boolean select canonicalization (unlocks comparison combining & saves cmp+csel!):
                //   `select(c, true, d)`  -> `c | d`
                //   `select(c, d, false)` -> `c & d`
                if ((bi.op == .const_i64 or bi.op == .const_bool) and bi.imm_i64 == 1 and ci.ty == .bool_t) {
                    inst.op = .bit_or;
                    inst.b = inst.c;
                    inst.c = ir.NONE_VAL;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if ((ci.op == .const_i64 or ci.op == .const_bool) and ci.imm_i64 == 0 and bi.ty == .bool_t) {
                    inst.op = .bit_and;
                    inst.c = ir.NONE_VAL;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            // Integer min/max & abs idiom recognition:
            //   `a < b ? a : b` -> `math_min(a, b)`, `a > b ? a : b` -> `math_max(a, b)`
            //   `x < 0 ? -x : x` / `x <= 0 ? -x : x` / `x >= 0 ? x : -x` / `x > 0 ? x : -x` -> `math_abs(x)`!
            if (inst.ty == .i64_t and cond.a != ir.NONE_VAL and cond.b != ir.NONE_VAL and
                f.insts.items[cond.a].ty == .i64_t and f.insts.items[cond.b].ty == .i64_t)
            {
                if (f.insts.items[cond.b].op == .const_i64 and f.insts.items[cond.b].imm_i64 == 0) {
                    const x_id = cond.a;
                    const bi = f.insts.items[inst.b];
                    const ci = f.insts.items[inst.c];
                    const neg_in_then = (cond.op == .cmp_lt or cond.op == .cmp_le) and bi.op == .neg_i64 and bi.a == x_id and inst.c == x_id;
                    const neg_in_else = (cond.op == .cmp_gt or cond.op == .cmp_ge) and ci.op == .neg_i64 and ci.a == x_id and inst.b == x_id;
                    if (neg_in_then or neg_in_else) {
                        inst.op = .math_abs;
                        inst.a = x_id;
                        inst.b = ir.NONE_VAL;
                        inst.c = ir.NONE_VAL;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                }
                const sameVal = struct {
                    fn eq(func: *const ir.FunctionIr, u: ir.ValueId, v: ir.ValueId) bool {
                        if (u == v) return true;
                        return func.insts.items[u].op == .const_i64 and func.insts.items[v].op == .const_i64 and
                            func.insts.items[u].imm_i64 == func.insts.items[v].imm_i64;
                    }
                }.eq;
                if ((cond.op == .cmp_eq and sameVal(f, cond.a, inst.c) and sameVal(f, cond.b, inst.b)) or
                    (cond.op == .cmp_ne and sameVal(f, cond.a, inst.b) and sameVal(f, cond.b, inst.c)))
                {
                    // `a == b ? b : a -> a`, `a != b ? a : b -> a`!
                    try recordRemap(allocator, &remap, n, inst.id, cond.a);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if ((cond.op == .cmp_lt or cond.op == .cmp_le) and sameVal(f, cond.a, inst.b) and sameVal(f, cond.b, inst.c)) {
                    inst.op = .math_min;
                    inst.a = cond.a;
                    inst.b = cond.b;
                    inst.c = ir.NONE_VAL;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if ((cond.op == .cmp_gt or cond.op == .cmp_ge) and sameVal(f, cond.a, inst.b) and sameVal(f, cond.b, inst.c)) {
                    inst.op = .math_max;
                    inst.a = cond.a;
                    inst.b = cond.b;
                    inst.c = ir.NONE_VAL;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if ((cond.op == .cmp_lt or cond.op == .cmp_le) and sameVal(f, cond.a, inst.c) and sameVal(f, cond.b, inst.b)) {
                    inst.op = .math_max;
                    inst.a = cond.a;
                    inst.b = cond.b;
                    inst.c = ir.NONE_VAL;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if ((cond.op == .cmp_gt or cond.op == .cmp_ge) and sameVal(f, cond.a, inst.c) and sameVal(f, cond.b, inst.b)) {
                    inst.op = .math_min;
                    inst.a = cond.a;
                    inst.b = cond.b;
                    inst.c = ir.NONE_VAL;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
        }

        // Unary constant folding & double-op simplification.
        if (inst.a != ir.NONE_VAL and inst.b == ir.NONE_VAL) {
            const src = f.insts.items[inst.a];
            switch (inst.op) {
                .neg_i64 => {
                    if (src.op == .const_i64) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.imm_i64 = -%src.imm_i64;
                        stats.constants_folded += 1;
                    } else if (src.op == .neg_i64 and src.a != ir.NONE_VAL) {
                        try recordRemap(allocator, &remap, n, inst.id, src.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                    } else if (src.op == .sub_i64 and src.a != ir.NONE_VAL and src.b != ir.NONE_VAL) {
                        // Exact in 64-bit two's complement: `-(a - b) === b - a`!
                        inst.op = .sub_i64;
                        inst.a = src.b;
                        inst.b = src.a;
                        stats.algebraic_simplified += 1;
                    } else if (src.op == .bit_not and src.a != ir.NONE_VAL and f.blocks.items.len > 0) {
                        // Exact in 64-bit two's complement: `-(~x) === x + 1`!
                        const base_x = src.a;
                        const c1_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = c1_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, c1_id);
                        f.insts.items[idx].op = .add_i64;
                        f.insts.items[idx].a = base_x;
                        f.insts.items[idx].b = c1_id;
                        stats.algebraic_simplified += 1;
                    } else if (src.op == .mul_i64 and src.a != ir.NONE_VAL and src.b != ir.NONE_VAL and
                        f.insts.items[src.b].op == .const_i64 and f.insts.items[src.b].imm_i64 != std.math.minInt(i64) and f.blocks.items.len > 0)
                    {
                        // Exact in 64-bit two's complement: `-(x * c) === x * (-c)`!
                        const base_x = src.a;
                        const neg_c = -f.insts.items[src.b].imm_i64;
                        const nc_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = nc_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = neg_c });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, nc_id);
                        f.insts.items[idx].op = .mul_i64;
                        f.insts.items[idx].a = base_x;
                        f.insts.items[idx].b = nc_id;
                        stats.algebraic_simplified += 1;
                    }
                },
                .bit_not => {
                    if (src.op == .const_i64) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.imm_i64 = ~src.imm_i64;
                        stats.constants_folded += 1;
                    } else if (src.op == .bit_not and src.a != ir.NONE_VAL) {
                        try recordRemap(allocator, &remap, n, inst.id, src.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                    } else if (src.op == .neg_i64 and src.a != ir.NONE_VAL and f.blocks.items.len > 0) {
                        // Exact in 64-bit two's complement: `~(-x) === x - 1`!
                        const base_x = src.a;
                        const c1_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = c1_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, c1_id);
                        f.insts.items[idx].op = .sub_i64;
                        f.insts.items[idx].a = base_x;
                        f.insts.items[idx].b = c1_id;
                        stats.algebraic_simplified += 1;
                    } else if (src.op == .bit_xor and src.a != ir.NONE_VAL and src.b != ir.NONE_VAL and f.insts.items[src.b].op == .const_i64 and f.blocks.items.len > 0) {
                        // Exact bitwise folding: `~(x ^ c) === x ^ (~c)`!
                        const base_x = src.a;
                        const inv_c = ~f.insts.items[src.b].imm_i64;
                        const nc_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = nc_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = inv_c });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, nc_id);
                        f.insts.items[idx].op = .bit_xor;
                        f.insts.items[idx].a = base_x;
                        f.insts.items[idx].b = nc_id;
                        stats.algebraic_simplified += 1;
                    } else if ((src.op == .bit_and or src.op == .bit_or) and src.a != ir.NONE_VAL and src.b != ir.NONE_VAL) {
                        // De Morgan's complement collapsing:
                        //   `~((~x) & (~y)) -> x | y`, `~((~x) | (~y)) -> x & y`
                        //   `~((~x) & c) -> x | (~c)`, `~((~x) | c) -> x & (~c)`
                        const sa = f.insts.items[src.a];
                        const sb = f.insts.items[src.b];
                        const dual_op: ir.Opcode = if (src.op == .bit_and) .bit_or else .bit_and;
                        if (sa.op == .bit_not and sb.op == .bit_not and sa.a != ir.NONE_VAL and sb.a != ir.NONE_VAL) {
                            inst.op = dual_op;
                            inst.a = sa.a;
                            inst.b = sb.a;
                            stats.algebraic_simplified += 1;
                        } else if (sa.op == .bit_not and sa.a != ir.NONE_VAL and sb.op == .const_i64 and f.blocks.items.len > 0) {
                            const base_x = sa.a;
                            const inv_c = ~sb.imm_i64;
                            const nc_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = nc_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = inv_c });
                            const bb0 = &f.blocks.items[0].insts;
                            var insert_at: usize = 0;
                            while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                            try bb0.insert(f.allocator, insert_at, nc_id);
                            f.insts.items[idx].op = dual_op;
                            f.insts.items[idx].a = base_x;
                            f.insts.items[idx].b = nc_id;
                            stats.algebraic_simplified += 1;
                        } else if (sb.op == .bit_not and sb.a != ir.NONE_VAL and sa.op == .const_i64 and f.blocks.items.len > 0) {
                            const base_x = sb.a;
                            const inv_c = ~sa.imm_i64;
                            const nc_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = nc_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = inv_c });
                            const bb0 = &f.blocks.items[0].insts;
                            var insert_at: usize = 0;
                            while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                            try bb0.insert(f.allocator, insert_at, nc_id);
                            f.insts.items[idx].op = dual_op;
                            f.insts.items[idx].a = base_x;
                            f.insts.items[idx].b = nc_id;
                            stats.algebraic_simplified += 1;
                        }
                    }
                },
                .neg_f64 => {
                    if (src.op == .const_f64) {
                        inst.op = .const_f64;
                        inst.ty = .f64_t;
                        inst.a = ir.NONE_VAL;
                        inst.imm_f64 = -src.imm_f64;
                        stats.constants_folded += 1;
                    } else if (src.op == .neg_f64 and src.a != ir.NONE_VAL) {
                        try recordRemap(allocator, &remap, n, inst.id, src.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                    } else if ((src.op == .mul_f64 or src.op == .div_f64) and src.a != ir.NONE_VAL and src.b != ir.NONE_VAL and
                        f.insts.items[src.b].op == .const_f64 and f.blocks.items.len > 0)
                    {
                        // IEEE-754 exact: `-(fx * c) === fx * (-c)` and `-(fx / c) === fx / (-c)`!
                        const base_x = src.a;
                        const src_op = src.op;
                        const neg_c = -f.insts.items[src.b].imm_f64;
                        const nc_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = nc_id, .op = .const_f64, .ty = .f64_t, .imm_f64 = neg_c });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, nc_id);
                        f.insts.items[idx].op = src_op;
                        f.insts.items[idx].a = base_x;
                        f.insts.items[idx].b = nc_id;
                        stats.algebraic_simplified += 1;
                    }
                },
                .i64_to_f64 => {
                    if (src.op == .const_i64) {
                        inst.op = .const_f64;
                        inst.ty = .f64_t;
                        inst.a = ir.NONE_VAL;
                        inst.imm_f64 = @floatFromInt(src.imm_i64);
                        stats.constants_folded += 1;
                    }
                },
                .f64_to_i64 => {
                    if (src.op == .const_f64 and std.math.isFinite(src.imm_f64) and src.imm_f64 >= -9223372036854775808.0 and src.imm_f64 < 9223372036854774784.0) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.imm_i64 = @intFromFloat(@trunc(src.imm_f64));
                        stats.constants_folded += 1;
                    }
                },
                .math_abs => {
                    if (src.op == .const_f64) {
                        inst.imm_f64 = @abs(src.imm_f64);
                        inst.op = .const_f64;
                        inst.ty = .f64_t;
                        inst.a = ir.NONE_VAL;
                        stats.constants_folded += 1;
                    } else if (src.op == .const_i64 and src.imm_i64 != std.math.minInt(i64)) {
                        inst.imm_i64 = if (src.imm_i64 < 0) -src.imm_i64 else src.imm_i64;
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        stats.constants_folded += 1;
                    } else if (src.op == .math_abs and inst.ty == src.ty) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                    } else if (src.op == .neg_f64 and inst.ty == .f64_t and src.a != ir.NONE_VAL) {
                        // IEEE-754 exact: `Math.abs(-x) === Math.abs(x)`!
                        inst.a = src.a;
                        stats.algebraic_simplified += 1;
                    } else if (src.op == .neg_i64 and inst.ty == .i64_t and src.a != ir.NONE_VAL) {
                        // Exact in 64-bit two's complement (including INT64_MIN): `abs(-x) === abs(x)`!
                        inst.a = src.a;
                        stats.algebraic_simplified += 1;
                    }
                },
                .math_sqrt, .math_floor, .math_ceil, .math_trunc, .math_round, .math_sin, .math_cos, .math_tan, .math_exp, .math_log, .math_log2, .math_log10, .math_fround, .math_cbrt, .math_expm1, .math_log1p => {
                    if ((inst.op == .math_floor or inst.op == .math_ceil or inst.op == .math_trunc or inst.op == .math_round) and src.op == .i64_to_f64) {
                        // Every integer converted to f64 is already integral (exact for all i64 values)!
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                    } else if ((inst.op == .math_floor or inst.op == .math_ceil or inst.op == .math_trunc or inst.op == .math_round) and
                        (src.op == .math_floor or src.op == .math_ceil or src.op == .math_trunc or src.op == .math_round))
                    {
                        // Cross-rounding idempotence: any rounding op on an already-rounded float is the identity (preserves -0.0/±Inf/NaN)!
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                    } else if (inst.op == .math_fround and src.op == .math_fround) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                    } else if (src.op == .const_f64) {
                        inst.imm_f64 = switch (inst.op) {
                            .math_sqrt => @sqrt(src.imm_f64),
                            .math_floor => @floor(src.imm_f64),
                            .math_ceil => @ceil(src.imm_f64),
                            .math_trunc => @trunc(src.imm_f64),
                            .math_round => blk: {
                                const x = src.imm_f64;
                                if (!std.math.isFinite(x) or x == 0.0) break :blk x;
                                if (x >= -0.5 and x < 0.0) break :blk -0.0;
                                if (x == 0.49999999999999994) break :blk 0.0;
                                if (@abs(x) >= 4503599627370496.0) break :blk x;
                                break :blk @floor(x + 0.5);
                            },
                            .math_sin => @sin(src.imm_f64),
                            .math_cos => @cos(src.imm_f64),
                            .math_tan => @tan(src.imm_f64),
                            .math_exp => @exp(src.imm_f64),
                            .math_log => @log(src.imm_f64),
                            .math_log2 => @log2(src.imm_f64),
                            .math_log10 => @log10(src.imm_f64),
                            .math_fround => @as(f64, @floatCast(@as(f32, @floatCast(src.imm_f64)))),
                            .math_cbrt => std.math.cbrt(src.imm_f64),
                            .math_expm1 => std.math.expm1(src.imm_f64),
                            .math_log1p => std.math.log1p(src.imm_f64),
                            else => unreachable,
                        };
                        inst.op = .const_f64;
                        inst.ty = .f64_t;
                        inst.a = ir.NONE_VAL;
                        stats.constants_folded += 1;
                    }
                },
                .math_clz32 => {
                    if (src.op == .const_i64) {
                        const u: u32 = @truncate(@as(u64, @bitCast(src.imm_i64)));
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.imm_i64 = @clz(u);
                        stats.constants_folded += 1;
                    }
                },
                else => {},
            }
            continue;
        }

        if (inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL) continue;
        const lhs = f.insts.items[inst.a];
        const rhs = f.insts.items[inst.b];

        // 1. Both operands integer constants
        if ((lhs.op == .const_i64 or lhs.op == .const_bool) and (rhs.op == .const_i64 or rhs.op == .const_bool)) {
            const a = lhs.imm_i64;
            const b = rhs.imm_i64;
            const folded_i: ?i64 = switch (inst.op) {
                .add_i64 => a +% b,
                .sub_i64 => a -% b,
                .mul_i64 => a *% b,
                .div_i64 => if (b != 0 and !(a == std.math.minInt(i64) and b == -1)) @divTrunc(a, b) else null,
                .mod_i64 => if (b != 0 and !(a == std.math.minInt(i64) and b == -1)) @rem(a, b) else null,
                .bit_and => a & b,
                .bit_or => a | b,
                .bit_xor => a ^ b,
                .shl => a << @as(u6, @truncate(@as(u64, @bitCast(b)))),
                .shr => a >> @as(u6, @truncate(@as(u64, @bitCast(b)))),
                .ushr => @bitCast(@as(u64, @bitCast(a)) >> @as(u6, @truncate(@as(u64, @bitCast(b))))),
                .math_min => @min(a, b),
                .math_max => @max(a, b),
                .math_imul => blk: {
                    const a32: i32 = @truncate(a);
                    const b32: i32 = @truncate(b);
                    break :blk @as(i64, a32 *% b32);
                },
                else => null,
            };
            if (folded_i) |v| {
                inst.op = .const_i64;
                inst.ty = .i64_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = v;
                stats.constants_folded += 1;
                continue;
            }
            const folded_b: ?bool = switch (inst.op) {
                .cmp_eq => a == b,
                .cmp_ne => a != b,
                .cmp_lt => a < b,
                .cmp_le => a <= b,
                .cmp_gt => a > b,
                .cmp_ge => a >= b,
                else => null,
            };
            if (folded_b) |bv| {
                inst.op = .const_bool;
                inst.ty = .bool_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = if (bv) 1 else 0;
                stats.constants_folded += 1;
                continue;
            }
        } else if (lhs.op == .const_f64 and rhs.op == .const_f64) {
            const a = lhs.imm_f64;
            const b = rhs.imm_f64;
            const folded_f: ?f64 = switch (inst.op) {
                .add_f64 => a + b,
                .sub_f64 => a - b,
                .mul_f64 => a * b,
                .div_f64 => a / b,
                .mod_f64 => if (b != 0.0) @rem(a, b) else std.math.nan(f64),
                .math_min => if (std.math.isNan(a) or std.math.isNan(b))
                    std.math.nan(f64)
                else if (a == 0.0 and b == 0.0)
                    (if (std.math.signbit(a) or std.math.signbit(b)) -0.0 else 0.0)
                else
                    @min(a, b),
                .math_max => if (std.math.isNan(a) or std.math.isNan(b))
                    std.math.nan(f64)
                else if (a == 0.0 and b == 0.0)
                    (if (!std.math.signbit(a) or !std.math.signbit(b)) 0.0 else -0.0)
                else
                    @max(a, b),
                .math_pow => if (b == 0.0)
                    1.0
                else if (std.math.isNan(b))
                    std.math.nan(f64)
                else if (@abs(a) == 1.0 and std.math.isInf(b))
                    std.math.nan(f64)
                else
                    std.math.pow(f64, a, b),
                else => null,
            };
            if (folded_f) |v| {
                inst.op = .const_f64;
                inst.ty = .f64_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_f64 = v;
                stats.constants_folded += 1;
                continue;
            }
            const folded_fb: ?bool = switch (inst.op) {
                .cmp_eq => a == b,
                .cmp_ne => a != b,
                .cmp_lt => a < b,
                .cmp_le => a <= b,
                .cmp_gt => a > b,
                .cmp_ge => a >= b,
                else => null,
            };
            if (folded_fb) |bv| {
                inst.op = .const_bool;
                inst.ty = .bool_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = if (bv) 1 else 0;
                stats.constants_folded += 1;
                continue;
            }
        }

        // 1b. Associative `add_i64` reassociation for dual-`madd` (`acc + (a*b + c*d) -> (acc + a*b) + c*d`).
        // Safety: `acc` MUST be defined strictly before `rhs` (same block earlier or dominating bb0) AND
        // `rhs` MUST have exactly 1 use across both instruction operands AND `call_args`!
        if (inst.op == .add_i64 and rhs.op == .add_i64 and
            rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
            f.insts.items[rhs.a].op == .mul_i64 and f.insts.items[rhs.b].op == .mul_i64)
        {
            const acc = inst.a;
            const rhs_id = inst.b;
            const acc_dominates_rhs = acc < n and rhs_id < n and
                ((def_block[acc] == def_block[rhs_id] and def_pos[acc] < def_pos[rhs_id]) or
                    (def_block[acc] == 0 and def_block[rhs_id] != 0));
            if (acc_dominates_rhs) {
                var rhs_uses: u32 = 0;
                for (f.insts.items) |u| {
                    if (u.dead) continue;
                    if (u.a == rhs_id) rhs_uses += 1;
                    if (u.b == rhs_id) rhs_uses += 1;
                    if (u.c == rhs_id) rhs_uses += 1;
                }
                for (f.call_args.items) |av| {
                    if (av == rhs_id) rhs_uses += 1;
                }
                if (rhs_uses == 1) {
                    const m1 = rhs.a;
                    const m2 = rhs.b;
                    f.insts.items[rhs_id].a = acc;
                    f.insts.items[rhs_id].b = m1;
                    inst.a = rhs_id;
                    inst.b = m2;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
        }

        // 1c. Negated-comparison & boolean identity simplification.
        if (lhs.ty == .bool_t and (rhs.op == .const_i64 or rhs.op == .const_bool)) {
            if ((inst.op == .cmp_eq and rhs.imm_i64 == 1) or (inst.op == .cmp_ne and rhs.imm_i64 == 0)) {
                try recordRemap(allocator, &remap, n, inst.id, inst.a);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and rhs.imm_i64 != 0 and rhs.imm_i64 != 1) {
                const is_ne = (inst.op == .cmp_ne);
                inst.op = .const_bool;
                inst.ty = .bool_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = if (is_ne) 1 else 0;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (inst.op == .cmp_ne and rhs.imm_i64 == 1) {
                if (invertCmpOpcode(lhs.op)) |inv_op| {
                    const lhs_is_fp = (lhs.a != ir.NONE_VAL and f.insts.items[lhs.a].ty == .f64_t) or
                        (lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].ty == .f64_t);
                    if (!lhs_is_fp or lhs.op == .cmp_eq or lhs.op == .cmp_ne) {
                        inst.op = inv_op;
                        inst.a = lhs.a;
                        inst.b = lhs.b;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                }
            }
        }
        if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and rhs.op == .const_i64 and rhs.imm_i64 == 0) {
            if (invertCmpOpcode(lhs.op)) |inv_op| {
                const lhs_is_fp = (lhs.a != ir.NONE_VAL and f.insts.items[lhs.a].ty == .f64_t) or
                    (lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].ty == .f64_t);
                if (!lhs_is_fp or inst.op == .cmp_ne or lhs.op == .cmp_eq or lhs.op == .cmp_ne) {
                    inst.op = if (inst.op == .cmp_eq) inv_op else lhs.op;
                    inst.a = lhs.a;
                    inst.b = lhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
        }
        if (lhs.op == .const_i64 and rhs.op == .const_i64 and inst.op == .math_imul) {
            const a32: i32 = @truncate(lhs.imm_i64);
            const b32: i32 = @truncate(rhs.imm_i64);
            inst.op = .const_i64;
            inst.ty = .i64_t;
            inst.a = ir.NONE_VAL;
            inst.b = ir.NONE_VAL;
            inst.imm_i64 = @as(i64, a32 *% b32);
            stats.constants_folded += 1;
            continue;
        }
        // 1d. Negation-canceling arithmetic (`x + (-y) -> x - y`, `x - (-y) -> x + y`, `(-x)*(-y) -> x*y`,
        // IEEE-754 float `x + (-y) -> x - y`, `x - (-y) -> x + y`, `(-x)*(-y) -> x*y`, `(-x)/(-y) -> x/y`),
        // zero-diff/xor cmp (`(a - b) == 0 -> a == b`, `(a ^ b) == 0 -> a == b`),
        // bijection-preserving comparisons (`(-a) == (-b) -> a == b`, `(~a) < (~b) -> a > b`, `(x+a) == (x+b) -> a == b`),
        // non-negative zero bounds (`nonneg < 0 -> false`, `nonneg >= 0 -> true`),
        // and De Morgan negated integer comparison (`!(a < b) -> a >= b`, `!(a == b) -> a != b`).
        if ((inst.op == .add_i64 or inst.op == .sub_i64) and rhs.op == .neg_i64 and rhs.a != ir.NONE_VAL) {
            inst.op = if (inst.op == .add_i64) .sub_i64 else .add_i64;
            inst.b = rhs.a;
            stats.algebraic_simplified += 1;
            continue;
        }
        if (inst.op == .add_i64 and lhs.op == .neg_i64 and lhs.a != ir.NONE_VAL) {
            inst.op = .sub_i64;
            inst.a = inst.b;
            inst.b = lhs.a;
            stats.algebraic_simplified += 1;
            continue;
        }
        // IEEE-754 exact double-negation subtraction flip: `(-a) - (-b) === b - a` (all finite, ±0, ±Inf, NaN)!
        if (inst.op == .sub_f64 and lhs.op == .neg_f64 and rhs.op == .neg_f64 and lhs.a != ir.NONE_VAL and rhs.a != ir.NONE_VAL) {
            inst.a = rhs.a;
            inst.b = lhs.a;
            stats.algebraic_simplified += 1;
            continue;
        }
        if ((inst.op == .add_f64 or inst.op == .sub_f64) and rhs.op == .neg_f64 and rhs.a != ir.NONE_VAL) {
            inst.op = if (inst.op == .add_f64) .sub_f64 else .add_f64;
            inst.b = rhs.a;
            stats.algebraic_simplified += 1;
            continue;
        }
        if (inst.op == .add_f64 and lhs.op == .neg_f64 and lhs.a != ir.NONE_VAL) {
            inst.op = .sub_f64;
            inst.a = inst.b;
            inst.b = lhs.a;
            stats.algebraic_simplified += 1;
            continue;
        }
        if (inst.op == .mul_i64 and lhs.op == .neg_i64 and rhs.op == .neg_i64 and lhs.a != ir.NONE_VAL and rhs.a != ir.NONE_VAL) {
            inst.a = lhs.a;
            inst.b = rhs.a;
            stats.algebraic_simplified += 1;
            continue;
        }
        if ((inst.op == .mul_f64 or inst.op == .div_f64) and lhs.op == .neg_f64 and rhs.op == .neg_f64 and lhs.a != ir.NONE_VAL and rhs.a != ir.NONE_VAL) {
            inst.a = lhs.a;
            inst.b = rhs.a;
            stats.algebraic_simplified += 1;
            continue;
        }
        if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and lhs.ty != .f64_t and rhs.ty != .f64_t) {
            if (lhs.op == .neg_i64 and rhs.op == .neg_i64 and lhs.a != ir.NONE_VAL and rhs.a != ir.NONE_VAL) {
                inst.a = lhs.a;
                inst.b = rhs.a;
                stats.algebraic_simplified += 1;
                continue;
            }
            if ((lhs.op == .add_i64 or lhs.op == .bit_xor) and rhs.op == lhs.op and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL)
            {
                if (lhs.a == rhs.a) {
                    inst.a = lhs.b;
                    inst.b = rhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (lhs.a == rhs.b) {
                    inst.a = lhs.b;
                    inst.b = rhs.a;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (lhs.b == rhs.a) {
                    inst.a = lhs.a;
                    inst.b = rhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (lhs.b == rhs.b) {
                    inst.a = lhs.a;
                    inst.b = rhs.a;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            if (lhs.op == .sub_i64 and rhs.op == .sub_i64 and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL)
            {
                if (lhs.a == rhs.a) {
                    inst.a = lhs.b;
                    inst.b = rhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (lhs.b == rhs.b) {
                    inst.a = lhs.a;
                    inst.b = rhs.a;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            // Invertible odd-multiply equality cancellation in Z/2^64Z:
            //   `(a * odd_c) == (b * odd_c) -> a == b` (and `!=`).
            if (lhs.op == .mul_i64 and rhs.op == .mul_i64 and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
                f.insts.items[lhs.b].op == .const_i64 and f.insts.items[rhs.b].op == .const_i64 and
                f.insts.items[lhs.b].imm_i64 == f.insts.items[rhs.b].imm_i64 and
                (f.insts.items[lhs.b].imm_i64 & 1) != 0)
            {
                inst.a = lhs.a;
                inst.b = rhs.a;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        if (lhs.op == .bit_not and rhs.op == .bit_not and lhs.a != ir.NONE_VAL and rhs.a != ir.NONE_VAL) {
            if (swapCmpOpcode(inst.op)) |swapped| {
                // `~x = -x - 1` is a strictly order-reversing bijection on all 64-bit signed integers!
                inst.op = swapped;
                inst.a = lhs.a;
                inst.b = rhs.a;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // IEEE-754 exact negated float comparison flip: `(-a) < (-b) === b < a` (exact for finite, ±0, ±Inf, NaN)!
        if (lhs.op == .neg_f64 and rhs.op == .neg_f64 and lhs.a != ir.NONE_VAL and rhs.a != ir.NONE_VAL) {
            if (swapCmpOpcode(inst.op)) |swapped| {
                inst.op = swapped;
                inst.a = lhs.a;
                inst.b = rhs.a;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // `Math.abs(x) == 0` -> `x == 0`, `Math.abs(x) != 0` -> `x != 0` (exact for all i64 & IEEE-754 f64 including -0, NaN, MIN_INT)!
        if (inst.op == .cmp_eq or inst.op == .cmp_ne) {
            const rhs_is_zero = (rhs.op == .const_i64 and rhs.imm_i64 == 0) or (rhs.op == .const_f64 and rhs.imm_f64 == 0.0);
            const lhs_is_zero = (lhs.op == .const_i64 and lhs.imm_i64 == 0) or (lhs.op == .const_f64 and lhs.imm_f64 == 0.0);
            if (lhs.op == .math_abs and lhs.a != ir.NONE_VAL and rhs_is_zero) {
                inst.a = lhs.a;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (rhs.op == .math_abs and rhs.a != ir.NONE_VAL and lhs_is_zero) {
                inst.b = rhs.a;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // IEEE-754 NaN-safe float abs non-negativity: `Math.abs(x) < 0.0 -> false`, `0.0 > Math.abs(x) -> false`!
        if ((inst.op == .cmp_lt and lhs.op == .math_abs and lhs.ty == .f64_t and rhs.op == .const_f64 and rhs.imm_f64 == 0.0) or
            (inst.op == .cmp_gt and rhs.op == .math_abs and rhs.ty == .f64_t and lhs.op == .const_f64 and lhs.imm_f64 == 0.0))
        {
            inst.op = .const_bool;
            inst.ty = .bool_t;
            inst.a = ir.NONE_VAL;
            inst.b = ir.NONE_VAL;
            inst.imm_i64 = 0;
            stats.algebraic_simplified += 1;
            continue;
        }
        // Same-variable range comparison combining (`(x >= c1) & (x <= c2)`, `(x < c1) | (x > c2)`, `(x > c1) & (x < c2)`):
        if ((inst.op == .bit_and or inst.op == .bit_or) and
            lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
            lhs.a == rhs.a and f.insts.items[lhs.a].ty != .f64_t and
            f.insts.items[lhs.b].op == .const_i64 and f.insts.items[rhs.b].op == .const_i64)
        {
            const lc = f.insts.items[lhs.b].imm_i64;
            const rc = f.insts.items[rhs.b].imm_i64;
            if (inst.op == .bit_and and ((lhs.op == .cmp_ge and rhs.op == .cmp_le) or (lhs.op == .cmp_le and rhs.op == .cmp_ge))) {
                const lo = if (lhs.op == .cmp_ge) lc else rc;
                const hi = if (lhs.op == .cmp_ge) rc else lc;
                const lo_id = if (lhs.op == .cmp_ge) lhs.b else rhs.b;
                if (lo > hi) {
                    inst.op = .const_bool;
                    inst.ty = .bool_t;
                    inst.a = ir.NONE_VAL;
                    inst.b = ir.NONE_VAL;
                    inst.imm_i64 = 0;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (lo == hi) {
                    inst.op = .cmp_eq;
                    inst.ty = .bool_t;
                    inst.a = lhs.a;
                    inst.b = lo_id;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            if (inst.op == .bit_and and ((lhs.op == .cmp_gt and rhs.op == .cmp_lt) or (lhs.op == .cmp_lt and rhs.op == .cmp_gt))) {
                const lo = if (lhs.op == .cmp_gt) lc else rc;
                const hi = if (lhs.op == .cmp_gt) rc else lc;
                if (lo == std.math.maxInt(i64) or lo + 1 >= hi) {
                    inst.op = .const_bool;
                    inst.ty = .bool_t;
                    inst.a = ir.NONE_VAL;
                    inst.b = ir.NONE_VAL;
                    inst.imm_i64 = 0;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            if (inst.op == .bit_or and ((lhs.op == .cmp_lt and rhs.op == .cmp_gt) or (lhs.op == .cmp_gt and rhs.op == .cmp_lt))) {
                const lo = if (lhs.op == .cmp_lt) lc else rc;
                const hi = if (lhs.op == .cmp_lt) rc else lc;
                const lo_id = if (lhs.op == .cmp_lt) lhs.b else rhs.b;
                if (lo > hi) {
                    inst.op = .const_bool;
                    inst.ty = .bool_t;
                    inst.a = ir.NONE_VAL;
                    inst.b = ir.NONE_VAL;
                    inst.imm_i64 = 1;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (lo == hi) {
                    inst.op = .cmp_ne;
                    inst.ty = .bool_t;
                    inst.a = lhs.a;
                    inst.b = lo_id;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
        }
        if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and (rhs.op == .const_i64 or rhs.op == .const_bool) and rhs.imm_i64 == 0 and
            (lhs.op == .sub_i64 or lhs.op == .bit_xor) and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL)
        {
            inst.a = lhs.a;
            inst.b = lhs.b;
            stats.algebraic_simplified += 1;
            continue;
        }
        // Invertible odd-multiply zero test: every odd integer is a unit in Z/2^64Z,
        // so `(x * odd_c) == 0` iff `x == 0` (exact for all 64-bit i64!).
        if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and (rhs.op == .const_i64 or rhs.op == .const_bool) and rhs.imm_i64 == 0 and
            lhs.op == .mul_i64 and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and
            f.insts.items[lhs.b].op == .const_i64 and (f.insts.items[lhs.b].imm_i64 & 1) != 0)
        {
            inst.a = lhs.a;
            stats.algebraic_simplified += 1;
            continue;
        }
        if ((inst.op == .cmp_lt or inst.op == .cmp_ge) and rhs.op == .const_i64 and rhs.imm_i64 == 0 and
            lhs.ty != .f64_t and isKnownNonNeg(f, inst.a, 0))
        {
            const was_ge = (inst.op == .cmp_ge);
            inst.op = .const_bool;
            inst.ty = .bool_t;
            inst.a = ir.NONE_VAL;
            inst.b = ir.NONE_VAL;
            inst.imm_i64 = if (was_ge) 1 else 0;
            stats.algebraic_simplified += 1;
            continue;
        }
        if (inst.op == .cmp_eq and (rhs.op == .const_i64 or rhs.op == .const_bool) and rhs.imm_i64 == 0) {
            if (invertCmpOpcode(lhs.op)) |inv_op| {
                if (lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and
                    f.insts.items[lhs.a].ty != .f64_t and f.insts.items[lhs.b].ty != .f64_t)
                {
                    inst.op = inv_op;
                    inst.a = lhs.a;
                    inst.b = lhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
        }

        // 2. Algebraic identities (single constant, cancellation, bitwise factoring, select distribution, or self-identity)
        // Exact 64-bit cancellation identities: `(a + b) - b -> a`, `(a + b) - a -> b`,
        // `a - (a - b) -> b`, `(a - b) - a -> -b`, `(a - b) + b -> a`, `(a ^ b) ^ b -> a`, `(~a) ^ (~b) -> a ^ b`.
        if (inst.op == .sub_i64) {
            if (lhs.op == .add_i64 and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL) {
                if (lhs.b == inst.b) {
                    try recordRemap(allocator, &remap, n, inst.id, lhs.a);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (lhs.a == inst.b) {
                    try recordRemap(allocator, &remap, n, inst.id, lhs.b);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            if (rhs.op == .sub_i64 and rhs.a == inst.a and rhs.b != ir.NONE_VAL) {
                try recordRemap(allocator, &remap, n, inst.id, rhs.b);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (rhs.op == .add_i64 and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL) {
                if (rhs.a == inst.a) {
                    inst.op = .neg_i64;
                    inst.a = rhs.b;
                    inst.b = ir.NONE_VAL;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (rhs.b == inst.a) {
                    inst.op = .neg_i64;
                    inst.a = rhs.a;
                    inst.b = ir.NONE_VAL;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            if (lhs.op == .sub_i64 and lhs.a == inst.b and lhs.b != ir.NONE_VAL) {
                inst.op = .neg_i64;
                inst.a = lhs.b;
                inst.b = ir.NONE_VAL;
                stats.algebraic_simplified += 1;
                continue;
            }
            // Double-negation & double-complement difference flip (exact in 64-bit two's complement!):
            //   `(-a) - (-b) -> b - a`, `(~a) - (~b) -> b - a` (eliminates 2 unary ops!).
            if (((lhs.op == .neg_i64 and rhs.op == .neg_i64) or (lhs.op == .bit_not and rhs.op == .bit_not)) and
                lhs.a != ir.NONE_VAL and rhs.a != ir.NONE_VAL)
            {
                inst.a = rhs.a;
                inst.b = lhs.a;
                stats.algebraic_simplified += 1;
                continue;
            }
            // Constant-offset cancellation: `(x + c1) - (x + c2) -> c1 - c2`, `(x - c1) - (x - c2) -> c2 - c1`!
            if (lhs.op == .add_i64 and rhs.op == .add_i64 and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
                lhs.a == rhs.a and f.insts.items[lhs.b].op == .const_i64 and f.insts.items[rhs.b].op == .const_i64)
            {
                inst.op = .const_i64;
                inst.ty = .i64_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = f.insts.items[lhs.b].imm_i64 -% f.insts.items[rhs.b].imm_i64;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (lhs.op == .sub_i64 and rhs.op == .sub_i64 and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
                lhs.a == rhs.a and f.insts.items[lhs.b].op == .const_i64 and f.insts.items[rhs.b].op == .const_i64)
            {
                inst.op = .const_i64;
                inst.ty = .i64_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = f.insts.items[rhs.b].imm_i64 -% f.insts.items[lhs.b].imm_i64;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        if (inst.op == .add_i64) {
            if (lhs.op == .sub_i64 and lhs.a != ir.NONE_VAL and lhs.b == inst.b) {
                try recordRemap(allocator, &remap, n, inst.id, lhs.a);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (rhs.op == .sub_i64 and rhs.a != ir.NONE_VAL and rhs.b == inst.a) {
                try recordRemap(allocator, &remap, n, inst.id, rhs.a);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            // Telescoping difference cancellation: `(a - b) + (b - c) -> a - c` (and swapped)!
            if (lhs.op == .sub_i64 and rhs.op == .sub_i64 and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL)
            {
                if (lhs.b == rhs.a) {
                    inst.op = .sub_i64;
                    inst.a = lhs.a;
                    inst.b = rhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (rhs.b == lhs.a) {
                    inst.op = .sub_i64;
                    inst.a = rhs.a;
                    inst.b = lhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
        }
        if (inst.op == .bit_xor) {
            // Telescoping XOR cancellation: `(a ^ b) ^ (b ^ c) -> a ^ c` (all 4 operand orders)!
            if (lhs.op == .bit_xor and rhs.op == .bit_xor and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL)
            {
                if (lhs.a == rhs.a) {
                    inst.a = lhs.b;
                    inst.b = rhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (lhs.a == rhs.b) {
                    inst.a = lhs.b;
                    inst.b = rhs.a;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (lhs.b == rhs.a) {
                    inst.a = lhs.a;
                    inst.b = rhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (lhs.b == rhs.b) {
                    inst.a = lhs.a;
                    inst.b = rhs.a;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            if (lhs.op == .bit_not and rhs.op == .bit_not and lhs.a != ir.NONE_VAL and rhs.a != ir.NONE_VAL) {
                inst.a = lhs.a;
                inst.b = rhs.a;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (lhs.op == .bit_xor and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL) {
                if (lhs.b == inst.b) {
                    try recordRemap(allocator, &remap, n, inst.id, lhs.a);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (lhs.a == inst.b) {
                    try recordRemap(allocator, &remap, n, inst.id, lhs.b);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            if (rhs.op == .bit_xor and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL) {
                if (rhs.b == inst.a) {
                    try recordRemap(allocator, &remap, n, inst.id, rhs.a);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (rhs.a == inst.a) {
                    try recordRemap(allocator, &remap, n, inst.id, rhs.b);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
        }
        // Boolean absorption & complement laws (exact for all 64-bit integers!):
        //   `x & (~x) -> 0`, `x | (~x) -> -1`, `x ^ (~x) -> -1`, `x + (~x) -> -1`,
        //   `x & (x | y) -> x`, `x | (x & y) -> x`.
        if (inst.op == .bit_and or inst.op == .bit_or or inst.op == .bit_xor or inst.op == .add_i64) {
            const is_comp = (rhs.op == .bit_not and rhs.a == inst.a) or (lhs.op == .bit_not and lhs.a == inst.b);
            if (is_comp) {
                const res_imm: i64 = if (inst.op == .bit_and) 0 else -1;
                inst.op = .const_i64;
                inst.ty = .i64_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = res_imm;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        if (inst.op == .bit_and or inst.op == .bit_or) {
            const dual_op: ir.Opcode = if (inst.op == .bit_and) .bit_or else .bit_and;
            if (rhs.op == dual_op and (rhs.a == inst.a or rhs.b == inst.a)) {
                try recordRemap(allocator, &remap, n, inst.id, inst.a);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (lhs.op == dual_op and (lhs.a == inst.b or lhs.b == inst.b)) {
                try recordRemap(allocator, &remap, n, inst.id, inst.b);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            // Bitwise absorption with complement & XOR:
            //   `(a & ~b) | b -> a | b`, `(a ^ b) | b -> a | b`, `(a | ~b) & b -> a & b` (exact for all 64-bit i64!).
            if (inst.op == .bit_or) {
                if (lhs.op == .bit_and and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL) {
                    const la_i = f.insts.items[lhs.a];
                    const lb_i = f.insts.items[lhs.b];
                    if (lb_i.op == .bit_not and lb_i.a == inst.b) {
                        inst.a = lhs.a;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (la_i.op == .bit_not and la_i.a == inst.b) {
                        inst.a = lhs.b;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                }
                if (rhs.op == .bit_and and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL) {
                    const ra_i = f.insts.items[rhs.a];
                    const rb_i = f.insts.items[rhs.b];
                    if (rb_i.op == .bit_not and rb_i.a == inst.a) {
                        inst.b = rhs.a;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (ra_i.op == .bit_not and ra_i.a == inst.a) {
                        inst.b = rhs.b;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                }
                if (lhs.op == .bit_xor and (lhs.a == inst.b or lhs.b == inst.b)) {
                    inst.a = if (lhs.a == inst.b) lhs.b else lhs.a;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (rhs.op == .bit_xor and (rhs.a == inst.a or rhs.b == inst.a)) {
                    inst.b = if (rhs.a == inst.a) rhs.b else rhs.a;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            } else {
                if (lhs.op == .bit_or and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL) {
                    const la_i = f.insts.items[lhs.a];
                    const lb_i = f.insts.items[lhs.b];
                    if (lb_i.op == .bit_not and lb_i.a == inst.b) {
                        inst.a = lhs.a;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (la_i.op == .bit_not and la_i.a == inst.b) {
                        inst.a = lhs.b;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                }
                if (rhs.op == .bit_or and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL) {
                    const ra_i = f.insts.items[rhs.a];
                    const rb_i = f.insts.items[rhs.b];
                    if (rb_i.op == .bit_not and rb_i.a == inst.a) {
                        inst.b = rhs.a;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (ra_i.op == .bit_not and ra_i.a == inst.a) {
                        inst.b = rhs.b;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                }
            }
        }
        // Hacker's Delight exact 64-bit arithmetic-bitwise identities:
        //   `(a | b) + (a & b) -> a + b`, `(a ^ b) + (a & b) -> a | b`, `(a | b) - (a & b) -> a ^ b`,
        //   `(a & b) ^ (a | b) -> a ^ b`!
        if (inst.op == .add_i64 or inst.op == .sub_i64 or inst.op == .bit_xor) {
            const pair_match = (lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL) and
                ((lhs.a == rhs.a and lhs.b == rhs.b) or (lhs.a == rhs.b and lhs.b == rhs.a));
            if (pair_match) {
                if (inst.op == .add_i64 and ((lhs.op == .bit_or and rhs.op == .bit_and) or (lhs.op == .bit_and and rhs.op == .bit_or))) {
                    inst.a = lhs.a;
                    inst.b = lhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (inst.op == .add_i64 and ((lhs.op == .bit_xor and rhs.op == .bit_and) or (lhs.op == .bit_and and rhs.op == .bit_xor))) {
                    inst.op = .bit_or;
                    inst.a = lhs.a;
                    inst.b = lhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (inst.op == .sub_i64 and lhs.op == .bit_or and rhs.op == .bit_and) {
                    inst.op = .bit_xor;
                    inst.a = lhs.a;
                    inst.b = lhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (inst.op == .bit_xor and ((lhs.op == .bit_and and rhs.op == .bit_or) or (lhs.op == .bit_or and rhs.op == .bit_and))) {
                    inst.a = lhs.a;
                    inst.b = lhs.b;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
        }
        // Distributive bitwise constant combining (3 ops -> 1 op):
        //   `(x & c1) | (x & c2) -> x & (c1 | c2)`
        //   `(x | c1) & (x | c2) -> x | (c1 & c2)`
        //   `(x & c1) ^ (x & c2) -> x & (c1 ^ c2)`
        if ((inst.op == .bit_or or inst.op == .bit_and or inst.op == .bit_xor) and f.blocks.items.len > 0 and
            lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
            lhs.a == rhs.a and f.insts.items[lhs.b].op == .const_i64 and f.insts.items[rhs.b].op == .const_i64)
        {
            const inner_op: ?ir.Opcode = if (lhs.op == .bit_and and rhs.op == .bit_and and (inst.op == .bit_or or inst.op == .bit_xor))
                .bit_and
            else if (lhs.op == .bit_or and rhs.op == .bit_or and inst.op == .bit_and)
                .bit_or
            else
                null;
            if (inner_op) |iop| {
                const c1 = f.insts.items[lhs.b].imm_i64;
                const c2 = f.insts.items[rhs.b].imm_i64;
                const combined: i64 = switch (inst.op) {
                    .bit_or => c1 | c2,
                    .bit_and => c1 & c2,
                    .bit_xor => c1 ^ c2,
                    else => unreachable,
                };
                const base_x = lhs.a;
                const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = combined });
                const bb0 = &f.blocks.items[0].insts;
                var insert_at: usize = 0;
                while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                try bb0.insert(f.allocator, insert_at, new_c_id);
                f.insts.items[idx].op = iop;
                f.insts.items[idx].a = base_x;
                f.insts.items[idx].b = new_c_id;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // General distributive bitwise factoring (3 ops -> 2 ops when both operands are single-use):
        //   `(x & m) ^ (y & m) -> (x ^ y) & m`, `(x & m) | (y & m) -> (x | y) & m`, `(x | m) & (y | m) -> (x & y) | m`
        if ((inst.op == .bit_or or inst.op == .bit_and or inst.op == .bit_xor) and
            lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
            inst.a != inst.b)
        {
            const inner_op: ?ir.Opcode = if (lhs.op == .bit_and and rhs.op == .bit_and and (inst.op == .bit_or or inst.op == .bit_xor))
                .bit_and
            else if (lhs.op == .bit_or and rhs.op == .bit_or and inst.op == .bit_and)
                .bit_or
            else
                null;
            if (inner_op) |iop| {
                const pair: ?struct { shared: ir.ValueId, ua: ir.ValueId, ub: ir.ValueId } = if (lhs.b == rhs.b)
                    .{ .shared = lhs.b, .ua = lhs.a, .ub = rhs.a }
                else if (lhs.b == rhs.a)
                    .{ .shared = lhs.b, .ua = lhs.a, .ub = rhs.b }
                else if (lhs.a == rhs.b)
                    .{ .shared = lhs.a, .ua = lhs.b, .ub = rhs.a }
                else if (lhs.a == rhs.a)
                    .{ .shared = lhs.a, .ua = lhs.b, .ub = rhs.b }
                else
                    null;
                if (pair) |p| {
                    if (p.ua != p.ub and hasSingleUse(f, inst.a) and hasSingleUse(f, inst.b)) {
                        const outer_op = inst.op;
                        const res_ty = inst.ty;
                        blk_ins: for (f.blocks.items) |*blk| {
                            for (blk.insts.items, 0..) |bi, bpos| {
                                if (bi == idx) {
                                    const inner_id: ir.ValueId = @intCast(f.insts.items.len);
                                    try f.insts.append(f.allocator, .{ .id = inner_id, .op = outer_op, .ty = res_ty, .a = p.ua, .b = p.ub });
                                    try blk.insts.insert(f.allocator, bpos, inner_id);
                                    f.insts.items[idx].op = iop;
                                    f.insts.items[idx].a = inner_id;
                                    f.insts.items[idx].b = p.shared;
                                    stats.algebraic_simplified += 1;
                                    break :blk_ins;
                                }
                            }
                        }
                        continue;
                    }
                }
            }
        }
        // Distributive linear multiply combining in Z/2^64Z (3 ops -> 1 op):
        //   `(x * c1) + (x * c2) -> x * (c1 + c2)`, `(x * c1) - (x * c2) -> x * (c1 - c2)`,
        //   `(x * c1) + x -> x * (c1 + 1)`, `x + (x * c1) -> x * (c1 + 1)`, `(x * c1) - x -> x * (c1 - 1)`!
        if ((inst.op == .add_i64 or inst.op == .sub_i64) and f.blocks.items.len > 0) {
            var base_x_opt: ?ir.ValueId = null;
            var comb_c: i64 = 0;
            if (lhs.op == .mul_i64 and rhs.op == .mul_i64 and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
                lhs.a == rhs.a and f.insts.items[lhs.b].op == .const_i64 and f.insts.items[rhs.b].op == .const_i64)
            {
                base_x_opt = lhs.a;
                const c1 = f.insts.items[lhs.b].imm_i64;
                const c2 = f.insts.items[rhs.b].imm_i64;
                comb_c = if (inst.op == .add_i64) c1 +% c2 else c1 -% c2;
            } else if (lhs.op == .mul_i64 and lhs.a == inst.b and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64) {
                base_x_opt = lhs.a;
                const c1 = f.insts.items[lhs.b].imm_i64;
                comb_c = if (inst.op == .add_i64) c1 +% 1 else c1 -% 1;
            } else if (inst.op == .add_i64 and rhs.op == .mul_i64 and rhs.a == inst.a and rhs.b != ir.NONE_VAL and f.insts.items[rhs.b].op == .const_i64) {
                base_x_opt = rhs.a;
                comb_c = f.insts.items[rhs.b].imm_i64 +% 1;
            }
            if (base_x_opt) |base_x| {
                const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = comb_c });
                const bb0 = &f.blocks.items[0].insts;
                var insert_at: usize = 0;
                while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                try bb0.insert(f.allocator, insert_at, new_c_id);
                f.insts.items[idx].op = .mul_i64;
                f.insts.items[idx].a = base_x;
                f.insts.items[idx].b = new_c_id;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // Square of `Math.abs`: `abs(x) * abs(x) -> x * x` (exact for both 64-bit i64 and IEEE-754 f64!).
        if ((inst.op == .mul_i64 or inst.op == .mul_f64) and inst.a == inst.b and lhs.op == .math_abs and lhs.a != ir.NONE_VAL) {
            inst.a = lhs.a;
            inst.b = lhs.a;
            stats.algebraic_simplified += 1;
            continue;
        }
        // Nested integer min/max absorption & idempotence:
        //   `min(x, min(x, y)) -> min(x, y)`, `max(x, max(x, y)) -> max(x, y)`,
        //   `min(x, max(x, y)) -> x`, `max(x, min(x, y)) -> x`!
        if ((inst.op == .math_min or inst.op == .math_max) and inst.ty != .f64_t) {
            const dual_mm: ir.Opcode = if (inst.op == .math_min) .math_max else .math_min;
            if (rhs.op == inst.op and (rhs.a == inst.a or rhs.b == inst.a)) {
                try recordRemap(allocator, &remap, n, inst.id, inst.b);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (lhs.op == inst.op and (lhs.a == inst.b or lhs.b == inst.b)) {
                try recordRemap(allocator, &remap, n, inst.id, inst.a);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (rhs.op == dual_mm and (rhs.a == inst.a or rhs.b == inst.a)) {
                try recordRemap(allocator, &remap, n, inst.id, inst.a);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (lhs.op == dual_mm and (lhs.a == inst.b or lhs.b == inst.b)) {
                try recordRemap(allocator, &remap, n, inst.id, inst.b);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // Distributive integer multiply factoring (exact in 64-bit two's complement!):
        //   `x*c1 ± x*c2 -> x*(c1 ± c2)`, `x*c + x -> x*(c+1)`, `x*c - x -> x*(c-1)`, `x - x*c -> x*(1-c)`.
        if ((inst.op == .add_i64 or inst.op == .sub_i64) and f.blocks.items.len > 0) {
            const is_add = (inst.op == .add_i64);
            var fact_x: ?ir.ValueId = null;
            var fact_k: i64 = 0;
            if (lhs.op == .mul_i64 and rhs.op == .mul_i64 and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
                lhs.a == rhs.a and f.insts.items[lhs.b].op == .const_i64 and f.insts.items[rhs.b].op == .const_i64)
            {
                fact_x = lhs.a;
                const c1 = f.insts.items[lhs.b].imm_i64;
                const c2 = f.insts.items[rhs.b].imm_i64;
                fact_k = if (is_add) c1 +% c2 else c1 -% c2;
            } else if (lhs.op == .mul_i64 and lhs.a == inst.b and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64) {
                fact_x = lhs.a;
                const c1 = f.insts.items[lhs.b].imm_i64;
                fact_k = if (is_add) c1 +% 1 else c1 -% 1;
            } else if (rhs.op == .mul_i64 and rhs.a == inst.a and rhs.b != ir.NONE_VAL and f.insts.items[rhs.b].op == .const_i64) {
                fact_x = rhs.a;
                const c2 = f.insts.items[rhs.b].imm_i64;
                fact_k = if (is_add) c2 +% 1 else 1 -% c2;
            }
            if (fact_x) |base_x| {
                if (fact_k == 0) {
                    inst.op = .const_i64;
                    inst.ty = .i64_t;
                    inst.a = ir.NONE_VAL;
                    inst.b = ir.NONE_VAL;
                    inst.imm_i64 = 0;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (fact_k == 1) {
                    try recordRemap(allocator, &remap, n, inst.id, base_x);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (fact_k == -1) {
                    inst.op = .neg_i64;
                    inst.a = base_x;
                    inst.b = ir.NONE_VAL;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = fact_k });
                const bb0 = &f.blocks.items[0].insts;
                var insert_at: usize = 0;
                while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                try bb0.insert(f.allocator, insert_at, new_c_id);
                f.insts.items[idx].op = .mul_i64;
                f.insts.items[idx].a = base_x;
                f.insts.items[idx].b = new_c_id;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // Integer min/max tautology folding: `min(a, b) <= a -> true`, `min(a, b) > a -> false`, `max(a, b) >= a -> true`, `max(a, b) < a -> false`.
        if (lhs.ty != .f64_t and rhs.ty != .f64_t) {
            if (lhs.op == .math_min and (lhs.a == inst.b or lhs.b == inst.b) and (inst.op == .cmp_le or inst.op == .cmp_gt)) {
                const is_true = (inst.op == .cmp_le);
                inst.op = .const_bool;
                inst.ty = .bool_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = if (is_true) 1 else 0;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (lhs.op == .math_max and (lhs.a == inst.b or lhs.b == inst.b) and (inst.op == .cmp_ge or inst.op == .cmp_lt)) {
                const is_true = (inst.op == .cmp_ge);
                inst.op = .const_bool;
                inst.ty = .bool_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = if (is_true) 1 else 0;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // Idempotent min/max absorption: `min(x, min(x, y)) -> min(x, y)`, `max(x, max(x, y)) -> max(x, y)`!
        if (inst.op == .math_min or inst.op == .math_max) {
            if (rhs.op == inst.op and (rhs.a == inst.a or rhs.b == inst.a)) {
                try recordRemap(allocator, &remap, n, inst.id, inst.b);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (lhs.op == inst.op and (lhs.a == inst.b or lhs.b == inst.b)) {
                try recordRemap(allocator, &remap, n, inst.id, inst.a);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // Common-operand bitwise factoring:
        //   `(x & m1) | (x & m2) -> x & (m1 | m2)`
        //   `(x & m1) ^ (x & m2) -> x & (m1 ^ m2)`
        //   `(x | m1) & (x | m2) -> x | (m1 & m2)`
        if ((inst.op == .bit_or or inst.op == .bit_and or inst.op == .bit_xor) and f.blocks.items.len > 0) {
            const inner_op: ir.Opcode = if (inst.op == .bit_and) .bit_or else .bit_and;
            if (lhs.op == inner_op and rhs.op == inner_op and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
                lhs.a == rhs.a and f.insts.items[lhs.b].op == .const_i64 and f.insts.items[rhs.b].op == .const_i64)
            {
                const base_x = lhs.a;
                const m1 = f.insts.items[lhs.b].imm_i64;
                const m2 = f.insts.items[rhs.b].imm_i64;
                const combined_m: i64 = switch (inst.op) {
                    .bit_or => m1 | m2,
                    .bit_and => m1 & m2,
                    .bit_xor => m1 ^ m2,
                    else => unreachable,
                };
                const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = combined_m });
                const bb0 = &f.blocks.items[0].insts;
                var insert_at: usize = 0;
                while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                try bb0.insert(f.allocator, insert_at, new_c_id);
                f.insts.items[idx].op = inner_op;
                f.insts.items[idx].a = base_x;
                f.insts.items[idx].b = new_c_id;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
        // Comparison & ALU distribution over constant-armed `select(c, const_a, const_b)`:
        //   `cmp(select(c, a, b), k)` -> `const_bool`, `c`, or inverted `c`!
        //   `op(select(c, a, b), k)`  -> `select(c, a op k, b op k)`!
        if (lhs.op == .select and (rhs.op == .const_i64 or rhs.op == .const_bool) and
            lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and lhs.c != ir.NONE_VAL and
            (f.insts.items[lhs.b].op == .const_i64 or f.insts.items[lhs.b].op == .const_bool) and
            (f.insts.items[lhs.c].op == .const_i64 or f.insts.items[lhs.c].op == .const_bool) and
            f.blocks.items.len > 0)
        {
            const ca = f.insts.items[lhs.b].imm_i64;
            const cb = f.insts.items[lhs.c].imm_i64;
            const ck = rhs.imm_i64;
            const sel_cond_id = lhs.a;
            const sel_cond = f.insts.items[sel_cond_id];
            switch (inst.op) {
                .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => {
                    const rt: bool = switch (inst.op) {
                        .cmp_eq => ca == ck,
                        .cmp_ne => ca != ck,
                        .cmp_lt => ca < ck,
                        .cmp_le => ca <= ck,
                        .cmp_gt => ca > ck,
                        .cmp_ge => ca >= ck,
                        else => unreachable,
                    };
                    const rf: bool = switch (inst.op) {
                        .cmp_eq => cb == ck,
                        .cmp_ne => cb != ck,
                        .cmp_lt => cb < ck,
                        .cmp_le => cb <= ck,
                        .cmp_gt => cb > ck,
                        .cmp_ge => cb >= ck,
                        else => unreachable,
                    };
                    if (rt == rf) {
                        inst.op = .const_bool;
                        inst.ty = .bool_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = if (rt) 1 else 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    } else if (rt and !rf and sel_cond.ty == .bool_t) {
                        try recordRemap(allocator, &remap, n, inst.id, sel_cond_id);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    } else if (!rt and rf and sel_cond.ty == .bool_t) {
                        if (invertCmpOpcode(sel_cond.op)) |inv_op| {
                            if (sel_cond.a != ir.NONE_VAL and sel_cond.b != ir.NONE_VAL and
                                f.insts.items[sel_cond.a].ty != .f64_t and f.insts.items[sel_cond.b].ty != .f64_t)
                            {
                                inst.op = inv_op;
                                inst.a = sel_cond.a;
                                inst.b = sel_cond.b;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                        }
                    }
                },
                .add_i64, .sub_i64, .mul_i64, .bit_and, .bit_or, .bit_xor => {
                    const nt: i64 = switch (inst.op) {
                        .add_i64 => ca +% ck,
                        .sub_i64 => ca -% ck,
                        .mul_i64 => ca *% ck,
                        .bit_and => ca & ck,
                        .bit_or => ca | ck,
                        .bit_xor => ca ^ ck,
                        else => unreachable,
                    };
                    const nf: i64 = switch (inst.op) {
                        .add_i64 => cb +% ck,
                        .sub_i64 => cb -% ck,
                        .mul_i64 => cb *% ck,
                        .bit_and => cb & ck,
                        .bit_or => cb | ck,
                        .bit_xor => cb ^ ck,
                        else => unreachable,
                    };
                    const id_t: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = id_t, .op = .const_i64, .ty = .i64_t, .imm_i64 = nt });
                    const id_f: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = id_f, .op = .const_i64, .ty = .i64_t, .imm_i64 = nf });
                    const bb0 = &f.blocks.items[0].insts;
                    var insert_at: usize = 0;
                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                    try bb0.insert(f.allocator, insert_at, id_t);
                    try bb0.insert(f.allocator, insert_at + 1, id_f);
                    f.insts.items[idx].op = .select;
                    f.insts.items[idx].a = sel_cond_id;
                    f.insts.items[idx].b = id_t;
                    f.insts.items[idx].c = id_f;
                    stats.algebraic_simplified += 1;
                    continue;
                },
                else => {},
            }
        }
        if (inst.a == inst.b and (inst.op == .math_min or inst.op == .math_max)) {
            // `min(x, x) === x` and `max(x, x) === x` (exact for both i64 and IEEE-754 f64 including NaN/±0)!
            try recordRemap(allocator, &remap, n, inst.id, inst.a);
            inst.dead = true;
            stats.algebraic_simplified += 1;
            continue;
        }
        if (inst.a == inst.b and lhs.ty != .f64_t) {
            switch (inst.op) {
                .sub_i64, .bit_xor => {
                    inst.op = .const_i64;
                    inst.ty = .i64_t;
                    inst.a = ir.NONE_VAL;
                    inst.b = ir.NONE_VAL;
                    inst.imm_i64 = 0;
                    stats.algebraic_simplified += 1;
                    continue;
                },
                .bit_and, .bit_or => {
                    try recordRemap(allocator, &remap, n, inst.id, inst.a);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                },
                .cmp_eq, .cmp_le, .cmp_ge => {
                    inst.op = .const_bool;
                    inst.ty = .bool_t;
                    inst.a = ir.NONE_VAL;
                    inst.b = ir.NONE_VAL;
                    inst.imm_i64 = 1;
                    stats.algebraic_simplified += 1;
                    continue;
                },
                .cmp_ne, .cmp_lt, .cmp_gt => {
                    inst.op = .const_bool;
                    inst.ty = .bool_t;
                    inst.a = ir.NONE_VAL;
                    inst.b = ir.NONE_VAL;
                    inst.imm_i64 = 0;
                    stats.algebraic_simplified += 1;
                    continue;
                },
                else => {},
            }
        }
        // Self-offset equality/inequality cancellation (exact in 64-bit wrapping two's complement & XOR):
        //   `(a + b) == a -> b == 0`, `(a - b) == a -> b == 0`, `(a ^ b) == a -> b == 0` (and `!=`).
        if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and lhs.ty != .f64_t and rhs.ty != .f64_t and f.blocks.items.len > 0) {
            const self_off: ?ir.ValueId = blk_so: {
                if ((lhs.op == .add_i64 or lhs.op == .bit_xor) and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL) {
                    if (lhs.a == inst.b) break :blk_so lhs.b;
                    if (lhs.b == inst.b) break :blk_so lhs.a;
                }
                if (lhs.op == .sub_i64 and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and lhs.a == inst.b) {
                    break :blk_so lhs.b;
                }
                if ((rhs.op == .add_i64 or rhs.op == .bit_xor) and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL) {
                    if (rhs.a == inst.a) break :blk_so rhs.b;
                    if (rhs.b == inst.a) break :blk_so rhs.a;
                }
                if (rhs.op == .sub_i64 and rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and rhs.a == inst.a) {
                    break :blk_so rhs.b;
                }
                break :blk_so null;
            };
            if (self_off) |other| {
                if (f.insts.items[other].ty != .f64_t) {
                    const z0_id: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = z0_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                    const bb0 = &f.blocks.items[0].insts;
                    var insert_at: usize = 0;
                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                    try bb0.insert(f.allocator, insert_at, z0_id);
                    f.insts.items[idx].a = other;
                    f.insts.items[idx].b = z0_id;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
        }
        // Integer comparison combining over `&`, `|`, `^`:
        //   1. Same-pair lattice algebra via 3-bit `{LT, EQ, GT}` masks (covers all 108 combinations!):
        //      `(a < b) | (a == b) -> a <= b`, `(a <= b) & (a >= b) -> a == b`, `(a < b) & (a > b) -> false`, ...
        //   2. Same-operand constant range combining:
        //      `(x < c1) & (x < c2) -> x < min(c1, c2)`, `(x == c1) & (x == c2) -> false`, ...
        if ((inst.op == .bit_and or inst.op == .bit_or or inst.op == .bit_xor) and
            lhs.ty == .bool_t and rhs.ty == .bool_t and
            lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and
            rhs.a != ir.NONE_VAL and rhs.b != ir.NONE_VAL and
            f.insts.items[lhs.a].ty != .f64_t and f.insts.items[lhs.b].ty != .f64_t and
            f.insts.items[rhs.a].ty != .f64_t and f.insts.items[rhs.b].ty != .f64_t)
        {
            if (cmpToMask(lhs.op)) |m1| {
                const rhs_m_opt: ?u3 = if (lhs.a == rhs.a and lhs.b == rhs.b)
                    cmpToMask(rhs.op)
                else if (lhs.a == rhs.b and lhs.b == rhs.a)
                    if (swapCmpOpcode(rhs.op)) |sw| cmpToMask(sw) else null
                else
                    null;
                if (rhs_m_opt) |m2| {
                    const comb: u3 = switch (inst.op) {
                        .bit_or => m1 | m2,
                        .bit_and => m1 & m2,
                        .bit_xor => m1 ^ m2,
                        else => unreachable,
                    };
                    if (comb == 0 or comb == 7) {
                        inst.op = if (inst.ty == .bool_t) .const_bool else .const_i64;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = if (comb == 7) 1 else 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    } else if (inst.ty == .bool_t) {
                        if (maskToCmp(comb)) |new_op| {
                            inst.op = new_op;
                            inst.a = lhs.a;
                            inst.b = lhs.b;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                    }
                }
                // Same-operand constant range comparison combining (`x < c1` & `x < c2`, etc.)
                if (inst.op != .bit_xor and lhs.a == rhs.a and
                    f.insts.items[lhs.b].op == .const_i64 and f.insts.items[rhs.b].op == .const_i64)
                {
                    const c1 = f.insts.items[lhs.b].imm_i64;
                    const c2 = f.insts.items[rhs.b].imm_i64;
                    if (inst.op == .bit_and) {
                        if (lhs.op == rhs.op and inst.ty == .bool_t) {
                            if (lhs.op == .cmp_lt or lhs.op == .cmp_le) {
                                try recordRemap(allocator, &remap, n, inst.id, if (c1 <= c2) inst.a else inst.b);
                                inst.dead = true;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                            if (lhs.op == .cmp_gt or lhs.op == .cmp_ge) {
                                try recordRemap(allocator, &remap, n, inst.id, if (c1 >= c2) inst.a else inst.b);
                                inst.dead = true;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                        }
                        if (lhs.op == .cmp_eq and rhs.op == .cmp_eq and c1 != c2) {
                            inst.op = if (inst.ty == .bool_t) .const_bool else .const_i64;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = 0;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if ((lhs.op == .cmp_eq and rhs.op == .cmp_ne) or (lhs.op == .cmp_ne and rhs.op == .cmp_eq)) {
                            if (c1 == c2) {
                                inst.op = if (inst.ty == .bool_t) .const_bool else .const_i64;
                                inst.a = ir.NONE_VAL;
                                inst.b = ir.NONE_VAL;
                                inst.imm_i64 = 0;
                                stats.algebraic_simplified += 1;
                                continue;
                            } else if (inst.ty == .bool_t) {
                                try recordRemap(allocator, &remap, n, inst.id, if (lhs.op == .cmp_eq) inst.a else inst.b);
                                inst.dead = true;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                        }
                    } else if (inst.op == .bit_or) {
                        if (lhs.op == rhs.op and inst.ty == .bool_t) {
                            if (lhs.op == .cmp_lt or lhs.op == .cmp_le) {
                                try recordRemap(allocator, &remap, n, inst.id, if (c1 >= c2) inst.a else inst.b);
                                inst.dead = true;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                            if (lhs.op == .cmp_gt or lhs.op == .cmp_ge) {
                                try recordRemap(allocator, &remap, n, inst.id, if (c1 <= c2) inst.a else inst.b);
                                inst.dead = true;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                        }
                        if (lhs.op == .cmp_ne and rhs.op == .cmp_ne and c1 != c2) {
                            inst.op = if (inst.ty == .bool_t) .const_bool else .const_i64;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = 1;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if ((lhs.op == .cmp_eq and rhs.op == .cmp_ne) or (lhs.op == .cmp_ne and rhs.op == .cmp_eq)) {
                            if (c1 == c2) {
                                inst.op = if (inst.ty == .bool_t) .const_bool else .const_i64;
                                inst.a = ir.NONE_VAL;
                                inst.b = ir.NONE_VAL;
                                inst.imm_i64 = 1;
                                stats.algebraic_simplified += 1;
                                continue;
                            } else if (inst.ty == .bool_t) {
                                try recordRemap(allocator, &remap, n, inst.id, if (lhs.op == .cmp_ne) inst.a else inst.b);
                                inst.dead = true;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                        }
                    }
                }
            }
        }
        if (rhs.op == .const_i64) {
            const k = rhs.imm_i64;
            // Equality/inequality affine & bitwise constant folding (exact in 64-bit two's complement!):
            //   `(x + c1) == c2 -> x == (c2 -% c1)`, `(x - c1) == c2 -> x == (c2 +% c1)`,
            //   `(x ^ c1) == c2 -> x == (c1 ^ c2)`,  `(-x) == c2 -> x == (-%c2)`.
            if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and lhs.ty != .f64_t and f.blocks.items.len > 0) {
                if (lhs.op == .neg_i64 and lhs.a != ir.NONE_VAL and f.insts.items[lhs.a].ty != .f64_t) {
                    const base_x = lhs.a;
                    const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = -%k });
                    const bb0 = &f.blocks.items[0].insts;
                    var insert_at: usize = 0;
                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                    try bb0.insert(f.allocator, insert_at, new_c_id);
                    f.insts.items[idx].a = base_x;
                    f.insts.items[idx].b = new_c_id;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (lhs.op == .bit_not and lhs.a != ir.NONE_VAL and f.insts.items[lhs.a].ty != .f64_t) {
                    // Exact bitwise equality folding: `(~x) == k -> x == (~k)`!
                    const base_x = lhs.a;
                    const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = ~k });
                    const bb0 = &f.blocks.items[0].insts;
                    var insert_at: usize = 0;
                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                    try bb0.insert(f.allocator, insert_at, new_c_id);
                    f.insts.items[idx].a = base_x;
                    f.insts.items[idx].b = new_c_id;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64 and f.insts.items[lhs.a].ty != .f64_t) {
                    const c1 = f.insts.items[lhs.b].imm_i64;
                    // Impossible bitmask/OR equality folding:
                    //   `(x | c1) == k` is always false when `(c1 & ~k) != 0` (bits forced to 1 by c1 are 0 in k).
                    //   `(x & c1) == k` is always false when `(k & ~c1) != 0` (bits forced to 0 by c1 are 1 in k).
                    if ((lhs.op == .bit_or and (c1 & ~k) != 0) or (lhs.op == .bit_and and (k & ~c1) != 0)) {
                        const is_ne = (inst.op == .cmp_ne);
                        inst.op = .const_bool;
                        inst.ty = .bool_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = if (is_ne) 1 else 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    // Single-bit power-of-2 mask equality normalization (unlocks ARM64 TBZ/TBNZ/TST and x86-64 TEST!):
                    //   `(x & (1 << bit)) == (1 << bit) -> (x & (1 << bit)) != 0`
                    //   `(x & (1 << bit)) != (1 << bit) -> (x & (1 << bit)) == 0`
                    if (lhs.op == .bit_and and c1 == k and k != 0) {
                        const ku: u64 = @bitCast(k);
                        if ((ku & (ku - 1)) == 0) {
                            const z0_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = z0_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const bb0 = &f.blocks.items[0].insts;
                            var insert_at: usize = 0;
                            while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                            try bb0.insert(f.allocator, insert_at, z0_id);
                            f.insts.items[idx].op = if (f.insts.items[idx].op == .cmp_eq) .cmp_ne else .cmp_eq;
                            f.insts.items[idx].b = z0_id;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                    }
                    // Sign-bit shift equality simplification (unlocks direct `cmp x, 0` / ARM64 `TBZ/TBNZ #63`!):
                    //   `(x >> 63) == 0 -> x >= 0`, `(x >> 63) == -1 -> x < 0`, `(x >> 63) == other -> false`
                    //   `(x >>> 63) == 0 -> x >= 0`, `(x >>> 63) == 1 -> x < 0`, `(x >>> 63) == other -> false`
                    if ((lhs.op == .shr or lhs.op == .ushr) and c1 == 63) {
                        const neg_val: i64 = if (lhs.op == .shr) -1 else 1;
                        const is_ne = (inst.op == .cmp_ne);
                        if (k != 0 and k != neg_val) {
                            inst.op = .const_bool;
                            inst.ty = .bool_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = if (is_ne) 1 else 0;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        const want_neg = (k == neg_val) != is_ne;
                        const base_x = lhs.a;
                        const z0_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = z0_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, z0_id);
                        f.insts.items[idx].op = if (want_neg) .cmp_lt else .cmp_ge;
                        f.insts.items[idx].a = base_x;
                        f.insts.items[idx].b = z0_id;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    const folded_rhs: ?i64 = switch (lhs.op) {
                        .add_i64 => k -% c1,
                        .sub_i64 => k +% c1,
                        .bit_xor => c1 ^ k,
                        else => null,
                    };
                    if (folded_rhs) |nr| {
                        const base_x = lhs.a;
                        const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = nr });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, new_c_id);
                        f.insts.items[idx].a = base_x;
                        f.insts.items[idx].b = new_c_id;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                }
            }
            // Signed extreme-bound integer comparisons (`minInt(i64)` / `maxInt(i64)`):
            if ((inst.op == .cmp_lt or inst.op == .cmp_le or inst.op == .cmp_gt or inst.op == .cmp_ge) and lhs.ty != .f64_t) {
                if (k == std.math.minInt(i64)) {
                    if (inst.op == .cmp_lt or inst.op == .cmp_ge) {
                        const is_ge = (inst.op == .cmp_ge);
                        inst.op = .const_bool;
                        inst.ty = .bool_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = if (is_ge) 1 else 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    inst.op = if (inst.op == .cmp_le) .cmp_eq else .cmp_ne;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (k == std.math.maxInt(i64)) {
                    if (inst.op == .cmp_gt or inst.op == .cmp_le) {
                        const is_le = (inst.op == .cmp_le);
                        inst.op = .const_bool;
                        inst.ty = .bool_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = if (is_le) 1 else 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    inst.op = if (inst.op == .cmp_ge) .cmp_eq else .cmp_ne;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            // Two's-complement constant identities: `(~x) + 1 -> -x`, `(-x) - 1 -> ~x`!
            if (inst.op == .add_i64 and k == 1 and lhs.op == .bit_not and lhs.a != ir.NONE_VAL) {
                inst.op = .neg_i64;
                inst.a = lhs.a;
                inst.b = ir.NONE_VAL;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (inst.op == .sub_i64 and k == 1 and lhs.op == .neg_i64 and lhs.a != ir.NONE_VAL) {
                inst.op = .bit_not;
                inst.a = lhs.a;
                inst.b = ir.NONE_VAL;
                stats.algebraic_simplified += 1;
                continue;
            }
            // `(-x) * c -> x * (-%c)` (eliminates negation!)
            if (inst.op == .mul_i64 and lhs.op == .neg_i64 and lhs.a != ir.NONE_VAL and f.blocks.items.len > 0) {
                const base_x = lhs.a;
                const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = -%k });
                const bb0 = &f.blocks.items[0].insts;
                var insert_at: usize = 0;
                while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                try bb0.insert(f.allocator, insert_at, new_c_id);
                f.insts.items[idx].a = base_x;
                f.insts.items[idx].b = new_c_id;
                stats.algebraic_simplified += 1;
                continue;
            }
            // Chained same-direction constant shifts:
            //   `(x << c1) << c2 -> x << (c1+c2)` (or `0` if `c1+c2 >= 64`)
            //   `(x >>> c1) >>> c2 -> x >>> (c1+c2)` (or `0` if `c1+c2 >= 64`)
            //   `(x >> c1) >> c2 -> x >> min(c1+c2, 63)`
            if ((inst.op == .shl or inst.op == .ushr or inst.op == .shr) and lhs.op == inst.op and
                k >= 0 and k < 64 and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and
                f.insts.items[lhs.b].op == .const_i64 and f.blocks.items.len > 0)
            {
                const c1 = f.insts.items[lhs.b].imm_i64;
                if (c1 >= 0 and c1 < 64) {
                    const tot_sh = c1 + k;
                    if (tot_sh >= 64 and inst.op != .shr) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    const eff_sh: i64 = if (tot_sh >= 64) 63 else tot_sh;
                    const base_x = lhs.a;
                    const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = eff_sh });
                    const bb0 = &f.blocks.items[0].insts;
                    var insert_at: usize = 0;
                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                    try bb0.insert(f.allocator, insert_at, new_c_id);
                    f.insts.items[idx].a = base_x;
                    f.insts.items[idx].b = new_c_id;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            // Power-of-2 alignment idiom: `(x >>> s) << s` or `(x >> s) << s` -> `x & (-1 << s)` (1 instruction!)
            if (inst.op == .shl and k >= 1 and k <= 63 and (lhs.op == .ushr or lhs.op == .shr) and
                lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64 and
                f.insts.items[lhs.b].imm_i64 == k and f.blocks.items.len > 0)
            {
                const base_x = lhs.a;
                const mask_u: u64 = ~((@as(u64, 1) << @as(u6, @intCast(k))) - 1);
                const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = @bitCast(mask_u) });
                const bb0 = &f.blocks.items[0].insts;
                var insert_at: usize = 0;
                while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                try bb0.insert(f.allocator, insert_at, new_c_id);
                f.insts.items[idx].op = .bit_and;
                f.insts.items[idx].a = base_x;
                f.insts.items[idx].b = new_c_id;
                stats.algebraic_simplified += 1;
                continue;
            }
            // Bitwise constant-mask absorption:
            //   `(x | c1) & c2`: `(c1 & c2) == c2 -> c2`; `(c1 & c2) == 0 -> x & c2`
            //   `(x & c1) | c2`: `(c1 & c2) == c1 -> c2`
            //   `(x & m) >>> s`: when `(u64(m) >> s) == 0` -> `0`
            if (lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64) {
                const c1 = f.insts.items[lhs.b].imm_i64;
                if (inst.op == .bit_and and lhs.op == .bit_or) {
                    if ((c1 & k) == k) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = k;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if ((c1 & k) == 0) {
                        inst.a = lhs.a;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                } else if (inst.op == .bit_and and lhs.op == .bit_xor and (c1 & k) == 0) {
                    // Dead XOR bits outside mask: `(x ^ c1) & c2 -> x & c2` when `(c1 & c2) == 0`!
                    inst.a = lhs.a;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (inst.op == .bit_or and lhs.op == .bit_and) {
                    if ((c1 & k) == c1) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = k;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                } else if (inst.op == .bit_and and lhs.op == .shl and c1 >= 1 and c1 < 64) {
                    const low_mask: u64 = (@as(u64, 1) << @as(u6, @intCast(c1))) - 1;
                    const ku: u64 = @bitCast(k);
                    if ((ku & ~low_mask) == 0) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                } else if (inst.op == .bit_and and lhs.op == .ushr and c1 >= 1 and c1 < 64) {
                    // Redundant mask after logical right shift: `(y >>> s) & mask -> y >>> s` when mask covers all surviving low `(64 - s)` bits!
                    const valid_bits: u64 = (@as(u64, 1) << @as(u6, @intCast(64 - c1))) - 1;
                    const ku: u64 = @bitCast(k);
                    if ((ku & valid_bits) == valid_bits) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                } else if (inst.op == .ushr and lhs.op == .bit_and and k >= 0 and k < 64) {
                    const mu: u64 = @bitCast(c1);
                    if ((mu >> @as(u6, @intCast(k))) == 0) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                } else if (inst.op == .ushr and lhs.op == .shl and k >= 1 and k <= 63 and c1 == k and f.blocks.items.len > 0) {
                    // Zero-extension shift pair `(x << k) >>> k` -> `x & ((1 << (64 - k)) - 1)` (1 instruction!)
                    const base_x = lhs.a;
                    const zext_mask: u64 = (@as(u64, 1) << @as(u6, @intCast(64 - k))) - 1;
                    const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = @bitCast(zext_mask) });
                    const bb0 = &f.blocks.items[0].insts;
                    var insert_at: usize = 0;
                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                    try bb0.insert(f.allocator, insert_at, new_c_id);
                    f.insts.items[idx].op = .bit_and;
                    f.insts.items[idx].a = base_x;
                    f.insts.items[idx].b = new_c_id;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (inst.op == .bit_and and (lhs.op == .bit_or or lhs.op == .bit_xor)) {
                    if (lhs.op == .bit_or and (c1 & k) == k) {
                        // All masked bits forced to 1 by `| c1` -> constant `k`!
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = k;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if ((c1 & k) == 0) {
                        // Bits modified by `| c1` or `^ c1` are masked away by `& k` -> `x & k`!
                        inst.a = lhs.a;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                } else if (inst.op == .bit_or and lhs.op == .bit_and) {
                    if ((c1 & ~k) == 0) {
                        // Every bit that could survive `& c1` is already forced to 1 by `| k` -> constant `k`!
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = k;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if ((c1 | k) == -1) {
                        // Every bit cleared by `& c1` is immediately forced to 1 by `| k` -> `x | k`!
                        inst.a = lhs.a;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                } else if ((inst.op == .shl and lhs.op == .shl or inst.op == .ushr and lhs.op == .ushr) and
                    c1 >= 0 and c1 < 64 and k >= 0 and k < 64 and c1 + k >= 64)
                {
                    // Shift-overflow folding: `(x << c1) << c2 -> 0` and `(x >>> c1) >>> c2 -> 0` when `c1 + c2 >= 64`!
                    inst.op = .const_i64;
                    inst.ty = .i64_t;
                    inst.a = ir.NONE_VAL;
                    inst.b = ir.NONE_VAL;
                    inst.imm_i64 = 0;
                    stats.algebraic_simplified += 1;
                    continue;
                } else if (inst.op == .shr and lhs.op == .shr and c1 >= 0 and c1 < 64 and k >= 0 and k < 64 and c1 + k >= 64 and f.blocks.items.len > 0) {
                    // Arithmetic shift-overflow clamping: `(x >> c1) >> c2 -> x >> 63` when `c1 + c2 >= 64`!
                    const base_x = lhs.a;
                    const c63_id: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = c63_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = 63 });
                    const bb0 = &f.blocks.items[0].insts;
                    var insert_at: usize = 0;
                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                    try bb0.insert(f.allocator, insert_at, c63_id);
                    f.insts.items[idx].a = base_x;
                    f.insts.items[idx].b = c63_id;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            // Constant reassociation: `(x op c1) op c2 -> x op (c1 op c2)`!
            if (lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64 and f.blocks.items.len > 0) {
                const c1 = f.insts.items[lhs.b].imm_i64;
                const reassoc: ?struct { op: ir.Opcode, val: i64 } = switch (inst.op) {
                    .add_i64 => switch (lhs.op) {
                        .add_i64 => .{ .op = .add_i64, .val = c1 +% k },
                        .sub_i64 => .{ .op = .add_i64, .val = k -% c1 },
                        else => null,
                    },
                    .sub_i64 => switch (lhs.op) {
                        .sub_i64 => .{ .op = .sub_i64, .val = c1 +% k },
                        .add_i64 => .{ .op = .add_i64, .val = c1 -% k },
                        else => null,
                    },
                    .mul_i64 => if (lhs.op == .mul_i64) .{ .op = .mul_i64, .val = c1 *% k } else null,
                    .bit_and => if (lhs.op == .bit_and) .{ .op = .bit_and, .val = c1 & k } else null,
                    .bit_or => if (lhs.op == .bit_or) .{ .op = .bit_or, .val = c1 | k } else null,
                    .bit_xor => if (lhs.op == .bit_xor) .{ .op = .bit_xor, .val = c1 ^ k } else null,
                    .shl => if (lhs.op == .shl and c1 >= 0 and c1 < 64 and k >= 0 and k < 64 and c1 + k < 64) .{ .op = .shl, .val = c1 + k } else null,
                    .shr => if (lhs.op == .shr and c1 >= 0 and c1 < 64 and k >= 0 and k < 64 and c1 + k < 64) .{ .op = .shr, .val = c1 + k } else null,
                    .ushr => if (lhs.op == .ushr and c1 >= 0 and c1 < 64 and k >= 0 and k < 64 and c1 + k < 64) .{ .op = .ushr, .val = c1 + k } else null,
                    else => null,
                };
                if (reassoc) |ra| {
                    const base_x = lhs.a;
                    const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = ra.val });
                    const bb0 = &f.blocks.items[0].insts;
                    var insert_at: usize = 0;
                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                    try bb0.insert(f.allocator, insert_at, new_c_id);
                    f.insts.items[idx].op = ra.op;
                    f.insts.items[idx].a = base_x;
                    f.insts.items[idx].b = new_c_id;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            switch (inst.op) {
                .add_i64, .sub_i64, .shl, .shr, .ushr => {
                    if (k == 0) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    // Redundant bitwise mask/set/flip before shift-left (`k in 1..63`):
                    //   `(x & M) << k -> x << k` when `(M << k) == (-1 << k)`,
                    //   `(x | M) << k -> x << k` and `(x ^ M) << k -> x << k` when `(M << k) == 0`!
                    if (inst.op == .shl and k > 0 and k < 64 and
                        (lhs.op == .bit_and or lhs.op == .bit_or or lhs.op == .bit_xor) and
                        lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64)
                    {
                        const sh: u6 = @intCast(k);
                        const mask_u: u64 = @bitCast(f.insts.items[lhs.b].imm_i64);
                        const shifted_m = mask_u << sh;
                        const redundant = if (lhs.op == .bit_and)
                            shifted_m == (@as(u64, std.math.maxInt(u64)) << sh)
                        else
                            shifted_m == 0;
                        if (redundant) {
                            inst.a = lhs.a;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                    }
                },
                .bit_or => {
                    if (k == 0) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (k == -1) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = -1;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                .bit_xor => {
                    if (k == 0) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (k == -1) {
                        inst.op = .bit_not;
                        inst.b = ir.NONE_VAL;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                .mul_i64, .div_i64 => {
                    if (k == 1) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.op == .div_i64 and k > 1 and ((@as(u64, @intCast(k)) & (@as(u64, @intCast(k)) - 1)) == 0) and isKnownNonNeg(f, inst.a, 0) and f.blocks.items.len > 0) {
                        // Provably non-negative `x / 2^s -> x >>> s` (1-cycle shift, zero signed fixup!)
                        const sh_amt: i64 = @ctz(@as(u64, @intCast(k)));
                        const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = sh_amt });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, new_c_id);
                        f.insts.items[idx].op = .ushr;
                        f.insts.items[idx].b = new_c_id;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.op == .mul_i64 and k == -1) {
                        inst.op = .neg_i64;
                        inst.b = ir.NONE_VAL;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.op == .mul_i64 and k == 0) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                .mod_i64 => {
                    if (k == 1 or k == -1) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    // Exact power-of-2 modulo elimination on left-shifted / even-factor multiples (exact for ALL 64-bit i64 including negatives!):
                    //   `(x << c1) % 2^s === 0` when `c1 >= s`, `(x * m) % 2^s === 0` when `2^s | m`!
                    if (k > 1 and ((@as(u64, @intCast(k)) & (@as(u64, @intCast(k)) - 1)) == 0) and
                        lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64)
                    {
                        const s = @ctz(@as(u64, @intCast(k)));
                        const c1 = f.insts.items[lhs.b].imm_i64;
                        const exact_zero = (lhs.op == .shl and c1 >= @as(i64, s) and c1 < 64) or
                            (lhs.op == .mul_i64 and c1 != 0 and @ctz(@as(u64, @bitCast(c1))) >= s);
                        if (exact_zero) {
                            inst.op = .const_i64;
                            inst.ty = .i64_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = 0;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                    }
                    // Exact truncated remainder sign symmetry: `x % (-d) === x % d` for all 64-bit i64 (unlocks pow2/magic div)!
                    if (k < -1 and k != std.math.minInt(i64) and f.blocks.items.len > 0) {
                        const pos_k = -k;
                        const pk_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = pk_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = pos_k });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, pk_id);
                        f.insts.items[idx].b = pk_id;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    // Exact idempotent / divisor-chain modulo: `(x % k1) % k2 === x % k2` whenever `k2 | k1`!
                    if (k != 0 and lhs.op == .mod_i64 and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and
                        f.insts.items[lhs.b].op == .const_i64)
                    {
                        const k1 = f.insts.items[lhs.b].imm_i64;
                        if (k1 != 0 and !(k1 == std.math.minInt(i64) and k == -1) and @rem(k1, k) == 0) {
                            inst.a = lhs.a;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                    }
                    // Exact power-of-2 multiple modulo zeroing: `(x << s) % 2^m === 0` and `(x * (c * 2^s)) % 2^m === 0` for `s >= m`!
                    if (k > 1 and ((@as(u64, @intCast(k)) & (@as(u64, @intCast(k)) - 1)) == 0)) {
                        const m: u6 = @intCast(@ctz(@as(u64, @intCast(k))));
                        const is_zero_mod = (lhs.op == .shl and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64 and
                            f.insts.items[lhs.b].imm_i64 >= m and f.insts.items[lhs.b].imm_i64 <= 63) or
                            (lhs.op == .mul_i64 and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64 and
                                f.insts.items[lhs.b].imm_i64 != 0 and @ctz(@as(u64, @bitCast(f.insts.items[lhs.b].imm_i64))) >= m);
                        if (is_zero_mod) {
                            inst.op = .const_i64;
                            inst.ty = .i64_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = 0;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                    }
                    if (k > 1 and ((@as(u64, @intCast(k)) & (@as(u64, @intCast(k)) - 1)) == 0) and isKnownNonNeg(f, inst.a, 0) and f.blocks.items.len > 0) {
                        // Provably non-negative `x % 2^s -> x & (2^s - 1)` (1-cycle AND, zero signed fixup!)
                        const mask_val: i64 = k - 1;
                        const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                        try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = mask_val });
                        const bb0 = &f.blocks.items[0].insts;
                        var insert_at: usize = 0;
                        while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                        try bb0.insert(f.allocator, insert_at, new_c_id);
                        f.insts.items[idx].op = .bit_and;
                        f.insts.items[idx].b = new_c_id;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                .bit_and => {
                    if (k == -1) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (k == 0) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                .math_min => {
                    if (inst.ty == .i64_t and k == std.math.maxInt(i64)) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.ty == .i64_t and k == std.math.minInt(i64)) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = std.math.minInt(i64);
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.ty == .i64_t and lhs.op == .math_min and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64) {
                        // `min(min(x, c1), k) -> min(x, min(c1, k))`!
                        const c1 = f.insts.items[lhs.b].imm_i64;
                        if (c1 <= k) {
                            try recordRemap(allocator, &remap, n, inst.id, inst.a);
                            inst.dead = true;
                        } else {
                            inst.a = lhs.a;
                        }
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.ty == .i64_t and lhs.op == .math_max and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64 and f.insts.items[lhs.b].imm_i64 >= k) {
                        // `min(max(x, c1), k) === k` when `c1 >= k`!
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = k;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                .math_max => {
                    if (inst.ty == .i64_t and k == std.math.minInt(i64)) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.a);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.ty == .i64_t and k == std.math.maxInt(i64)) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = std.math.maxInt(i64);
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.ty == .i64_t and lhs.op == .math_max and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64) {
                        // `max(max(x, c1), k) -> max(x, max(c1, k))`!
                        const c1 = f.insts.items[lhs.b].imm_i64;
                        if (c1 >= k) {
                            try recordRemap(allocator, &remap, n, inst.id, inst.a);
                            inst.dead = true;
                        } else {
                            inst.a = lhs.a;
                        }
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.ty == .i64_t and lhs.op == .math_min and lhs.a != ir.NONE_VAL and lhs.b != ir.NONE_VAL and f.insts.items[lhs.b].op == .const_i64 and f.insts.items[lhs.b].imm_i64 <= k) {
                        // `max(min(x, c1), k) === k` when `c1 <= k`!
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = k;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                else => {},
            }
        }
        if (lhs.op == .const_i64) {
            const k = lhs.imm_i64;
            switch (inst.op) {
                .add_i64, .bit_or, .bit_xor => {
                    if (k == 0) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.b);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                .sub_i64 => {
                    if (k == 0) {
                        inst.op = .neg_i64;
                        inst.a = inst.b;
                        inst.b = ir.NONE_VAL;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                .mul_i64 => {
                    if (k == 1) {
                        try recordRemap(allocator, &remap, n, inst.id, inst.b);
                        inst.dead = true;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (k == -1) {
                        inst.op = .neg_i64;
                        inst.a = inst.b;
                        inst.b = ir.NONE_VAL;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (k == 0) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                .shl, .shr, .ushr => {
                    if (k == 0) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = 0;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                    if (inst.op == .shr and k == -1) {
                        inst.op = .const_i64;
                        inst.ty = .i64_t;
                        inst.a = ir.NONE_VAL;
                        inst.b = ir.NONE_VAL;
                        inst.imm_i64 = -1;
                        stats.algebraic_simplified += 1;
                        continue;
                    }
                },
                else => {},
            }
            // Canonicalize commutative ops & comparisons so constant is on RHS (enables immediate folding in backends!).
            if (rhs.op != .const_i64) {
                if (inst.op == .add_i64 or inst.op == .mul_i64 or inst.op == .bit_and or inst.op == .bit_or or inst.op == .bit_xor) {
                    const tmp = inst.a;
                    inst.a = inst.b;
                    inst.b = tmp;
                } else if (swapCmpOpcode(inst.op)) |swapped| {
                    const tmp = inst.a;
                    inst.a = inst.b;
                    inst.b = tmp;
                    inst.op = swapped;
                }
            }
        }
        // 3. Exact IEEE-754 floating-point algebraic identities & power-of-2 reciprocal strength reduction.
        if (rhs.op == .const_f64) {
            const k = rhs.imm_f64;
            if (inst.op == .math_pow) {
                if (k == 0.0) {
                    // ECMAScript: `Math.pow(x, 0) === 1` for ALL x (including NaN and Infinity)!
                    inst.op = .const_f64;
                    inst.ty = .f64_t;
                    inst.a = ir.NONE_VAL;
                    inst.b = ir.NONE_VAL;
                    inst.imm_f64 = 1.0;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (k == 1.0) {
                    try recordRemap(allocator, &remap, n, inst.id, inst.a);
                    inst.dead = true;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (k == 2.0) {
                    // Bit-for-bit identical to `pow(x, 2.0)` for all IEEE-754 f64 (finite, ±0, ±Inf, NaN)!
                    inst.op = .mul_f64;
                    inst.b = inst.a;
                    stats.algebraic_simplified += 1;
                    continue;
                }
                if (k == -1.0 and f.blocks.items.len > 0) {
                    // Bit-for-bit identical to `pow(x, -1.0)` for all IEEE-754 f64 (including ±0 -> ±Inf, ±Inf -> ±0, NaN)!
                    const base_x = inst.a;
                    const one_id: ir.ValueId = @intCast(f.insts.items.len);
                    try f.insts.append(f.allocator, .{ .id = one_id, .op = .const_f64, .ty = .f64_t, .imm_f64 = 1.0 });
                    const bb0 = &f.blocks.items[0].insts;
                    var insert_at: usize = 0;
                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                    try bb0.insert(f.allocator, insert_at, one_id);
                    f.insts.items[idx].op = .div_f64;
                    f.insts.items[idx].a = one_id;
                    f.insts.items[idx].b = base_x;
                    stats.algebraic_simplified += 1;
                    continue;
                }
            }
            if ((inst.op == .mul_f64 or inst.op == .div_f64) and k == 1.0) {
                try recordRemap(allocator, &remap, n, inst.id, inst.a);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            }
            if ((inst.op == .mul_f64 or inst.op == .div_f64) and k == -1.0) {
                inst.op = .neg_f64;
                inst.b = ir.NONE_VAL;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (inst.op == .mul_f64 and k == 2.0) {
                inst.op = .add_f64;
                inst.b = inst.a;
                stats.algebraic_simplified += 1;
                continue;
            }
            if ((inst.op == .mul_f64 or inst.op == .div_f64) and lhs.op == .neg_f64 and lhs.a != ir.NONE_VAL and f.blocks.items.len > 0) {
                // IEEE-754 exact: `(-x) * c === x * (-c)` and `(-x) / c === x / (-c)`!
                const base_x = lhs.a;
                const nc_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = nc_id, .op = .const_f64, .ty = .f64_t, .imm_f64 = -k });
                const bb0 = &f.blocks.items[0].insts;
                var insert_at: usize = 0;
                while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                try bb0.insert(f.allocator, insert_at, nc_id);
                f.insts.items[idx].a = base_x;
                f.insts.items[idx].b = nc_id;
                stats.algebraic_simplified += 1;
                continue;
            }
            if (inst.op == .div_f64 and isExactF64Pow2(k) and k != 1.0 and f.blocks.items.len > 0) {
                // Bit-for-bit identical in IEEE-754 for normal powers of 2: x / 2^p == x * 2^-p!
                const recip = 1.0 / k;
                const inv_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = inv_id, .op = .const_f64, .ty = .f64_t, .imm_f64 = recip });
                // Insert at the top of bb0 (after params) so inv_id is defined before all uses in bb0 and dominates all blocks.
                const bb0 = &f.blocks.items[0].insts;
                var insert_at: usize = 0;
                while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                try bb0.insert(f.allocator, insert_at, inv_id);
                // Re-fetch inst after f.insts append may have reallocated.
                f.insts.items[idx].op = .mul_f64;
                f.insts.items[idx].b = inv_id;
                stats.algebraic_simplified += 1;
                continue;
            }
        } else if (lhs.op == .const_f64 and inst.op == .mul_f64) {
            if (lhs.imm_f64 == 1.0) {
                try recordRemap(allocator, &remap, n, inst.id, inst.b);
                inst.dead = true;
                stats.algebraic_simplified += 1;
                continue;
            } else if (lhs.imm_f64 == -1.0) {
                inst.op = .neg_f64;
                inst.a = inst.b;
                inst.b = ir.NONE_VAL;
                stats.algebraic_simplified += 1;
                continue;
            } else if (lhs.imm_f64 == 2.0) {
                inst.op = .add_f64;
                inst.a = inst.b;
                stats.algebraic_simplified += 1;
                continue;
            }
        }
    }
    if (remap) |r| applyValueRemap(f, r);
}

// ============================================================================
// Pass 5: CFG Simplification (Trampoline Forwarding + Unreachable Pruning)
// ============================================================================

fn singleJumpTarget(f: *const ir.FunctionIr, bid: ir.BlockId) ?ir.BlockId {
    const blk = &f.blocks.items[bid];
    if (blk.is_dead) return null;
    var target: ?ir.BlockId = null;
    for (blk.insts.items) |iid| {
        const ins = f.insts.items[iid];
        if (ins.dead) continue;
        if (ins.op == .br and target == null) {
            target = ins.target_block;
        } else {
            return null;
        }
    }
    return target;
}

fn simplifyCfg(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const nb = f.blocks.items.len;
    if (nb == 0) return;

    // 1. Forward jumps through pure trampoline blocks (bounded steps to avoid cycles).
    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        for (blk.insts.items) |iid| {
            const ins = &f.insts.items[iid];
            if (ins.dead) continue;
            if (ins.op == .br) {
                var cur = ins.target_block;
                var hops: usize = 0;
                while (hops < 8) : (hops += 1) {
                    const nxt = singleJumpTarget(f, cur) orelse break;
                    if (nxt == cur or nxt == blk.id) break;
                    cur = nxt;
                }
                if (cur != ins.target_block) {
                    ins.target_block = cur;
                    stats.branches_folded += 1;
                }
            } else if (ins.op == .br_if) {
                if (ins.target_block == ins.else_block) {
                    ins.op = .br;
                    ins.a = ir.NONE_VAL;
                    ins.else_block = 0;
                    stats.branches_folded += 1;
                    continue;
                }
                for ([_]*ir.BlockId{ &ins.target_block, &ins.else_block }) |tp| {
                    var cur = tp.*;
                    var hops: usize = 0;
                    while (hops < 8) : (hops += 1) {
                        const nxt = singleJumpTarget(f, cur) orelse break;
                        if (nxt == cur) break;
                        cur = nxt;
                    }
                    if (cur != tp.*) {
                        tp.* = cur;
                        stats.branches_folded += 1;
                    }
                }
            }
        }
    }

    // 2. Reachability BFS from bb0.
    const reachable = try allocator.alloc(bool, nb);
    defer allocator.free(reachable);
    @memset(reachable, false);

    var queue: std.ArrayListUnmanaged(ir.BlockId) = .empty;
    defer queue.deinit(allocator);
    reachable[0] = true;
    try queue.append(allocator, 0);

    var qidx: usize = 0;
    while (qidx < queue.items.len) : (qidx += 1) {
        const bid = queue.items[qidx];
        const blk = &f.blocks.items[bid];
        for (blk.insts.items) |iid| {
            const ins = f.insts.items[iid];
            if (ins.dead) continue;
            if (ins.op == .br and !reachable[ins.target_block]) {
                reachable[ins.target_block] = true;
                try queue.append(allocator, ins.target_block);
            } else if (ins.op == .br_if) {
                if (!reachable[ins.target_block]) {
                    reachable[ins.target_block] = true;
                    try queue.append(allocator, ins.target_block);
                }
                if (!reachable[ins.else_block]) {
                    reachable[ins.else_block] = true;
                    try queue.append(allocator, ins.else_block);
                }
            }
            if (ins.catch_block) |cb| {
                if (!reachable[cb]) {
                    reachable[cb] = true;
                    try queue.append(allocator, cb);
                }
            }
        }
    }

    for (f.blocks.items, 0..) |*blk, bid| {
        if (!blk.is_dead and !reachable[bid]) {
            blk.is_dead = true;
            stats.blocks_pruned += 1;
            for (blk.insts.items) |iid| {
                if (!f.insts.items[iid].dead) {
                    f.insts.items[iid].dead = true;
                    stats.dead_insts_removed += 1;
                }
            }
        }
    }

    // 2.5. Pure-ALU Diamond & Triangle Branch-to-`select` If-Conversion:
    // - Diamond: A ends in `br_if(cond, T, E)` where T and E each have 1 pred, hold only pure non-trapping
    //   ALU/consts/load_local + a single `store_local(slot, v)` to the SAME slot, and both jump to M ->
    //   hoist pure ops, emit `select(cond, v_t, v_e)` + `store_local(slot, sel)` + `br M`.
    // - Triangle: A ends in `br_if(cond, T, M)` (or `br_if(cond, M, E)`) where the single arm has 1 pred,
    //   pure non-trapping ops + single `store_local(slot, v)` + `br M` ->
    //   emit `old = load_local(slot)`, hoist arm ops, emit `select(cond, v, old)` + `store_local(slot, sel)` + `br M`!
    const pred_count = try allocator.alloc(u32, nb);
    defer allocator.free(pred_count);
    @memset(pred_count, 0);
    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        for (blk.insts.items) |iid| {
            const ins = f.insts.items[iid];
            if (ins.dead) continue;
            if (ins.op == .br) pred_count[ins.target_block] += 1;
            if (ins.op == .br_if) {
                pred_count[ins.target_block] += 1;
                pred_count[ins.else_block] += 1;
            }
            if (ins.catch_block) |cb| pred_count[cb] += 1;
        }
    }

    const ArmInfo = struct {
        slot: ir.ValueId,
        val: ir.ValueId,
        merge_bb: ir.BlockId,
        store_id: ir.ValueId,
        br_id: ir.ValueId,
        has_non_const: bool,
    };
    const isSpeculatableArmOp = struct {
        fn check(op: ir.Opcode) bool {
            return switch (op) {
                .const_i64, .const_f64, .const_bool,
                .add_i64, .sub_i64, .mul_i64, .neg_i64,
                .bit_and, .bit_or, .bit_xor, .bit_not, .shl, .shr, .ushr,
                .add_f64, .sub_f64, .mul_f64, .neg_f64,
                .math_abs, .math_min, .math_max, .math_imul, .math_clz32,
                .math_floor, .math_ceil, .math_trunc, .math_fround, .math_sqrt,
                .i64_to_f64, .select, .load_local,
                .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge,
                => true,
                else => false,
            };
        }
    }.check;
    const inspectArm = struct {
        fn run(func: *const ir.FunctionIr, bid: ir.BlockId) ?ArmInfo {
            const blk = &func.blocks.items[bid];
            if (blk.is_dead or blk.is_catch_pad) return null;
            var store_id: ir.ValueId = ir.NONE_VAL;
            var br_id: ir.ValueId = ir.NONE_VAL;
            var op_cnt: usize = 0;
            var has_non_const = false;
            for (blk.insts.items) |iid| {
                const ins = func.insts.items[iid];
                if (ins.dead) continue;
                if (isSpeculatableArmOp(ins.op)) {
                    if (store_id != ir.NONE_VAL or br_id != ir.NONE_VAL) return null;
                    op_cnt += 1;
                    if (op_cnt > 4) return null;
                    if (ins.op != .const_i64 and ins.op != .const_f64 and ins.op != .const_bool) {
                        has_non_const = true;
                    }
                } else if (ins.op == .store_local) {
                    if (store_id != ir.NONE_VAL or br_id != ir.NONE_VAL) return null;
                    store_id = iid;
                } else if (ins.op == .br) {
                    if (br_id != ir.NONE_VAL) return null;
                    br_id = iid;
                } else {
                    return null;
                }
            }
            if (store_id == ir.NONE_VAL or br_id == ir.NONE_VAL) return null;
            const st = func.insts.items[store_id];
            const br = func.insts.items[br_id];
            return .{
                .slot = st.a,
                .val = st.b,
                .merge_bb = br.target_block,
                .store_id = store_id,
                .br_id = br_id,
                .has_non_const = has_non_const,
            };
        }
    }.run;

    for (f.blocks.items, 0..) |*blk_a, aid| {
        if (blk_a.is_dead) continue;
        var last_live: ?ir.ValueId = null;
        var scan_i = blk_a.insts.items.len;
        while (scan_i > 0) {
            scan_i -= 1;
            const cid = blk_a.insts.items[scan_i];
            if (!f.insts.items[cid].dead) {
                last_live = cid;
                break;
            }
        }
        const term_id = last_live orelse continue;
        const term = f.insts.items[term_id];
        if (term.op != .br_if or term.a == ir.NONE_VAL) continue;
        const t_bb = term.target_block;
        const e_bb = term.else_block;
        if (t_bb == e_bb or t_bb == 0 or e_bb == 0 or t_bb == aid or e_bb == aid) continue;

        // Case A: Diamond if-conversion (`br_if(cond, T, E)`, both T and E -> M).
        if (pred_count[t_bb] == 1 and pred_count[e_bb] == 1) {
            if (inspectArm(f, t_bb)) |t_arm| {
                if (inspectArm(f, e_bb)) |e_arm| {
                    if (t_arm.slot == e_arm.slot and t_arm.merge_bb == e_arm.merge_bb) {
                        const slot_ty = f.insts.items[t_arm.slot].ty;
                        if ((slot_ty == .i64_t or slot_ty == .f64_t or slot_ty == .bool_t or slot_ty == .js_string_t) and
                            f.insts.items[t_arm.val].ty == slot_ty and f.insts.items[e_arm.val].ty == slot_ty)
                        {
                            f.insts.items[term_id].dead = true;
                            var const_pos: usize = 0;
                            while (const_pos < blk_a.insts.items.len and f.insts.items[blk_a.insts.items[const_pos]].op == .param) : (const_pos += 1) {}
                            for ([_]ir.BlockId{ t_bb, e_bb }) |arm_bid| {
                                for (f.blocks.items[arm_bid].insts.items) |ciid| {
                                    const ci = f.insts.items[ciid];
                                    if (ci.dead or ci.op == .store_local or ci.op == .br) continue;
                                    if (ci.op == .const_i64 or ci.op == .const_f64 or ci.op == .const_bool) {
                                        try blk_a.insts.insert(f.allocator, const_pos, ciid);
                                        const_pos += 1;
                                    } else {
                                        try blk_a.insts.append(f.allocator, ciid);
                                    }
                                }
                            }
                            const sel_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = sel_id, .op = .select, .ty = slot_ty, .a = term.a, .b = t_arm.val, .c = e_arm.val });
                            try blk_a.insts.append(f.allocator, sel_id);
                            const st_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = st_id, .op = .store_local, .ty = .void_t, .a = t_arm.slot, .b = sel_id });
                            try blk_a.insts.append(f.allocator, st_id);
                            const br_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = br_id, .op = .br, .ty = .void_t, .target_block = t_arm.merge_bb });
                            try blk_a.insts.append(f.allocator, br_id);

                            f.insts.items[t_arm.store_id].dead = true;
                            f.insts.items[t_arm.br_id].dead = true;
                            f.insts.items[e_arm.store_id].dead = true;
                            f.insts.items[e_arm.br_id].dead = true;
                            f.blocks.items[t_bb].is_dead = true;
                            f.blocks.items[e_bb].is_dead = true;
                            pred_count[t_bb] = 0;
                            pred_count[e_bb] = 0;
                            if (pred_count[t_arm.merge_bb] > 0) pred_count[t_arm.merge_bb] -= 1;
                            stats.branches_folded += 1;
                            stats.blocks_pruned += 2;
                            continue;
                        }
                    }
                }
            }
        }

        // Case B: Triangle if-conversion (`if (cond) slot = val;` -> `select(cond, val, load_local(slot))`!).
        // Matches either `T -> E` (true-arm triangle) or `E -> T` (false-arm triangle).
        const tri: ?struct { arm_bb: ir.BlockId, merge_bb: ir.BlockId, is_true_arm: bool, info: ArmInfo } = blk_tri: {
            if (pred_count[t_bb] == 1) {
                if (inspectArm(f, t_bb)) |t_arm| {
                    if (t_arm.merge_bb == e_bb) break :blk_tri .{ .arm_bb = t_bb, .merge_bb = e_bb, .is_true_arm = true, .info = t_arm };
                }
            }
            if (pred_count[e_bb] == 1) {
                if (inspectArm(f, e_bb)) |e_arm| {
                    if (e_arm.merge_bb == t_bb) break :blk_tri .{ .arm_bb = e_bb, .merge_bb = t_bb, .is_true_arm = false, .info = e_arm };
                }
            }
            break :blk_tri null;
        };
        if (tri) |tr| {
            const slot_ty = f.insts.items[tr.info.slot].ty;
            if ((slot_ty == .i64_t or slot_ty == .f64_t or slot_ty == .bool_t or slot_ty == .js_string_t) and
                f.insts.items[tr.info.val].ty == slot_ty)
            {
                f.insts.items[term_id].dead = true;
                var const_pos: usize = 0;
                while (const_pos < blk_a.insts.items.len and f.insts.items[blk_a.insts.items[const_pos]].op == .param) : (const_pos += 1) {}
                for (f.blocks.items[tr.arm_bb].insts.items) |ciid| {
                    const ci = f.insts.items[ciid];
                    if (ci.dead or ci.op == .store_local or ci.op == .br) continue;
                    if (ci.op == .const_i64 or ci.op == .const_f64 or ci.op == .const_bool) {
                        try blk_a.insts.insert(f.allocator, const_pos, ciid);
                        const_pos += 1;
                    } else {
                        try blk_a.insts.append(f.allocator, ciid);
                    }
                }
                const old_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = old_id, .op = .load_local, .ty = slot_ty, .a = tr.info.slot });
                try blk_a.insts.append(f.allocator, old_id);
                const sel_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{
                    .id = sel_id,
                    .op = .select,
                    .ty = slot_ty,
                    .a = term.a,
                    .b = if (tr.is_true_arm) tr.info.val else old_id,
                    .c = if (tr.is_true_arm) old_id else tr.info.val,
                });
                try blk_a.insts.append(f.allocator, sel_id);
                const st_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = st_id, .op = .store_local, .ty = .void_t, .a = tr.info.slot, .b = sel_id });
                try blk_a.insts.append(f.allocator, st_id);
                const br_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = br_id, .op = .br, .ty = .void_t, .target_block = tr.merge_bb });
                try blk_a.insts.append(f.allocator, br_id);

                f.insts.items[tr.info.store_id].dead = true;
                f.insts.items[tr.info.br_id].dead = true;
                f.blocks.items[tr.arm_bb].is_dead = true;
                pred_count[tr.arm_bb] = 0;
                if (pred_count[tr.merge_bb] > 0) pred_count[tr.merge_bb] -= 1;
                stats.branches_folded += 1;
                stats.blocks_pruned += 1;
            }
        }
    }

    // 3. Linear block merging: if live block A ends with unconditional `br B` and B has exactly
    // 1 predecessor (A) and is not bb0 or a catch pad, merge B into A!

    for (f.blocks.items, 0..) |*blk_a, aid| {
        if (blk_a.is_dead) continue;
        var merged = true;
        while (merged) {
            merged = false;
            var last_live_idx: ?usize = null;
            var idx_scan = blk_a.insts.items.len;
            while (idx_scan > 0) {
                idx_scan -= 1;
                if (!f.insts.items[blk_a.insts.items[idx_scan]].dead) {
                    last_live_idx = idx_scan;
                    break;
                }
            }
            const li = last_live_idx orelse break;
            const term_id = blk_a.insts.items[li];
            const term = f.insts.items[term_id];
            if (term.op != .br) break;
            const bid = term.target_block;
            if (bid == 0 or bid == aid or f.blocks.items[bid].is_dead or f.blocks.items[bid].is_catch_pad) break;
            if (pred_count[bid] != 1) break;

            // Kill `br B`, splice B's live instructions into A, and mark B dead!
            f.insts.items[term_id].dead = true;
            for (f.blocks.items[bid].insts.items) |biid| {
                if (!f.insts.items[biid].dead) {
                    try blk_a.insts.append(f.allocator, biid);
                }
            }
            f.blocks.items[bid].insts.clearRetainingCapacity();
            f.blocks.items[bid].is_dead = true;
            pred_count[bid] = 0;
            stats.blocks_pruned += 1;
            merged = true;
        }
    }

    // 4. Tail-return duplication: if block A jumps unconditionally to a tiny shared return block B
    // containing ONLY a `ret` (returning void or a value defined outside B, or 1 inline const + ret),
    // replace `br B` with direct `ret` to eliminate the extra jump on early returns!
    for (f.blocks.items, 0..) |*blk_a, aid| {
        if (blk_a.is_dead) continue;
        var last_live_idx: ?usize = null;
        var idx_scan = blk_a.insts.items.len;
        while (idx_scan > 0) {
            idx_scan -= 1;
            if (!f.insts.items[blk_a.insts.items[idx_scan]].dead) {
                last_live_idx = idx_scan;
                break;
            }
        }
        const li = last_live_idx orelse continue;
        const term_id = blk_a.insts.items[li];
        const term = f.insts.items[term_id];
        if (term.op != .br) continue;
        const bid = term.target_block;
        if (bid == 0 or bid == aid or f.blocks.items[bid].is_dead or f.blocks.items[bid].is_catch_pad) continue;
        var live_b: [2]ir.ValueId = undefined;
        var live_cnt: usize = 0;
        var too_big = false;
        for (f.blocks.items[bid].insts.items) |biid| {
            if (f.insts.items[biid].dead) continue;
            if (live_cnt >= 2) {
                too_big = true;
                break;
            }
            live_b[live_cnt] = biid;
            live_cnt += 1;
        }
        if (too_big or live_cnt == 0) continue;
        const ret_inst = f.insts.items[live_b[live_cnt - 1]];
        if (ret_inst.op != .ret) continue;
        if (live_cnt == 1) {
            // B is purely `ret v` (with v dominating B, hence defined before A's jump if not defined in B).
            if (ret_inst.a != ir.NONE_VAL and ret_inst.a == live_b[0]) continue;
            f.insts.items[term_id].op = .ret;
            f.insts.items[term_id].a = ret_inst.a;
            f.insts.items[term_id].target_block = 0;
            if (pred_count[bid] > 0) pred_count[bid] -= 1;
            stats.branches_folded += 1;
        } else if (live_cnt == 2) {
            const c_inst = f.insts.items[live_b[0]];
            if ((c_inst.op == .const_i64 or c_inst.op == .const_f64 or c_inst.op == .const_bool) and ret_inst.a == live_b[0]) {
                const dup_c: ir.ValueId = @intCast(f.insts.items.len);
                var cloned_c = c_inst;
                cloned_c.id = dup_c;
                try f.insts.append(f.allocator, cloned_c);
                try blk_a.insts.insert(f.allocator, li, dup_c);
                f.insts.items[term_id].op = .ret;
                f.insts.items[term_id].a = dup_c;
                f.insts.items[term_id].target_block = 0;
                if (pred_count[bid] > 0) pred_count[bid] -= 1;
                stats.branches_folded += 1;
            }
        }
    }
}

// ============================================================================
// Pass 6: Escape-Driven Stack Promotion & Full SROA (Scalar Replacement)
// ============================================================================

fn promoteNonEscapingObjectsAndSroa(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    if (n == 0) return;

    const escapes = try allocator.alloc(bool, n);
    defer allocator.free(escapes);
    @memset(escapes, false);

    // Allowlist-safe escape analysis: only `load_field.a`, `store_field.a`, and `shape_guard.a`
    // are proven non-escaping object receiver positions. Any other use (including `set_elem.c`,
    // `set_packed_elem.c`, `packed_array_fill.b`, `set_prop_ic.a`, `get_prop_ic.a`, `print_*_raw`,
    // calls, returns, selects, stores) marks the value as escaping!
    for (f.insts.items) |inst| {
        if (inst.dead) continue;
        switch (inst.op) {
            .load_field, .shape_guard => {},
            .store_field => {
                if (inst.b != ir.NONE_VAL) escapes[inst.b] = true;
            },
            .call_static, .call_closure, .call_rt => {
                if (inst.a != ir.NONE_VAL) escapes[inst.a] = true;
                for (f.argSlice(inst)) |arg| escapes[arg] = true;
            },
            else => {
                if (inst.a != ir.NONE_VAL) escapes[inst.a] = true;
                if (inst.b != ir.NONE_VAL) escapes[inst.b] = true;
                if (inst.c != ir.NONE_VAL) escapes[inst.c] = true;
            },
        }
    }

    for (f.insts.items) |*inst| {
        if (!inst.dead and inst.op == .alloc_aot_obj and !escapes[inst.id]) {
            inst.op = .alloc_stack_obj;
            stats.allocs_stack_promoted += 1;
        }
    }

    // Intra-block SROA store-to-load forwarding for stack-promoted objects (batched O(I) remap).
    const SlotKey = struct { obj: ir.ValueId, slot: u16 };
    var known = std.AutoHashMap(SlotKey, ir.ValueId).init(allocator);
    defer known.deinit();
    var sroa_remap: ?[]ir.ValueId = null;
    defer if (sroa_remap) |r| allocator.free(r);

    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        known.clearRetainingCapacity();
        for (blk.insts.items) |iid| {
            const inst = &f.insts.items[iid];
            if (inst.dead) continue;
            if (inst.op == .store_field and inst.a != ir.NONE_VAL and f.insts.items[inst.a].op == .alloc_stack_obj) {
                const val = if (sroa_remap) |r| resolveRemap(r, inst.b) else inst.b;
                try known.put(.{ .obj = inst.a, .slot = inst.slot_index }, val);
            } else if (inst.op == .load_field and inst.a != ir.NONE_VAL and f.insts.items[inst.a].op == .alloc_stack_obj) {
                if (known.get(.{ .obj = inst.a, .slot = inst.slot_index })) |val| {
                    if (sroa_remap == null) {
                        const buf = try allocator.alloc(ir.ValueId, n);
                        @memset(buf, ir.NONE_VAL);
                        sroa_remap = buf;
                    }
                    sroa_remap.?[inst.id] = resolveRemap(sroa_remap.?, val);
                    inst.dead = true;
                    stats.loads_forwarded += 1;
                }
            }
        }
    }
    if (sroa_remap) |r| applyValueRemap(f, r);

    // Full scalar replacement: if a stack-promoted object has NO remaining non-store uses,
    // eliminate all its `store_field`s and the `alloc_stack_obj` completely (0 stack bytes, 0 insns)!
    const has_read = try allocator.alloc(bool, n);
    defer allocator.free(has_read);
    @memset(has_read, false);

    for (f.insts.items) |inst| {
        if (inst.dead) continue;
        if (inst.op == .store_field) {
            if (inst.b != ir.NONE_VAL) has_read[inst.b] = true;
            continue;
        }
        if (inst.op == .shape_guard) continue;
        if (inst.a != ir.NONE_VAL) has_read[inst.a] = true;
        if (inst.b != ir.NONE_VAL) has_read[inst.b] = true;
        if (inst.c != ir.NONE_VAL) has_read[inst.c] = true;
        for (f.argSlice(inst)) |arg| has_read[arg] = true;
    }

    for (f.insts.items) |*inst| {
        if (!inst.dead and inst.op == .alloc_stack_obj and !has_read[inst.id]) {
            const obj_id = inst.id;
            for (f.insts.items) |*other| {
                if (!other.dead and (other.op == .store_field or other.op == .shape_guard) and other.a == obj_id) {
                    other.dead = true;
                    stats.dead_insts_removed += 1;
                }
            }
            inst.dead = true;
            stats.allocs_eliminated += 1;
        }
    }

    // Cross-block SROA: for any remaining non-escaping `alloc_stack_obj` whose
    // only remaining uses across the whole CFG are `load_field`/`store_field`/`shape_guard`
    // with consistent per-slot types, lower each slot into a scalar `alloc_local` in `bb0`
    // so downstream `mem2reg`, GVN, and LICM optimize its fields across branches & loops!
    if (f.blocks.items.len > 0 and !f.blocks.items[0].is_dead) {
        const orig_inst_count = f.insts.items.len;
        for (0..orig_inst_count) |oid_u| {
            const oid: ir.ValueId = @intCast(oid_u);
            if (f.insts.items[oid].dead or f.insts.items[oid].op != .alloc_stack_obj) continue;

            var slot_types: [16]?ir.ValType = @splat(null);
            var can_split = true;
            var any_field_op = false;
            for (f.insts.items[0..orig_inst_count]) |other| {
                if (other.dead) continue;
                var uses_oid = false;
                if (other.a == oid or other.b == oid or other.c == oid) uses_oid = true;
                if (!uses_oid) {
                    for (f.argSlice(other)) |arg| {
                        if (arg == oid) {
                            uses_oid = true;
                            break;
                        }
                    }
                }
                if (!uses_oid) continue;
                switch (other.op) {
                    .shape_guard => {
                        if (other.a != oid or other.b == oid or other.c == oid) {
                            can_split = false;
                            break;
                        }
                    },
                    .load_field => {
                        if (other.a != oid or other.b == oid or other.c == oid or other.slot_index >= 16) {
                            can_split = false;
                            break;
                        }
                        any_field_op = true;
                        if (slot_types[other.slot_index]) |prev_ty| {
                            if (prev_ty != other.ty) {
                                can_split = false;
                                break;
                            }
                        } else {
                            slot_types[other.slot_index] = other.ty;
                        }
                    },
                    .store_field => {
                        if (other.a != oid or other.b == oid or other.c == oid or other.b == ir.NONE_VAL or other.slot_index >= 16) {
                            can_split = false;
                            break;
                        }
                        any_field_op = true;
                        const val_ty = f.insts.items[other.b].ty;
                        if (slot_types[other.slot_index]) |prev_ty| {
                            if (prev_ty != val_ty) {
                                can_split = false;
                                break;
                            }
                        } else {
                            slot_types[other.slot_index] = val_ty;
                        }
                    },
                    else => {
                        can_split = false;
                        break;
                    },
                }
            }
            if (!can_split or !any_field_op) continue;

            // Allocate one scalar `alloc_local` per referenced slot in `bb0` (right after `.param`s).
            var local_for_slot: [16]ir.ValueId = @splat(ir.NONE_VAL);
            var insert_pos: usize = 0;
            while (insert_pos < f.blocks.items[0].insts.items.len and
                f.insts.items[f.blocks.items[0].insts.items[insert_pos]].op == .param) : (insert_pos += 1)
            {}
            for (slot_types, 0..) |sty_opt, si| {
                const sty = sty_opt orelse continue;
                const loc_id: ir.ValueId = @intCast(f.insts.items.len);
                try f.insts.append(f.allocator, .{ .id = loc_id, .op = .alloc_local, .ty = sty, .imm_i64 = 0 });
                try f.blocks.items[0].insts.insert(f.allocator, insert_pos, loc_id);
                insert_pos += 1;
                local_for_slot[si] = loc_id;
            }

            // Emit zero/undefined initializers for every split slot at the original `alloc_stack_obj`
            // site so re-entering the allocation inside a loop never reads stale field values from a
            // previous iteration!
            blk_find: for (f.blocks.items) |*blk| {
                if (blk.is_dead) continue;
                for (blk.insts.items, 0..) |biid, pos| {
                    if (biid == oid) {
                        var init_insert_pos = pos + 1;
                        for (slot_types, 0..) |sty_opt, si| {
                            const sty = sty_opt orelse continue;
                            const init_val_id: ir.ValueId = @intCast(f.insts.items.len);
                            const init_inst: ir.Inst = switch (sty) {
                                .f64_t => .{ .id = init_val_id, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 },
                                .bool_t => .{ .id = init_val_id, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 },
                                .nanbox_t => .{ .id = init_val_id, .op = .const_undef, .ty = .nanbox_t },
                                else => .{ .id = init_val_id, .op = .const_i64, .ty = sty, .imm_i64 = 0 },
                            };
                            try f.insts.append(f.allocator, init_inst);
                            try blk.insts.insert(f.allocator, init_insert_pos, init_val_id);
                            init_insert_pos += 1;
                            const st_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{
                                .id = st_id,
                                .op = .store_local,
                                .ty = .void_t,
                                .a = local_for_slot[si],
                                .b = init_val_id,
                            });
                            try blk.insts.insert(f.allocator, init_insert_pos, st_id);
                            init_insert_pos += 1;
                        }
                        break :blk_find;
                    }
                }
            }

            // Rewrite all `load_field`/`store_field` to `load_local`/`store_local` and remove `shape_guard` + `alloc_stack_obj`.
            for (f.insts.items[0..orig_inst_count]) |*other| {
                if (other.dead) continue;
                if (other.op == .load_field and other.a == oid) {
                    other.op = .load_local;
                    other.a = local_for_slot[other.slot_index];
                    other.slot_index = 0;
                } else if (other.op == .store_field and other.a == oid) {
                    other.op = .store_local;
                    other.a = local_for_slot[other.slot_index];
                    other.slot_index = 0;
                } else if (other.op == .shape_guard and other.a == oid) {
                    other.dead = true;
                    stats.dead_insts_removed += 1;
                }
            }
            f.insts.items[oid].dead = true;
            stats.allocs_eliminated += 1;
        }
    }
}

// ============================================================================
// CFG Dominator Tree & Natural Loop Infrastructure
// ============================================================================

const UNREACHABLE_BLK: u32 = std.math.maxInt(u32);

const DomTree = struct {
    nb: usize,
    rpo: []ir.BlockId,
    rpo_num: []u32,
    preds: []std.ArrayListUnmanaged(ir.BlockId),
    idom: []ir.BlockId,
    children: []std.ArrayListUnmanaged(ir.BlockId),

    fn build(allocator: std.mem.Allocator, f: *const ir.FunctionIr) !DomTree {
        const nb = f.blocks.items.len;
        const rpo_num = try allocator.alloc(u32, nb);
        errdefer allocator.free(rpo_num);
        @memset(rpo_num, UNREACHABLE_BLK);

        const preds = try allocator.alloc(std.ArrayListUnmanaged(ir.BlockId), nb);
        errdefer allocator.free(preds);
        for (preds) |*p| p.* = .empty;
        errdefer for (preds) |*p| p.deinit(allocator);

        const idom = try allocator.alloc(ir.BlockId, nb);
        errdefer allocator.free(idom);
        @memset(idom, UNREACHABLE_BLK);

        const children = try allocator.alloc(std.ArrayListUnmanaged(ir.BlockId), nb);
        errdefer allocator.free(children);
        for (children) |*c| c.* = .empty;
        errdefer for (children) |*c| c.deinit(allocator);

        if (nb == 0 or f.blocks.items[0].is_dead) {
            return .{
                .nb = nb,
                .rpo = try allocator.alloc(ir.BlockId, 0),
                .rpo_num = rpo_num,
                .preds = preds,
                .idom = idom,
                .children = children,
            };
        }

        // Collect successors helper via iterative DFS for post-order (safe for deep CFGs).
        const visited = try allocator.alloc(bool, nb);
        defer allocator.free(visited);
        @memset(visited, false);

        const Frame = struct { bid: ir.BlockId, step: u8 };
        var stack: std.ArrayListUnmanaged(Frame) = .empty;
        defer stack.deinit(allocator);
        var postorder: std.ArrayListUnmanaged(ir.BlockId) = .empty;
        defer postorder.deinit(allocator);

        visited[0] = true;
        try stack.append(allocator, .{ .bid = 0, .step = 0 });

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const bid = top.bid;
            if (top.step == 0) {
                top.step = 1;
                const blk = &f.blocks.items[bid];
                for (blk.insts.items) |iid| {
                    const ins = f.insts.items[iid];
                    if (ins.dead) continue;
                    if (ins.op == .br) {
                        const tgt = ins.target_block;
                        if (tgt < nb and !f.blocks.items[tgt].is_dead) {
                            try appendUniquePred(allocator, &preds[tgt], bid);
                            if (!visited[tgt]) {
                                visited[tgt] = true;
                                try stack.append(allocator, .{ .bid = tgt, .step = 0 });
                            }
                        }
                    } else if (ins.op == .br_if) {
                        const targets = [_]ir.BlockId{ ins.else_block, ins.target_block };
                        for (targets) |tgt| {
                            if (tgt < nb and !f.blocks.items[tgt].is_dead) {
                                try appendUniquePred(allocator, &preds[tgt], bid);
                                if (!visited[tgt]) {
                                    visited[tgt] = true;
                                    try stack.append(allocator, .{ .bid = tgt, .step = 0 });
                                }
                            }
                        }
                    }
                    if (ins.catch_block) |cb| {
                        if (cb < nb and !f.blocks.items[cb].is_dead) {
                            try appendUniquePred(allocator, &preds[cb], bid);
                            if (!visited[cb]) {
                                visited[cb] = true;
                                try stack.append(allocator, .{ .bid = cb, .step = 0 });
                            }
                        }
                    }
                }
            } else {
                _ = stack.pop();
                try postorder.append(allocator, bid);
            }
        }

        const rpo = try allocator.alloc(ir.BlockId, postorder.items.len);
        errdefer allocator.free(rpo);
        for (postorder.items, 0..) |bid, pi| {
            const ri = postorder.items.len - 1 - pi;
            rpo[ri] = bid;
            rpo_num[bid] = @intCast(ri);
        }

        // Cooper-Harvey-Kennedy iterative dominator algorithm.
        idom[0] = 0;
        var changed = true;
        while (changed) {
            changed = false;
            for (rpo) |b| {
                if (b == 0) continue;
                var new_idom: ir.BlockId = UNREACHABLE_BLK;
                for (preds[b].items) |p| {
                    if (idom[p] == UNREACHABLE_BLK) continue;
                    if (new_idom == UNREACHABLE_BLK) {
                        new_idom = p;
                    } else {
                        new_idom = intersectDom(idom, rpo_num, p, new_idom);
                    }
                }
                if (new_idom != UNREACHABLE_BLK and idom[b] != new_idom) {
                    idom[b] = new_idom;
                    changed = true;
                }
            }
        }

        for (rpo) |b| {
            if (b != 0 and idom[b] != UNREACHABLE_BLK) {
                try children[idom[b]].append(allocator, b);
            }
        }

        return .{
            .nb = nb,
            .rpo = rpo,
            .rpo_num = rpo_num,
            .preds = preds,
            .idom = idom,
            .children = children,
        };
    }

    fn deinit(self: *DomTree, allocator: std.mem.Allocator) void {
        allocator.free(self.rpo);
        allocator.free(self.rpo_num);
        for (self.preds) |*p| p.deinit(allocator);
        allocator.free(self.preds);
        allocator.free(self.idom);
        for (self.children) |*c| c.deinit(allocator);
        allocator.free(self.children);
    }

    fn dominates(self: *const DomTree, a: ir.BlockId, b: ir.BlockId) bool {
        if (a >= self.nb or b >= self.nb) return false;
        if (self.idom[a] == UNREACHABLE_BLK or self.idom[b] == UNREACHABLE_BLK) return false;
        var cur = b;
        var steps: usize = 0;
        while (cur != a and cur != 0 and steps <= self.nb) : (steps += 1) {
            const p = self.idom[cur];
            if (p == UNREACHABLE_BLK or p == cur) break;
            cur = p;
        }
        return cur == a;
    }

    fn appendUniquePred(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(ir.BlockId), pred: ir.BlockId) !void {
        for (list.items) |existing| {
            if (existing == pred) return;
        }
        try list.append(allocator, pred);
    }

    fn intersectDom(idom: []const ir.BlockId, rpo_num: []const u32, b1_in: ir.BlockId, b2_in: ir.BlockId) ir.BlockId {
        var f1 = b1_in;
        var f2 = b2_in;
        var guard: usize = 0;
        while (f1 != f2 and guard <= idom.len * 2) : (guard += 1) {
            while (rpo_num[f1] > rpo_num[f2] and f1 != 0) f1 = idom[f1];
            while (rpo_num[f2] > rpo_num[f1] and f2 != 0) f2 = idom[f2];
        }
        return f1;
    }
};

const NaturalLoop = struct {
    header: ir.BlockId,
    blocks: std.ArrayListUnmanaged(ir.BlockId) = .empty,
    latches: std.ArrayListUnmanaged(ir.BlockId) = .empty,
    in_loop: []bool,

    fn deinit(self: *NaturalLoop, allocator: std.mem.Allocator) void {
        self.blocks.deinit(allocator);
        self.latches.deinit(allocator);
        allocator.free(self.in_loop);
    }
};

fn findNaturalLoops(allocator: std.mem.Allocator, f: *const ir.FunctionIr, dom: *const DomTree) !std.ArrayListUnmanaged(NaturalLoop) {
    var loops: std.ArrayListUnmanaged(NaturalLoop) = .empty;
    errdefer {
        for (loops.items) |*l| l.deinit(allocator);
        loops.deinit(allocator);
    }
    const nb = dom.nb;
    if (nb == 0) return loops;

    var header_to_idx = std.AutoHashMap(ir.BlockId, usize).init(allocator);
    defer header_to_idx.deinit();

    var work: std.ArrayListUnmanaged(ir.BlockId) = .empty;
    defer work.deinit(allocator);

    for (dom.rpo) |u| {
        const blk = &f.blocks.items[u];
        for (blk.insts.items) |iid| {
            const ins = f.insts.items[iid];
            if (ins.dead) continue;
            var targets_buf: [2]ir.BlockId = undefined;
            var targets_len: usize = 0;
            if (ins.op == .br) {
                targets_buf[0] = ins.target_block;
                targets_len = 1;
            } else if (ins.op == .br_if) {
                targets_buf[0] = ins.target_block;
                targets_buf[1] = ins.else_block;
                targets_len = if (ins.target_block == ins.else_block) 1 else 2;
            }
            for (targets_buf[0..targets_len]) |h| {
                if (h < nb and dom.dominates(h, u)) {
                    const loop_idx = if (header_to_idx.get(h)) |existing| existing else blk_new: {
                        const mask = try allocator.alloc(bool, nb);
                        @memset(mask, false);
                        mask[h] = true;
                        var nl = NaturalLoop{ .header = h, .in_loop = mask };
                        try nl.blocks.append(allocator, h);
                        const idx = loops.items.len;
                        try loops.append(allocator, nl);
                        try header_to_idx.put(h, idx);
                        break :blk_new idx;
                    };
                    const nl = &loops.items[loop_idx];
                    // Record unique latch `u`.
                    var has_latch = false;
                    for (nl.latches.items) |l| {
                        if (l == u) {
                            has_latch = true;
                            break;
                        }
                    }
                    if (!has_latch) try nl.latches.append(allocator, u);

                    // Reverse BFS from `u` stopping at `h`.
                    if (!nl.in_loop[u]) {
                        nl.in_loop[u] = true;
                        try nl.blocks.append(allocator, u);
                        work.clearRetainingCapacity();
                        try work.append(allocator, u);
                        while (work.pop()) |cur| {
                            for (dom.preds[cur].items) |p| {
                                if (p < nb and !nl.in_loop[p]) {
                                    nl.in_loop[p] = true;
                                    try nl.blocks.append(allocator, p);
                                    try work.append(allocator, p);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Order each loop's blocks by RPO so definitions appear before uses during LICM/BCE.
    for (loops.items) |*nl| {
        nl.blocks.clearRetainingCapacity();
        for (dom.rpo) |b| {
            if (nl.in_loop[b]) try nl.blocks.append(allocator, b);
        }
    }
    return loops;
}

// ============================================================================
// Pass 6.5: Dominator-Tree Value-Range Propagation (VRP) & Known-Bits
// ============================================================================

const IntRange = struct {
    min: i64 = std.math.minInt(i64),
    max: i64 = std.math.maxInt(i64),
    non_zero: bool = false,

    const FULL: IntRange = .{};
    const EXACT_F64_INT_MIN: i64 = -9007199254740992; // -2^53
    const EXACT_F64_INT_MAX: i64 = 9007199254740992; // +2^53

    fn exact(k: i64) IntRange {
        return .{ .min = k, .max = k, .non_zero = (k != 0) };
    }

    fn intersect(a: IntRange, b: IntRange) IntRange {
        const lo = @max(a.min, b.min);
        const hi = @min(a.max, b.max);
        return .{ .min = lo, .max = hi, .non_zero = a.non_zero or b.non_zero or lo > 0 or hi < 0 };
    }

    fn join(a: IntRange, b: IntRange) IntRange {
        const lo = @min(a.min, b.min);
        const hi = @max(a.max, b.max);
        return .{ .min = lo, .max = hi, .non_zero = (a.non_zero and b.non_zero) or lo > 0 or hi < 0 };
    }

    fn isExactF64Int(self: IntRange) bool {
        return self.min >= EXACT_F64_INT_MIN and self.max <= EXACT_F64_INT_MAX;
    }
};

fn propagateValueRanges(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    if (n == 0 or f.blocks.items.len == 0) return;

    var dom = try DomTree.build(allocator, f);
    defer dom.deinit(allocator);
    if (dom.rpo.len == 0) return;

    var ranges = try allocator.alloc(IntRange, n);
    defer allocator.free(ranges);
    @memset(ranges, IntRange.FULL);

    const UndoEntry = struct { vid: ir.ValueId, prev: IntRange };
    var undo: std.ArrayListUnmanaged(UndoEntry) = .empty;
    defer undo.deinit(allocator);

    var remap: ?[]ir.ValueId = null;
    defer if (remap) |r| allocator.free(r);

    const Frame = struct { bid: ir.BlockId, undo_mark: usize, child_idx: usize };
    var stack: std.ArrayListUnmanaged(Frame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .bid = 0, .undo_mark = 0, .child_idx = 0 });

    while (stack.items.len > 0) {
        const fi = stack.items.len - 1;
        if (stack.items[fi].child_idx == 0) {
            const bid = stack.items[fi].bid;

            // Apply branch-refined ranges along single-predecessor `br_if` edges (`idom[bid] -> bid`).
            if (bid != 0 and dom.preds[bid].items.len == 1) {
                const p_bid = dom.preds[bid].items[0];
                const p_blk = &f.blocks.items[p_bid];
                var term_opt: ?ir.Inst = null;
                var si = p_blk.insts.items.len;
                while (si > 0) {
                    si -= 1;
                    const ti = f.insts.items[p_blk.insts.items[si]];
                    if (!ti.dead) {
                        term_opt = ti;
                        break;
                    }
                }
                if (term_opt) |term| {
                    if (term.op == .br_if and term.target_block != term.else_block and term.a != ir.NONE_VAL and term.a < n) {
                        const cond = f.insts.items[term.a];
                        if (!cond.dead and cond.a != ir.NONE_VAL and cond.b != ir.NONE_VAL and cond.a < n and cond.b < n) {
                            const taken = (term.target_block == bid);
                            const eff_op = if (taken) cond.op else (invertCmpOpcode(cond.op) orelse .ret);
                            const rb = f.insts.items[cond.b];
                            if (rb.op == .const_i64 and f.insts.items[cond.a].ty != .f64_t) {
                                const k = rb.imm_i64;
                                const x = cond.a;
                                const refined: ?IntRange = switch (eff_op) {
                                    .cmp_ge => .{ .min = k, .max = std.math.maxInt(i64), .non_zero = k > 0 },
                                    .cmp_gt => if (k < std.math.maxInt(i64)) .{ .min = k + 1, .max = std.math.maxInt(i64), .non_zero = k >= 0 } else null,
                                    .cmp_le => .{ .min = std.math.minInt(i64), .max = k, .non_zero = k < 0 },
                                    .cmp_lt => if (k > std.math.minInt(i64)) .{ .min = std.math.minInt(i64), .max = k - 1, .non_zero = k <= 0 } else null,
                                    .cmp_eq => IntRange.exact(k),
                                    .cmp_ne => if (k == 0) .{ .min = std.math.minInt(i64), .max = std.math.maxInt(i64), .non_zero = true } else null,
                                    else => null,
                                };
                                if (refined) |rf| {
                                    try undo.append(allocator, .{ .vid = x, .prev = ranges[x] });
                                    ranges[x] = IntRange.intersect(ranges[x], rf);
                                }
                            }
                        }
                    }
                }
            }

            // Visit instructions in `bid` (use original length because we may append new consts to bb0).
            const blk_insts_len = f.blocks.items[bid].insts.items.len;
            var bi: usize = 0;
            while (bi < blk_insts_len) : (bi += 1) {
                const iid = f.blocks.items[bid].insts.items[bi];
                if (iid >= n) continue;
                const inst = &f.insts.items[iid];
                if (inst.dead) continue;
                if (remap) |r| {
                    if (inst.a != ir.NONE_VAL) inst.a = resolveRemap(r, inst.a);
                    if (inst.b != ir.NONE_VAL) inst.b = resolveRemap(r, inst.b);
                    if (inst.c != ir.NONE_VAL) inst.c = resolveRemap(r, inst.c);
                }

                // 1. Derive value range for `iid`.
                var rng = IntRange.FULL;
                switch (inst.op) {
                    .const_i64 => rng = IntRange.exact(inst.imm_i64),
                    .const_bool, .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge, .str_eq, .str_ends_with, .unbox_bool => {
                        rng = .{ .min = 0, .max = 1 };
                    },
                    .array_len, .str_len => rng = .{ .min = 0, .max = std.math.maxInt(i32) },
                    .math_clz32 => rng = .{ .min = 0, .max = 32 },
                    .str_index_of => rng = .{ .min = -1, .max = std.math.maxInt(i64) },
                    .math_abs => {
                        if (inst.ty == .i64_t and inst.a != ir.NONE_VAL and inst.a < n) {
                            const ra = ranges[inst.a];
                            if (ra.min >= 0) {
                                // `Math.abs(nonneg_i64) === nonneg_i64`!
                                if (remap == null) {
                                    const buf = try allocator.alloc(ir.ValueId, n);
                                    @memset(buf, ir.NONE_VAL);
                                    remap = buf;
                                }
                                remap.?[iid] = resolveRemap(remap.?, inst.a);
                                inst.dead = true;
                                stats.vrp_simplified += 1;
                                continue;
                            }
                            if (ra.max <= 0 and ra.min > std.math.minInt(i64)) {
                                // `Math.abs(nonpos_i64) === -x` (eliminates abs branch/cmov)!
                                inst.op = .neg_i64;
                                stats.vrp_simplified += 1;
                            }
                            if (ra.min > std.math.minInt(i64)) {
                                const a_lo: i64 = if (ra.max <= 0) -ra.max else 0;
                                const a_hi: i64 = @max(if (ra.min < 0) -ra.min else ra.min, if (ra.max < 0) -ra.max else ra.max);
                                rng = .{ .min = a_lo, .max = a_hi, .non_zero = a_lo > 0 };
                            } else {
                                rng = .{ .min = 0, .max = std.math.maxInt(i64) };
                            }
                        }
                    },
                    .neg_i64 => {
                        if (inst.a != ir.NONE_VAL and inst.a < n) {
                            const ra = ranges[inst.a];
                            if (ra.min > std.math.minInt(i64)) {
                                rng = .{ .min = -ra.max, .max = -ra.min, .non_zero = ra.non_zero };
                            }
                        }
                    },
                    .bit_and => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n) {
                            const ra = ranges[inst.a];
                            const rb = ranges[inst.b];
                            const rb_i = f.insts.items[inst.b];
                            // Redundant low-bit mask elimination: `x & ((1<<k)-1) === x` when `0 <= x <= mask`!
                            if (rb_i.op == .const_i64 and rb_i.imm_i64 >= 0 and
                                (@as(u64, @intCast(rb_i.imm_i64)) == std.math.maxInt(u64) or ((@as(u64, @intCast(rb_i.imm_i64)) & (@as(u64, @intCast(rb_i.imm_i64)) + 1)) == 0)) and
                                ra.min >= 0 and ra.max <= rb_i.imm_i64)
                            {
                                if (remap == null) {
                                    const buf = try allocator.alloc(ir.ValueId, n);
                                    @memset(buf, ir.NONE_VAL);
                                    remap = buf;
                                }
                                remap.?[iid] = resolveRemap(remap.?, inst.a);
                                inst.dead = true;
                                stats.vrp_simplified += 1;
                                continue;
                            }
                            if (ra.min >= 0 and rb.min >= 0) {
                                rng = .{ .min = 0, .max = @min(ra.max, rb.max) };
                            } else if (rb.min >= 0) {
                                rng = .{ .min = 0, .max = rb.max };
                            } else if (ra.min >= 0) {
                                rng = .{ .min = 0, .max = ra.max };
                            }
                        }
                    },
                    .ushr => {
                        if (inst.b != ir.NONE_VAL and inst.b < n and f.insts.items[inst.b].op == .const_i64) {
                            const sh = f.insts.items[inst.b].imm_i64;
                            if (sh >= 1 and sh <= 63) {
                                const s6: u6 = @intCast(sh);
                                if (inst.a != ir.NONE_VAL and inst.a < n and ranges[inst.a].min >= 0) {
                                    rng = .{ .min = ranges[inst.a].min >> s6, .max = ranges[inst.a].max >> s6 };
                                } else {
                                    const umax: u64 = @as(u64, std.math.maxInt(u64)) >> s6;
                                    rng = .{ .min = 0, .max = @intCast(umax) };
                                }
                            }
                        }
                    },
                    .shr => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n and f.insts.items[inst.b].op == .const_i64) {
                            const sh = f.insts.items[inst.b].imm_i64;
                            if (sh >= 1 and sh <= 63) {
                                const s6: u6 = @intCast(sh);
                                rng = .{ .min = ranges[inst.a].min >> s6, .max = ranges[inst.a].max >> s6 };
                            }
                        }
                    },
                    .shl => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n and f.insts.items[inst.b].op == .const_i64) {
                            const sh = f.insts.items[inst.b].imm_i64;
                            if (sh >= 1 and sh <= 62) {
                                const s6: u6 = @intCast(sh);
                                const ra = ranges[inst.a];
                                const min_safe = @as(i64, std.math.minInt(i64)) >> s6;
                                const max_safe = @as(i64, std.math.maxInt(i64)) >> s6;
                                if (ra.min >= min_safe and ra.max <= max_safe) {
                                    const lo = ra.min << s6;
                                    const hi = ra.max << s6;
                                    rng = .{ .min = lo, .max = hi, .non_zero = lo > 0 or hi < 0 };
                                }
                            }
                        }
                    },
                    .bit_or, .bit_xor => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n) {
                            const ra = ranges[inst.a];
                            const rb = ranges[inst.b];
                            if (ra.min >= 0 and rb.min >= 0) {
                                const u_hi: u64 = @as(u64, @intCast(ra.max)) | @as(u64, @intCast(rb.max));
                                const hi_mask: i64 = if (u_hi == 0)
                                    0
                                else if (@clz(u_hi) <= 1)
                                    std.math.maxInt(i64)
                                else
                                    @intCast((@as(u64, 1) << @as(u6, @intCast(64 - @clz(u_hi)))) - 1);
                                const lo: i64 = if (inst.op == .bit_or) @max(ra.min, rb.min) else 0;
                                rng = .{ .min = lo, .max = hi_mask, .non_zero = lo > 0 };
                            }
                        }
                    },
                    .mul_i64 => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n) {
                            const ra = ranges[inst.a];
                            const rb = ranges[inst.b];
                            const p1 = std.math.mul(i64, ra.min, rb.min) catch null;
                            const p2 = std.math.mul(i64, ra.min, rb.max) catch null;
                            const p3 = std.math.mul(i64, ra.max, rb.min) catch null;
                            const p4 = std.math.mul(i64, ra.max, rb.max) catch null;
                            if (p1 != null and p2 != null and p3 != null and p4 != null) {
                                const lo = @min(@min(p1.?, p2.?), @min(p3.?, p4.?));
                                const hi = @max(@max(p1.?, p2.?), @max(p3.?, p4.?));
                                rng = .{ .min = lo, .max = hi, .non_zero = lo > 0 or hi < 0 };
                            }
                        }
                    },
                    .add_i64 => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n) {
                            const ra = ranges[inst.a];
                            const rb = ranges[inst.b];
                            const lo = std.math.add(i64, ra.min, rb.min) catch null;
                            const hi = std.math.add(i64, ra.max, rb.max) catch null;
                            if (lo != null and hi != null) {
                                rng = .{ .min = lo.?, .max = hi.?, .non_zero = lo.? > 0 or hi.? < 0 };
                            }
                        }
                    },
                    .sub_i64 => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n) {
                            const ra = ranges[inst.a];
                            const rb = ranges[inst.b];
                            const lo = std.math.sub(i64, ra.min, rb.max) catch null;
                            const hi = std.math.sub(i64, ra.max, rb.min) catch null;
                            if (lo != null and hi != null) {
                                rng = .{ .min = lo.?, .max = hi.?, .non_zero = lo.? > 0 or hi.? < 0 };
                            }
                        }
                    },
                    .math_min => {
                        if (inst.ty == .i64_t and inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n) {
                            const ra = ranges[inst.a];
                            const rb = ranges[inst.b];
                            if (ra.max <= rb.min or rb.max <= ra.min) {
                                const keep = if (ra.max <= rb.min) inst.a else inst.b;
                                if (remap == null) {
                                    const buf = try allocator.alloc(ir.ValueId, n);
                                    @memset(buf, ir.NONE_VAL);
                                    remap = buf;
                                }
                                remap.?[iid] = resolveRemap(remap.?, keep);
                                inst.dead = true;
                                stats.vrp_simplified += 1;
                                continue;
                            }
                            rng = .{ .min = @min(ra.min, rb.min), .max = @min(ra.max, rb.max) };
                        }
                    },
                    .math_max => {
                        if (inst.ty == .i64_t and inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n) {
                            const ra = ranges[inst.a];
                            const rb = ranges[inst.b];
                            if (ra.min >= rb.max or rb.min >= ra.max) {
                                const keep = if (ra.min >= rb.max) inst.a else inst.b;
                                if (remap == null) {
                                    const buf = try allocator.alloc(ir.ValueId, n);
                                    @memset(buf, ir.NONE_VAL);
                                    remap = buf;
                                }
                                remap.?[iid] = resolveRemap(remap.?, keep);
                                inst.dead = true;
                                stats.vrp_simplified += 1;
                                continue;
                            }
                            rng = .{ .min = @max(ra.min, rb.min), .max = @max(ra.max, rb.max) };
                        }
                    },
                    .select => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.c != ir.NONE_VAL and inst.a < n and inst.b < n and inst.c < n) {
                            const rc = ranges[inst.a];
                            if (rc.min > 0 or rc.max < 0 or (rc.min == 0 and rc.max == 0)) {
                                const keep = if (rc.min == 0 and rc.max == 0) inst.c else inst.b;
                                if (remap == null) {
                                    const buf = try allocator.alloc(ir.ValueId, n);
                                    @memset(buf, ir.NONE_VAL);
                                    remap = buf;
                                }
                                remap.?[iid] = resolveRemap(remap.?, keep);
                                inst.dead = true;
                                stats.vrp_simplified += 1;
                                continue;
                            }
                            rng = IntRange.join(ranges[inst.b], ranges[inst.c]);
                        }
                    },
                    .f64_to_i64 => {
                        // Exact 53-bit integer roundtrip elimination: `f64_to_i64(i64_to_f64(x)) -> x`!
                        if (inst.a != ir.NONE_VAL and inst.a < n) {
                            const src = f.insts.items[inst.a];
                            if (!src.dead and src.op == .i64_to_f64 and src.a != ir.NONE_VAL and src.a < n and ranges[src.a].isExactF64Int()) {
                                if (remap == null) {
                                    const buf = try allocator.alloc(ir.ValueId, n);
                                    @memset(buf, ir.NONE_VAL);
                                    remap = buf;
                                }
                                remap.?[iid] = resolveRemap(remap.?, src.a);
                                inst.dead = true;
                                stats.vrp_simplified += 1;
                                continue;
                            }
                        }
                    },
                    .div_i64, .mod_i64 => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n) {
                            const ra = ranges[inst.a];
                            const rb_i = f.insts.items[inst.b];
                            if (rb_i.op == .const_i64) {
                                const k = rb_i.imm_i64;
                                if (k > 0 and ra.min > -k and ra.max < k) {
                                    // Proven `|a| < k`: `a / k === 0` and `a % k === a`!
                                    if (inst.op == .div_i64) {
                                        inst.op = .const_i64;
                                        inst.ty = .i64_t;
                                        inst.a = ir.NONE_VAL;
                                        inst.b = ir.NONE_VAL;
                                        inst.imm_i64 = 0;
                                        rng = IntRange.exact(0);
                                        stats.vrp_simplified += 1;
                                    } else {
                                        if (remap == null) {
                                            const buf = try allocator.alloc(ir.ValueId, n);
                                            @memset(buf, ir.NONE_VAL);
                                            remap = buf;
                                        }
                                        remap.?[iid] = resolveRemap(remap.?, inst.a);
                                        inst.dead = true;
                                        stats.vrp_simplified += 1;
                                        continue;
                                    }
                                } else if (inst.op == .div_i64 and k == -1 and ra.min > std.math.minInt(i64)) {
                                    // Safe `x / -1 -> -x` when `x != minInt(i64)`!
                                    inst.op = .neg_i64;
                                    inst.b = ir.NONE_VAL;
                                    rng = .{ .min = -ra.max, .max = -ra.min };
                                    stats.vrp_simplified += 1;
                                } else if (k > 1 and ((@as(u64, @intCast(k)) & (@as(u64, @intCast(k)) - 1)) == 0) and ra.min >= 0) {
                                    // Branch-refined or VRP-proven non-negative `x / 2^s -> x >>> s` and `x % 2^s -> x & (2^s - 1)`!
                                    const sh_k: u6 = @intCast(@ctz(@as(u64, @intCast(k))));
                                    const new_imm: i64 = if (inst.op == .div_i64) sh_k else k - 1;
                                    const new_op: ir.Opcode = if (inst.op == .div_i64) .ushr else .bit_and;
                                    rng = if (inst.op == .div_i64)
                                        .{ .min = ra.min >> sh_k, .max = ra.max >> sh_k }
                                    else
                                        .{ .min = 0, .max = @min(ra.max, k - 1) };
                                    const new_c_id: ir.ValueId = @intCast(f.insts.items.len);
                                    try f.insts.append(f.allocator, .{ .id = new_c_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = new_imm });
                                    const bb0 = &f.blocks.items[0].insts;
                                    var insert_at: usize = 0;
                                    while (insert_at < bb0.items.len and f.insts.items[bb0.items[insert_at]].op == .param) : (insert_at += 1) {}
                                    try bb0.insert(f.allocator, insert_at, new_c_id);
                                    f.insts.items[iid].op = new_op;
                                    f.insts.items[iid].b = new_c_id;
                                    stats.vrp_simplified += 1;
                                } else if (k > 0) {
                                    if (inst.op == .div_i64) {
                                        rng = .{ .min = @divTrunc(ra.min, k), .max = @divTrunc(ra.max, k) };
                                    } else {
                                        const lo = if (ra.min >= 0) @as(i64, 0) else @max(ra.min, -(k - 1));
                                        const hi = if (ra.max <= 0) @as(i64, 0) else @min(ra.max, k - 1);
                                        rng = .{ .min = lo, .max = hi };
                                    }
                                }
                            }
                        }
                    },
                    else => {},
                }

                // 2. Fold comparisons statically decided by proven VRP intervals!
                if ((inst.op == .cmp_lt or inst.op == .cmp_le or inst.op == .cmp_gt or inst.op == .cmp_ge or inst.op == .cmp_eq or inst.op == .cmp_ne) and
                    inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.a < n and inst.b < n and
                    f.insts.items[inst.a].ty != .f64_t and f.insts.items[inst.b].ty != .f64_t)
                {
                    const ra = ranges[inst.a];
                    const rb = ranges[inst.b];
                    const decided: ?bool = switch (inst.op) {
                        .cmp_lt => if (ra.max < rb.min) true else if (ra.min >= rb.max) false else null,
                        .cmp_le => if (ra.max <= rb.min) true else if (ra.min > rb.max) false else null,
                        .cmp_gt => if (ra.min > rb.max) true else if (ra.max <= rb.min) false else null,
                        .cmp_ge => if (ra.min >= rb.max) true else if (ra.max < rb.min) false else null,
                        .cmp_eq => if (ra.max < rb.min or ra.min > rb.max) false else if (ra.min == ra.max and rb.min == rb.max and ra.min == rb.min) true else null,
                        .cmp_ne => if (ra.max < rb.min or ra.min > rb.max) true else if (ra.min == ra.max and rb.min == rb.max and ra.min == rb.min) false else null,
                        else => null,
                    };
                    if (decided) |dv| {
                        f.insts.items[iid].op = .const_bool;
                        f.insts.items[iid].ty = .bool_t;
                        f.insts.items[iid].a = ir.NONE_VAL;
                        f.insts.items[iid].b = ir.NONE_VAL;
                        f.insts.items[iid].imm_i64 = if (dv) 1 else 0;
                        rng = IntRange.exact(if (dv) 1 else 0);
                        stats.vrp_simplified += 1;
                    }
                }

                ranges[iid] = rng;
            }
        }

        const bid = stack.items[fi].bid;
        const cidx = stack.items[fi].child_idx;
        if (cidx < dom.children[bid].items.len) {
            const child = dom.children[bid].items[cidx];
            stack.items[fi].child_idx += 1;
            try stack.append(allocator, .{ .bid = child, .undo_mark = undo.items.len, .child_idx = 0 });
        } else {
            const popped = stack.pop().?;
            while (undo.items.len > popped.undo_mark) {
                const u = undo.pop().?;
                ranges[u.vid] = u.prev;
            }
        }
    }

    if (remap) |r| applyValueRemap(f, r);
}

// ============================================================================
// Pass 8a: Invariant Loop Unswitching & Small Constant-Trip Loop Unrolling
// ============================================================================

/// Clones a small natural loop (`2..4` blocks, `<= 24` live insts) when its header ends with
/// `br_if(inv_cond, T, E)` where `inv_cond` is loop-invariant and both `T` and `E` are inside
/// the loop, hoisting the condition into the preheader so each copy becomes branchless!
fn unswitchInvariantLoops(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !bool {
    if (f.blocks.items.len < 3 or f.insts.items.len > 384) return false;

    var dom = try DomTree.build(allocator, f);
    defer dom.deinit(allocator);
    var loops = try findNaturalLoops(allocator, f, &dom);
    defer {
        for (loops.items) |*l| l.deinit(allocator);
        loops.deinit(allocator);
    }

    const n_insts = f.insts.items.len;
    const def_block = try allocator.alloc(ir.BlockId, n_insts);
    defer allocator.free(def_block);
    @memset(def_block, 0);
    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        for (blk.insts.items) |iid| {
            if (iid < n_insts) def_block[iid] = blk.id;
        }
    }

    for (loops.items) |*nl| {
        if (nl.blocks.items.len < 2 or nl.blocks.items.len > 4) continue;
        const header = nl.header;

        // Require unique external preheader ending in unconditional `br header`.
        var pre_opt: ?ir.BlockId = null;
        var ext_preds: usize = 0;
        for (dom.preds[header].items) |p| {
            if (!nl.in_loop[p]) {
                ext_preds += 1;
                pre_opt = p;
            }
        }
        if (ext_preds != 1) continue;
        const pre_bid = pre_opt.?;

        var pre_br_id: ?ir.InstId = null;
        var pi = f.blocks.items[pre_bid].insts.items.len;
        while (pi > 0) {
            pi -= 1;
            const ti = f.blocks.items[pre_bid].insts.items[pi];
            if (!f.insts.items[ti].dead) {
                if (f.insts.items[ti].op == .br and f.insts.items[ti].target_block == header) {
                    pre_br_id = ti;
                }
                break;
            }
        }
        const p_br = pre_br_id orelse continue;

        // Find header's terminator: must be `br_if(inv_cond, T, E)` with BOTH T and E in `nl.in_loop`!
        var hdr_term_id: ?ir.InstId = null;
        var hi = f.blocks.items[header].insts.items.len;
        while (hi > 0) {
            hi -= 1;
            const ti = f.blocks.items[header].insts.items[hi];
            if (!f.insts.items[ti].dead) {
                hdr_term_id = ti;
                break;
            }
        }
        const h_term = hdr_term_id orelse continue;
        const h_br = f.insts.items[h_term];
        if (h_br.op != .br_if or h_br.a == ir.NONE_VAL or h_br.a >= n_insts) continue;
        if (h_br.target_block == h_br.else_block) continue;
        if (!nl.in_loop[h_br.target_block] or !nl.in_loop[h_br.else_block]) continue;
        if (nl.in_loop[def_block[h_br.a]] or !dom.dominates(def_block[h_br.a], pre_bid)) continue;

        // Verify total live instructions <= 24 and no values defined inside loop are used outside the loop!
        var live_in_loop: usize = 0;
        var has_unsupported = false;
        for (nl.blocks.items) |bid| {
            if (f.blocks.items[bid].is_catch_pad) {
                has_unsupported = true;
                break;
            }
            for (f.blocks.items[bid].insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                live_in_loop += 1;
                if (ins.catch_block != null or ins.op == .coro_suspend or ins.op == .alloc_local) {
                    has_unsupported = true;
                    break;
                }
            }
            if (has_unsupported) break;
        }
        if (has_unsupported or live_in_loop > 24) continue;

        // Check no external block references a value defined inside `nl`.
        var escapes_loop = false;
        for (f.blocks.items) |blk| {
            if (blk.is_dead or nl.in_loop[blk.id]) continue;
            for (blk.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.a != ir.NONE_VAL and ins.a < n_insts and nl.in_loop[def_block[ins.a]]) escapes_loop = true;
                if (ins.b != ir.NONE_VAL and ins.b < n_insts and nl.in_loop[def_block[ins.b]]) escapes_loop = true;
                if (ins.c != ir.NONE_VAL and ins.c < n_insts and nl.in_loop[def_block[ins.c]]) escapes_loop = true;
                if (ins.args_len > 0) {
                    for (f.argSlice(ins)) |av| {
                        if (av != ir.NONE_VAL and av < n_insts and nl.in_loop[def_block[av]]) escapes_loop = true;
                    }
                }
            }
        }
        if (escapes_loop) continue;

        // Clone the entire loop for the `false` branch (keeping original loop for `true` branch!).
        const blk_map = try allocator.alloc(ir.BlockId, dom.nb);
        defer allocator.free(blk_map);
        for (0..dom.nb) |i| blk_map[i] = @intCast(i);
        for (nl.blocks.items) |bid| {
            blk_map[bid] = try f.addBlock();
        }
        const val_map = try allocator.alloc(ir.ValueId, n_insts);
        defer allocator.free(val_map);
        for (0..n_insts) |i| val_map[i] = @intCast(i);

        for (nl.blocks.items) |bid| {
            const dst_bid = blk_map[bid];
            const orig_len = f.blocks.items[bid].insts.items.len;
            for (0..orig_len) |ii| {
                const old_iid = f.blocks.items[bid].insts.items[ii];
                const oi = f.insts.items[old_iid];
                if (oi.dead) continue;
                var cloned = oi;
                if (old_iid == h_term) {
                    // False copy unconditionally jumps to `else_block`!
                    cloned.op = .br;
                    cloned.a = ir.NONE_VAL;
                    cloned.target_block = blk_map[h_br.else_block];
                    cloned.else_block = 0;
                } else {
                    if (cloned.a != ir.NONE_VAL and cloned.a < n_insts) cloned.a = val_map[cloned.a];
                    if (cloned.b != ir.NONE_VAL and cloned.b < n_insts) cloned.b = val_map[cloned.b];
                    if (cloned.c != ir.NONE_VAL and cloned.c < n_insts) cloned.c = val_map[cloned.c];
                    if (cloned.op == .br) {
                        cloned.target_block = if (cloned.target_block < dom.nb) blk_map[cloned.target_block] else cloned.target_block;
                    } else if (cloned.op == .br_if) {
                        cloned.target_block = if (cloned.target_block < dom.nb) blk_map[cloned.target_block] else cloned.target_block;
                        cloned.else_block = if (cloned.else_block < dom.nb) blk_map[cloned.else_block] else cloned.else_block;
                    }
                    if (cloned.symbol) |sym| cloned.symbol = try f.internSymbol(sym);
                    if (cloned.args_len > 0) {
                        const old_args = f.argSlice(oi);
                        var m_args = try allocator.alloc(ir.ValueId, old_args.len);
                        defer allocator.free(m_args);
                        for (old_args, 0..) |oa, k| m_args[k] = if (oa < n_insts) val_map[oa] else oa;
                        const span = try f.emitCallArgs(m_args);
                        cloned.args_start = span.start;
                        cloned.args_len = span.len;
                    }
                }
                const nid = try f.emit(dst_bid, cloned);
                val_map[old_iid] = nid;
            }
        }

        // Specialize original loop's header for `true` branch (`br target_block`), and dispatch in `pre_bid`!
        f.insts.items[h_term].op = .br;
        f.insts.items[h_term].a = ir.NONE_VAL;
        f.insts.items[h_term].target_block = h_br.target_block;
        f.insts.items[h_term].else_block = 0;

        f.insts.items[p_br].op = .br_if;
        f.insts.items[p_br].a = h_br.a;
        f.insts.items[p_br].target_block = header;
        f.insts.items[p_br].else_block = blk_map[header];

        stats.loops_unswitched += 1;
        return true;
    }
    return false;
}

/// Fully unrolls tiny single-block counted self-loops (`for (let i = C0; i < C1; i += step)`)
/// with `1 <= trips <= 8`, `<= 14` live instructions, and zero calls/allocs/throws!
fn unrollSmallConstantLoops(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !bool {
    if (f.blocks.items.len < 2 or f.insts.items.len > 384) return false;

    const orig_nb = f.blocks.items.len;
    var any_unrolled = false;

    for (0..orig_nb) |bid_u| {
        const body_blk = &f.blocks.items[bid_u];
        if (body_blk.is_dead or body_blk.is_catch_pad) continue;
        const body_bid: ir.BlockId = @intCast(bid_u);

        var live: std.ArrayListUnmanaged(ir.InstId) = .empty;
        defer live.deinit(allocator);
        for (body_blk.insts.items) |iid| {
            if (!f.insts.items[iid].dead) try live.append(allocator, iid);
        }
        if (live.items.len < 4 or live.items.len > 14) continue;

        const br_iid = live.items[live.items.len - 1];
        const br_i = f.insts.items[br_iid];
        if (br_i.op != .br_if or br_i.target_block != body_bid or br_i.else_block == body_bid or br_i.a == ir.NONE_VAL) continue;
        const exit_bid = br_i.else_block;

        const cmp_i = f.insts.items[br_i.a];
        if ((cmp_i.op != .cmp_lt and cmp_i.op != .cmp_le) or cmp_i.a == ir.NONE_VAL or cmp_i.b == ir.NONE_VAL) continue;
        const limit_i = f.insts.items[cmp_i.b];
        if (limit_i.op != .const_i64) continue;
        const limit_val = limit_i.imm_i64;

        const inc_i = f.insts.items[cmp_i.a];
        if (inc_i.op != .add_i64 or inc_i.a == ir.NONE_VAL or inc_i.b == ir.NONE_VAL) continue;
        const step_i = f.insts.items[inc_i.b];
        if (step_i.op != .const_i64 or step_i.imm_i64 < 1) continue;
        const step_val = step_i.imm_i64;
        const ld_i = f.insts.items[inc_i.a];
        if (ld_i.op != .load_local or ld_i.a == ir.NONE_VAL) continue;
        const idx_slot = ld_i.a;

        // Verify unique external preheader initializing `idx_slot` to constant `start_val`,
        // and verify body has no calls, allocs, throws, or multiple stores to `idx_slot`.
        var safe = true;
        var idx_stores: u32 = 0;
        for (live.items[0 .. live.items.len - 1]) |iid| {
            const ins = f.insts.items[iid];
            if (ins.catch_block != null) {
                safe = false;
                break;
            }
            switch (ins.op) {
                .call_static, .call_closure, .call_rt, .alloc_local, .alloc_aot_obj, .alloc_stack_obj,
                .alloc_array, .alloc_packed_array, .alloc_packed_array_sized, .alloc_closure, .alloc_cell,
                .throw_exc, .catch_exc, .coro_suspend,
                => {
                    safe = false;
                    break;
                },
                .store_local => {
                    if (ins.a == idx_slot) {
                        idx_stores += 1;
                        if (ins.b != cmp_i.a) safe = false;
                    }
                },
                else => {},
            }
            if (!safe) break;
        }
        if (!safe or idx_stores != 1) continue;

        var pre_opt: ?ir.BlockId = null;
        var ext_preds: usize = 0;
        for (f.blocks.items) |other| {
            if (other.is_dead or other.id == body_bid) continue;
            for (other.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if ((ins.op == .br and ins.target_block == body_bid) or
                    (ins.op == .br_if and (ins.target_block == body_bid or ins.else_block == body_bid)))
                {
                    ext_preds += 1;
                    pre_opt = other.id;
                }
            }
        }
        if (ext_preds != 1) continue;
        const pre_blk = &f.blocks.items[pre_opt.?];
        var start_opt: ?i64 = null;
        for (pre_blk.insts.items) |iid| {
            const ins = f.insts.items[iid];
            if (!ins.dead and ins.op == .store_local and ins.a == idx_slot and ins.b != ir.NONE_VAL) {
                const v = f.insts.items[ins.b];
                start_opt = if (v.op == .const_i64) v.imm_i64 else null;
            }
        }
        const start_val = start_opt orelse continue;

        // Compute exact trip count (since loop body executes at least once before bottom test!).
        var trips: usize = 0;
        var cur: i64 = start_val;
        while (trips <= 8) {
            trips += 1;
            const next = std.math.add(i64, cur, step_val) catch break;
            const cont = if (cmp_i.op == .cmp_lt) (next < limit_val) else (next <= limit_val);
            if (!cont) break;
            cur = next;
        }
        if (trips < 1 or trips > 8) continue;

        // Check no external block references an SSA value defined inside `body_bid`.
        const n_insts = f.insts.items.len;
        const in_body = try allocator.alloc(bool, n_insts);
        defer allocator.free(in_body);
        @memset(in_body, false);
        for (live.items) |iid| in_body[iid] = true;

        var escapes_body = false;
        for (f.blocks.items) |other| {
            if (other.is_dead or other.id == body_bid) continue;
            for (other.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.a != ir.NONE_VAL and ins.a < n_insts and in_body[ins.a]) escapes_body = true;
                if (ins.b != ir.NONE_VAL and ins.b < n_insts and in_body[ins.b]) escapes_body = true;
                if (ins.c != ir.NONE_VAL and ins.c < n_insts and in_body[ins.c]) escapes_body = true;
                if (ins.args_len > 0) {
                    for (f.argSlice(ins)) |av| {
                        if (av != ir.NONE_VAL and av < n_insts and in_body[av]) escapes_body = true;
                    }
                }
            }
        }
        if (escapes_body) continue;

        // Replace `body_bid` with `trips` unrolled copies of `live[0 .. len-1]` (omitting the loop cmp/br_if) + `br exit_bid`!
        const orig_body = live.items[0 .. live.items.len - 1];
        const vmap = try allocator.alloc(ir.ValueId, n_insts);
        defer allocator.free(vmap);

        // Kill original `br_if` and loop `cmp_i`; keep iteration 0 in place and append iterations `1..trips`.
        f.insts.items[br_iid].dead = true;
        if (in_body[br_i.a]) f.insts.items[br_i.a].dead = true;

        for (1..trips) |_| {
            for (0..n_insts) |i| vmap[i] = @intCast(i);
            for (orig_body) |old_iid| {
                if (old_iid == br_i.a) continue;
                var cloned = f.insts.items[old_iid];
                if (cloned.dead) continue;
                if (cloned.a != ir.NONE_VAL and cloned.a < n_insts) cloned.a = vmap[cloned.a];
                if (cloned.b != ir.NONE_VAL and cloned.b < n_insts) cloned.b = vmap[cloned.b];
                if (cloned.c != ir.NONE_VAL and cloned.c < n_insts) cloned.c = vmap[cloned.c];
                if (cloned.symbol) |sym| cloned.symbol = try f.internSymbol(sym);
                const nid = try f.emit(body_bid, cloned);
                vmap[old_iid] = nid;
            }
        }
        _ = try f.emit(body_bid, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = exit_bid });
        stats.loops_unrolled += 1;
        any_unrolled = true;
    }
    return any_unrolled;
}

// ============================================================================
// Pass 7: Dominator-Tree GVN, Cross-Block Shape Guard / Field / Array CSE & Forwarding
// ============================================================================

fn isCsePure(op: ir.Opcode) bool {
    return switch (op) {
        .add_i64, .sub_i64, .mul_i64, .div_i64, .mod_i64, .neg_i64,
        .bit_and, .bit_or, .bit_xor, .bit_not, .shl, .shr, .ushr,
        .add_f64, .sub_f64, .mul_f64, .div_f64, .mod_f64, .neg_f64,
        .math_sqrt, .math_abs, .math_floor, .math_ceil, .math_trunc, .math_round,
        .math_min, .math_max, .math_imul, .math_clz32,
        .math_pow, .math_sin, .math_cos, .math_tan, .math_exp, .math_log, .math_log2, .math_log10,
        .math_fround, .math_cbrt, .math_expm1, .math_log1p,
        .str_eq, .str_char_code_at, .str_index_of, .str_slice, .str_substring, .str_ends_with,
        .str_trim, .str_to_upper, .str_to_lower, .str_repeat, .str_to_f64,
        .i64_to_str, .f64_to_str, .bool_to_str,
        .i64_to_f64, .f64_to_i64, .select,
        .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge,
        => true,
        else => false,
    };
}

fn isLicmAllocatingOrThrowing(op: ir.Opcode) bool {
    return switch (op) {
        .str_repeat, .str_slice, .str_substring, .str_trim, .str_to_upper, .str_to_lower,
        .str_to_f64, .i64_to_str, .f64_to_str, .bool_to_str,
        => true,
        else => false,
    };
}

fn eliminateCommonSubexprsAndGuards(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    if (n == 0 or f.blocks.items.len == 0) return;

    var dom = try DomTree.build(allocator, f);
    defer dom.deinit(allocator);
    if (dom.rpo.len == 0) return;

    const ExprKey = struct {
        op: ir.Opcode,
        ty: ir.ValType,
        a: ir.ValueId,
        b: ir.ValueId,
        c: ir.ValueId,
    };
    const GuardKey = struct { obj: ir.ValueId, shape_id: u32 };
    const FieldKey = struct { obj: ir.ValueId, slot: u16, ty: ir.ValType };
    const ElemKey = struct { arr: ir.ValueId, idx: ir.ValueId, ty: ir.ValType };

    const FieldVal = struct { val: ir.ValueId, from_store: bool };
    const MemState = struct {
        array_lens: std.AutoHashMapUnmanaged(ir.ValueId, ir.ValueId) = .empty,
        fields: std.AutoHashMapUnmanaged(FieldKey, FieldVal) = .empty,
        elems: std.AutoHashMapUnmanaged(ElemKey, FieldVal) = .empty,
        guards: std.AutoHashMapUnmanaged(GuardKey, void) = .empty,

        fn clone(self: *const @This(), alloc: std.mem.Allocator) !@This() {
            return .{
                .array_lens = try self.array_lens.clone(alloc),
                .fields = try self.fields.clone(alloc),
                .elems = try self.elems.clone(alloc),
                .guards = try self.guards.clone(alloc),
            };
        }

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.array_lens.deinit(alloc);
            self.fields.deinit(alloc);
            self.elems.deinit(alloc);
            self.guards.deinit(alloc);
        }

        fn clearMem(self: *@This()) void {
            self.array_lens.clearRetainingCapacity();
            self.fields.clearRetainingCapacity();
            self.elems.clearRetainingCapacity();
        }
    };

    var expr_map = std.AutoHashMap(ExprKey, ir.ValueId).init(allocator);
    defer expr_map.deinit();
    var expr_undo: std.ArrayListUnmanaged(ExprKey) = .empty;
    defer expr_undo.deinit(allocator);

    var remap: ?[]ir.ValueId = null;
    defer if (remap) |r| allocator.free(r);

    var field_rm_buf: std.ArrayListUnmanaged(FieldKey) = .empty;
    defer field_rm_buf.deinit(allocator);

    const DfsFrame = struct {
        bid: ir.BlockId,
        expr_mark: usize,
        child_idx: usize,
        mem: MemState,
    };
    var stack: std.ArrayListUnmanaged(DfsFrame) = .empty;
    defer {
        for (stack.items) |*fr| fr.mem.deinit(allocator);
        stack.deinit(allocator);
    }

    // Precompute whether any live block in the function can mutate object shapes
    // (`set_prop_ic`, dynamic calls, `coro_suspend`). When false, dominator-scoped
    // `shape_guard`s remain valid across all CFG merge blocks!
    var fn_can_mutate_shapes = false;
    outer_shape_scan: for (f.blocks.items) |b_scan| {
        if (b_scan.is_dead) continue;
        for (b_scan.insts.items) |siid| {
            const si = f.insts.items[siid];
            if (si.dead) continue;
            switch (si.op) {
                .set_prop_ic, .get_prop_ic, .call_static, .call_closure, .call_rt, .coro_suspend => {
                    fn_can_mutate_shapes = true;
                    break :outer_shape_scan;
                },
                else => {},
            }
        }
    }

    try stack.append(allocator, .{ .bid = 0, .expr_mark = 0, .child_idx = 0, .mem = .{} });

    while (stack.items.len > 0) {
        const frame_idx = stack.items.len - 1;
        if (stack.items[frame_idx].child_idx == 0) {
            // Preorder visit of `bid`.
            const bid = stack.items[frame_idx].bid;
            const mem = &stack.items[frame_idx].mem;
            const blk = &f.blocks.items[bid];

            // Memory maps (`array_len`, `load_field`, `get_packed_elem`) may only be inherited
            // from `idom[bid]` when `bid` has a single CFG predecessor (no side-effecting merge!).
            // Dominator-scoped `shape_guard`s remain valid across merge points whenever no block
            // in the function can mutate object shapes.
            if (bid != 0 and dom.preds[bid].items.len != 1) {
                mem.clearMem();
                if (fn_can_mutate_shapes) mem.guards.clearRetainingCapacity();
            }

            for (blk.insts.items) |iid| {
                const inst = &f.insts.items[iid];
                if (inst.dead) continue;
                if (remap) |r| {
                    if (inst.a != ir.NONE_VAL) inst.a = resolveRemap(r, inst.a);
                    if (inst.b != ir.NONE_VAL) inst.b = resolveRemap(r, inst.b);
                    if (inst.c != ir.NONE_VAL) inst.c = resolveRemap(r, inst.c);
                }

                switch (inst.op) {
                    .shape_guard => {
                        const gk = GuardKey{ .obj = inst.a, .shape_id = inst.shape_id };
                        if (mem.guards.contains(gk)) {
                            inst.dead = true;
                            stats.guards_eliminated += 1;
                        } else {
                            try mem.guards.put(allocator, gk, {});
                        }
                        continue;
                    },
                    .store_field => {
                        // Invalidate all cached loads for this slot (alias-safe), then forward this exact (obj, slot)!
                        field_rm_buf.clearRetainingCapacity();
                        var it = mem.fields.iterator();
                        while (it.next()) |e| {
                            if (e.key_ptr.slot == inst.slot_index) try field_rm_buf.append(allocator, e.key_ptr.*);
                        }
                        for (field_rm_buf.items) |rk| _ = mem.fields.remove(rk);
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL) {
                            const val_ty = f.insts.items[inst.b].ty;
                            try mem.fields.put(allocator, .{ .obj = inst.a, .slot = inst.slot_index, .ty = val_ty }, .{ .val = inst.b, .from_store = true });
                        }
                        continue;
                    },
                    .load_field => {
                        if (inst.a != ir.NONE_VAL) {
                            const fk = FieldKey{ .obj = inst.a, .slot = inst.slot_index, .ty = inst.ty };
                            if (mem.fields.get(fk)) |existing| {
                                if (remap == null) {
                                    const buf = try allocator.alloc(ir.ValueId, n);
                                    @memset(buf, ir.NONE_VAL);
                                    remap = buf;
                                }
                                remap.?[iid] = resolveRemap(remap.?, existing.val);
                                inst.dead = true;
                                if (existing.from_store) {
                                    stats.loads_forwarded += 1;
                                } else {
                                    stats.cse_eliminated += 1;
                                }
                            } else {
                                try mem.fields.put(allocator, fk, .{ .val = iid, .from_store = false });
                            }
                        }
                        continue;
                    },
                    .set_packed_elem => {
                        // Invalidate array lengths and all cached element reads (aliasing safety), then forward (arr, idx)
                        // only when the index is proven non-negative (or bounds-checked via `shape_id == 1`)!
                        mem.array_lens.clearRetainingCapacity();
                        mem.elems.clearRetainingCapacity();
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and inst.c != ir.NONE_VAL and
                            (inst.shape_id == 1 or isKnownNonNeg(f, inst.b, 0)))
                        {
                            const val_ty = f.insts.items[inst.c].ty;
                            try mem.elems.put(allocator, .{ .arr = inst.a, .idx = inst.b, .ty = val_ty }, .{ .val = inst.c, .from_store = true });
                        }
                        continue;
                    },
                    .get_packed_elem => {
                        if (inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL) {
                            const ek = ElemKey{ .arr = inst.a, .idx = inst.b, .ty = inst.ty };
                            if (mem.elems.get(ek)) |existing| {
                                if (remap == null) {
                                    const buf = try allocator.alloc(ir.ValueId, n);
                                    @memset(buf, ir.NONE_VAL);
                                    remap = buf;
                                }
                                remap.?[iid] = resolveRemap(remap.?, existing.val);
                                inst.dead = true;
                                if (existing.from_store) {
                                    stats.loads_forwarded += 1;
                                } else {
                                    stats.cse_eliminated += 1;
                                }
                            } else {
                                try mem.elems.put(allocator, ek, .{ .val = iid, .from_store = false });
                            }
                        }
                        continue;
                    },
                    .array_len => {
                        if (inst.a != ir.NONE_VAL) {
                            if (mem.array_lens.get(inst.a)) |existing| {
                                if (remap == null) {
                                    const buf = try allocator.alloc(ir.ValueId, n);
                                    @memset(buf, ir.NONE_VAL);
                                    remap = buf;
                                }
                                remap.?[iid] = resolveRemap(remap.?, existing);
                                inst.dead = true;
                                stats.cse_eliminated += 1;
                            } else {
                                try mem.array_lens.put(allocator, inst.a, iid);
                            }
                        }
                        continue;
                    },
                    .packed_array_push, .packed_array_pop, .array_push, .set_elem, .packed_array_fill, .packed_array_reverse => {
                        mem.array_lens.clearRetainingCapacity();
                        mem.elems.clearRetainingCapacity();
                        continue;
                    },
                    .set_prop_ic, .get_prop_ic, .call_static, .call_closure, .call_rt, .coro_suspend => {
                        mem.clearMem();
                        mem.guards.clearRetainingCapacity();
                        continue;
                    },
                    else => {},
                }

                if (!isCsePure(inst.op) and inst.op != .str_len) continue;
                var op_norm = inst.op;
                var a = inst.a;
                var b = inst.b;
                // Commutative & swapped-comparison canonicalization (`a > b` == `b < a`, `a >= b` == `b <= a`).
                const is_comm = (op_norm == .add_i64 or op_norm == .mul_i64 or op_norm == .bit_and or op_norm == .bit_or or
                    op_norm == .bit_xor or op_norm == .add_f64 or op_norm == .mul_f64 or op_norm == .math_imul or
                    op_norm == .cmp_eq or op_norm == .cmp_ne or op_norm == .str_eq or
                    op_norm == .math_min or op_norm == .math_max);
                if (is_comm and a > b) {
                    const tmp = a;
                    a = b;
                    b = tmp;
                } else if (op_norm == .cmp_gt) {
                    op_norm = .cmp_lt;
                    const tmp = a;
                    a = b;
                    b = tmp;
                } else if (op_norm == .cmp_ge) {
                    op_norm = .cmp_le;
                    const tmp = a;
                    a = b;
                    b = tmp;
                }
                const key = ExprKey{ .op = op_norm, .ty = inst.ty, .a = a, .b = b, .c = inst.c };
                if (expr_map.get(key)) |existing| {
                    if (remap == null) {
                        const buf = try allocator.alloc(ir.ValueId, n);
                        @memset(buf, ir.NONE_VAL);
                        remap = buf;
                    }
                    remap.?[iid] = resolveRemap(remap.?, existing);
                    inst.dead = true;
                    stats.cse_eliminated += 1;
                } else {
                    try expr_map.put(key, iid);
                    try expr_undo.append(allocator, key);
                }
            }
        }

        const bid = stack.items[frame_idx].bid;
        const cidx = stack.items[frame_idx].child_idx;
        if (cidx < dom.children[bid].items.len) {
            const child = dom.children[bid].items[cidx];
            stack.items[frame_idx].child_idx += 1;
            const child_mem = try stack.items[frame_idx].mem.clone(allocator);
            try stack.append(allocator, .{
                .bid = child,
                .expr_mark = expr_undo.items.len,
                .child_idx = 0,
                .mem = child_mem,
            });
        } else {
            var popped = stack.pop().?;
            while (expr_undo.items.len > popped.expr_mark) {
                const k = expr_undo.pop().?;
                _ = expr_map.remove(k);
            }
            popped.mem.deinit(allocator);
        }
    }

    if (remap) |r| applyValueRemap(f, r);
}

// ============================================================================
// Pass 8: Multi-Block Natural Loop Invariant Code Motion (LICM)
// ============================================================================

/// Splitting an edge adds a block that the dominator tree and the loops do not
/// know, so each split starts over on fresh ones. Every round leaves one more
/// loop with an unconditional entry, which cannot be split again.
fn hoistLoopInvariants(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    while (try hoistLoopInvariantsUntilSplit(allocator, f, stats)) {}
}

/// Hoists loop by loop and returns true right after splitting an edge.
fn hoistLoopInvariantsUntilSplit(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !bool {
    if (f.blocks.items.len < 2) return false;

    var dom = try DomTree.build(allocator, f);
    defer dom.deinit(allocator);
    var loops = try findNaturalLoops(allocator, f, &dom);
    defer {
        for (loops.items) |*l| l.deinit(allocator);
        loops.deinit(allocator);
    }
    if (loops.items.len == 0) return false;

    const n_insts = f.insts.items.len;
    const def_block = try allocator.alloc(ir.BlockId, n_insts);
    defer allocator.free(def_block);
    @memset(def_block, 0);
    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        for (blk.insts.items) |iid| {
            if (iid < n_insts) def_block[iid] = blk.id;
        }
    }

    const stored_in_loop = try allocator.alloc(bool, n_insts);
    defer allocator.free(stored_in_loop);

    for (loops.items) |*nl| {
        const header = nl.header;

        // Find unique external predecessor `pre_bid` entering `header`.
        var preheader_opt: ?ir.BlockId = null;
        var ext_preds: usize = 0;
        for (dom.preds[header].items) |p| {
            if (!nl.in_loop[p]) {
                ext_preds += 1;
                preheader_opt = p;
            }
        }
        if (ext_preds != 1) continue;
        const pre_bid = preheader_opt.?;

        // Check whether preheader unconditionally enters `header` or uses `br_if` (splittable edge!).
        var pre_uncond = false;
        var pre_term_id: ?ir.InstId = null;
        var pi_rev = f.blocks.items[pre_bid].insts.items.len;
        while (pi_rev > 0) {
            pi_rev -= 1;
            const ti_id = f.blocks.items[pre_bid].insts.items[pi_rev];
            const ti = f.insts.items[ti_id];
            if (ti.dead) continue;
            pre_term_id = ti_id;
            if (ti.op == .br and ti.target_block == header) pre_uncond = true;
            break;
        }
        const can_split_edge = !pre_uncond and pre_term_id != null and f.insts.items[pre_term_id.?].op == .br_if and
            f.insts.items[pre_term_id.?].target_block != f.insts.items[pre_term_id.?].else_block;

        // Scan ALL blocks in the natural loop for side effects and mutated local slots.
        var has_array_mut = false;
        var has_field_stores = false;
        @memset(stored_in_loop, false);
        for (nl.blocks.items) |bid| {
            for (f.blocks.items[bid].insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.op == .store_local and ins.a != ir.NONE_VAL and ins.a < n_insts) {
                    stored_in_loop[ins.a] = true;
                } else if (ins.op == .call_static or ins.op == .call_closure or ins.op == .call_rt or
                    ins.op == .coro_suspend or ins.op == .get_prop_ic or ins.op == .set_prop_ic)
                {
                    has_array_mut = true;
                    has_field_stores = true;
                } else if (ins.op == .array_push or ins.op == .packed_array_push or ins.op == .packed_array_pop or
                    ins.op == .set_packed_elem or ins.op == .set_elem or ins.op == .packed_array_fill or ins.op == .packed_array_reverse)
                {
                    has_array_mut = true;
                } else if (ins.op == .store_field) {
                    has_field_stores = true;
                }
            }
        }

        // Hoist loop-invariant instructions in RPO order across all loop blocks.
        var hoisted: std.ArrayListUnmanaged(ir.InstId) = .empty;
        defer hoisted.deinit(allocator);
        var needs_exec_guard = false;

        for (nl.blocks.items) |bid| {
            // Instructions in `header` are guaranteed to execute on every entered loop iteration;
            // instructions in conditional inner blocks only hoist if purely non-trapping & non-memory.
            const always_executes = (bid == header);

            var kept: std.ArrayListUnmanaged(ir.InstId) = .empty;
            errdefer kept.deinit(f.allocator);
            var blk_hoisted = false;
            var seen_header_barrier = false;

            for (f.blocks.items[bid].insts.items) |iid| {
                if (iid >= n_insts) {
                    try kept.append(f.allocator, iid);
                    continue;
                }
                const ins = f.insts.items[iid];
                const is_inv_local = (ins.op == .load_local and ins.a != ir.NONE_VAL and ins.a < n_insts and
                    def_block[ins.a] < nl.in_loop.len and !nl.in_loop[def_block[ins.a]] and
                    !stored_in_loop[ins.a] and dom.dominates(def_block[ins.a], pre_bid));
                const is_safe_div = (ins.op == .div_i64 or ins.op == .mod_i64) and
                    ins.b != ir.NONE_VAL and f.insts.items[ins.b].op == .const_i64 and
                    f.insts.items[ins.b].imm_i64 != 0 and f.insts.items[ins.b].imm_i64 != -1;
                // Never speculatively hoist heap-allocating/throwing string ops (e.g. `str_repeat(s, 1e9)`)
                // out of untaken conditional branches, potentially 0-trip loops, or past a header barrier.
                const is_non_trapping_pure = isCsePure(ins.op) and !ins.op.mayTrap() and ins.op != .f64_to_i64 and !isLicmAllocatingOrThrowing(ins.op);
                const is_safe_str_hoist = isLicmAllocatingOrThrowing(ins.op) and ins.op != .str_repeat and always_executes and !seen_header_barrier and (pre_uncond or can_split_edge);
                const is_mem_hoistable = always_executes and !seen_header_barrier and (pre_uncond or can_split_edge) and
                    (ins.op == .str_len or (!has_array_mut and (ins.op == .array_len or ins.op == .get_packed_elem)) or (!has_field_stores and ins.op == .load_field));
                const can_hoist = !ins.dead and (is_non_trapping_pure or is_safe_str_hoist or is_safe_div or ins.op == .const_f64 or is_inv_local or is_mem_hoistable);
                if (can_hoist) {
                    const a_ok = (ins.a == ir.NONE_VAL or (ins.a < n_insts and (def_block[ins.a] >= nl.in_loop.len or !nl.in_loop[def_block[ins.a]]) and dom.dominates(def_block[ins.a], pre_bid)));
                    const b_ok = (ins.b == ir.NONE_VAL or (ins.b < n_insts and (def_block[ins.b] >= nl.in_loop.len or !nl.in_loop[def_block[ins.b]]) and dom.dominates(def_block[ins.b], pre_bid)));
                    const c_ok = (ins.c == ir.NONE_VAL or (ins.c < n_insts and (def_block[ins.c] >= nl.in_loop.len or !nl.in_loop[def_block[ins.c]]) and dom.dominates(def_block[ins.c], pre_bid)));
                    if (a_ok and b_ok and c_ok) {
                        if ((is_mem_hoistable or is_safe_str_hoist) and !pre_uncond) needs_exec_guard = true;
                        try hoisted.append(allocator, iid);
                        def_block[iid] = pre_bid;
                        blk_hoisted = true;
                        stats.licm_hoisted += 1;
                        continue;
                    }
                }
                if (always_executes and !ins.dead and (ins.op == .call_static or ins.op == .call_closure or ins.op == .call_rt or
                    ins.op == .coro_suspend or ins.op == .get_prop_ic or ins.op == .set_prop_ic or
                    ins.op == .throw_exc or ins.op == .shape_guard or ins.op.mayTrap()))
                {
                    seen_header_barrier = true;
                }
                try kept.append(f.allocator, iid);
            }

            if (blk_hoisted) {
                f.blocks.items[bid].insts.deinit(f.allocator);
                f.blocks.items[bid].insts = kept;
            } else {
                kept.deinit(f.allocator);
            }
        }

        if (hoisted.items.len > 0) {
            if (needs_exec_guard) {
                // Split `pre_bid -> header` into `pre_bid -> split_pre -> header` so hoisted
                // memory loads execute ONLY when the loop executes at least once (0-trip sound!).
                const split_pre = try f.addBlock();
                const term = &f.insts.items[pre_term_id.?];
                if (term.target_block == header) {
                    term.target_block = split_pre;
                } else if (term.else_block == header) {
                    term.else_block = split_pre;
                }
                try f.blocks.items[split_pre].insts.appendSlice(f.allocator, hoisted.items);
                _ = try f.emit(split_pre, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = header });
                return true;
            } else {
                const pre_blk = &f.blocks.items[pre_bid];
                var insert_at = pre_blk.insts.items.len;
                while (insert_at > 0) {
                    const prev = f.insts.items[pre_blk.insts.items[insert_at - 1]];
                    if (!prev.dead and prev.op.isTerminator()) {
                        insert_at -= 1;
                    } else {
                        break;
                    }
                }
                if (insert_at > 0) {
                    const maybe_cmp_id = pre_blk.insts.items[insert_at - 1];
                    const maybe_cmp = f.insts.items[maybe_cmp_id];
                    // Hoisted code that reads the compare has to stay below it.
                    const cmp_is_used = for (hoisted.items) |hiid| {
                        const hi = f.insts.items[hiid];
                        if (hi.a == maybe_cmp_id or hi.b == maybe_cmp_id or hi.c == maybe_cmp_id) break true;
                        if (std.mem.indexOfScalar(ir.InstId, f.argSlice(hi), maybe_cmp_id) != null) break true;
                    } else false;
                    if (!cmp_is_used and !maybe_cmp.dead and switch (maybe_cmp.op) {
                        .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => true,
                        else => false,
                    }) {
                        insert_at -= 1;
                    }
                }
                try pre_blk.insts.insertSlice(f.allocator, insert_at, hoisted.items);
            }
        }
    }
    return false;
}

// ============================================================================
// Pass 8b: NEON / SSE2 Counted Packed-Array Reduction Auto-Vectorization
// ============================================================================

/// Recognizes counted `for (let i = 0; i < arr.length; i++) sum += arr[i]` loops over
/// packed unboxed arrays and lowers the inner loop to `packed_array_sum_{i64,f64}`,
/// which backends emit as 4-way unrolled 128-bit NEON (`add.2d`/`fadd.2d`) / SSE2 SIMD!
fn vectorizeArraySumLoops(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const nb = f.blocks.items.len;
    if (nb < 2) return;

    for (f.blocks.items, 0..) |*body_blk, bid_u| {
        if (body_blk.is_dead) continue;
        const body_bid: ir.BlockId = @intCast(bid_u);

        // Must be a self-loop ending in `br_if(cmp_lt(next_i, len), body_bid, exit_bid)`.
        var live: std.ArrayListUnmanaged(ir.InstId) = .empty;
        defer live.deinit(allocator);
        for (body_blk.insts.items) |iid| {
            if (!f.insts.items[iid].dead) try live.append(allocator, iid);
        }
        if (live.items.len < 6 or live.items.len > 14) continue;

        const br_i = f.insts.items[live.items[live.items.len - 1]];
        if (br_i.op != .br_if or br_i.target_block != body_bid or br_i.else_block == body_bid) continue;
        const exit_bid = br_i.else_block;
        if (br_i.a == ir.NONE_VAL) continue;
        const cmp_i = f.insts.items[br_i.a];
        if (cmp_i.op != .cmp_lt or cmp_i.a == ir.NONE_VAL or cmp_i.b == ir.NONE_VAL) continue;
        const len_i = f.insts.items[cmp_i.b];
        if (len_i.op != .array_len or len_i.a == ir.NONE_VAL) continue;
        const arr_val = len_i.a;

        // Scan body for exact pattern: one `get_packed_elem(arr_val, idx_ld)`, one `add_i64(sum_ld, elem)`,
        // one `add_i64(idx_ld, 1)`, two `store_local`s (`sum_slot`, `idx_slot`), and ZERO other side effects.
        // Note: `f64` reductions are NOT auto-vectorized because IEEE-754 floating-point addition is
        // non-associative and 4-way SIMD reassociation changes rounding results.
        var elem_id: ?ir.ValueId = null;
        var sum_add_id: ?ir.ValueId = null;
        var idx_inc_id: ?ir.ValueId = null;
        var sum_slot: ?ir.ValueId = null;
        var idx_slot: ?ir.ValueId = null;
        var elem_pos: usize = 0;
        var sum_add_pos: usize = 0;
        var sum_store_pos: usize = 0;
        var idx_store_pos: usize = 0;
        var is_f64 = false;
        var valid = true;

        for (live.items, 0..) |iid, li| {
            const ins = f.insts.items[iid];
            switch (ins.op) {
                .const_i64, .const_f64, .load_local, .cmp_lt, .br_if, .array_len => {},
                .get_packed_elem => {
                    if (elem_id != null or ins.a != arr_val) {
                        valid = false;
                        break;
                    }
                    elem_id = iid;
                    elem_pos = li;
                    is_f64 = (ins.ty == .f64_t);
                },
                .add_i64 => {
                    if (ins.b != ir.NONE_VAL and f.insts.items[ins.b].op == .const_i64 and f.insts.items[ins.b].imm_i64 == 1 and iid == cmp_i.a) {
                        idx_inc_id = iid;
                    } else if (elem_id != null and (ins.a == elem_id.? or ins.b == elem_id.?)) {
                        sum_add_id = iid;
                        sum_add_pos = li;
                    } else {
                        valid = false;
                        break;
                    }
                },
                .add_f64 => {
                    valid = false;
                    break;
                },
                .store_local => {
                    if (sum_add_id != null and ins.b == sum_add_id.?) {
                        sum_slot = ins.a;
                        sum_store_pos = li;
                    } else if (idx_inc_id != null and ins.b == idx_inc_id.?) {
                        idx_slot = ins.a;
                        idx_store_pos = li;
                    } else {
                        valid = false;
                        break;
                    }
                },
                else => {
                    valid = false;
                    break;
                },
            }
        }
        if (!valid or is_f64 or elem_id == null or sum_add_id == null or idx_inc_id == null or sum_slot == null or idx_slot == null) continue;
        if (sum_slot.? == idx_slot.?) continue;
        // Require `elem` and `sum` update to happen before storing the incremented index (`i++` after `arr[i]`).
        if (elem_pos >= idx_store_pos or sum_add_pos >= idx_store_pos or sum_store_pos >= idx_store_pos) continue;

        // Verify `idx_ld` loads `idx_slot` before `idx_store`, `elem` indexes by `idx_ld`,
        // and `sum_add` adds `load_local(sum_slot)`.
        const elem_i = f.insts.items[elem_id.?];
        const idx_ld = f.insts.items[elem_i.b];
        if (idx_ld.op != .load_local or idx_ld.a != idx_slot.?) continue;
        const inc_a = f.insts.items[f.insts.items[idx_inc_id.?].a];
        if (inc_a.op != .load_local or inc_a.a != idx_slot.?) continue;
        // Verify `elem_i.b` (idx load) precedes `idx_store` within `body_blk`.
        var idx_ld_pos: ?usize = null;
        for (live.items, 0..) |iid, li| {
            if (iid == elem_i.b) {
                idx_ld_pos = li;
                break;
            }
        }
        if (idx_ld_pos == null or idx_ld_pos.? >= idx_store_pos) continue;

        const sum_add_i = f.insts.items[sum_add_id.?];
        const other_sum = if (sum_add_i.a == elem_id.?) sum_add_i.b else sum_add_i.a;
        const sum_ld = f.insts.items[other_sum];
        if (sum_ld.op != .load_local or sum_ld.a != sum_slot.?) continue;

        // Verify no SSA value defined in `body_blk` is used by any live instruction outside `body_blk`.
        var has_ext_use = false;
        for (f.blocks.items) |other_blk| {
            if (other_blk.is_dead or other_blk.id == body_bid) continue;
            for (other_blk.insts.items) |oiid| {
                const oins = f.insts.items[oiid];
                if (oins.dead) continue;
                for (live.items) |biid| {
                    if (oins.a == biid or oins.b == biid or oins.c == biid) {
                        has_ext_use = true;
                        break;
                    }
                    for (f.argSlice(oins)) |oa| {
                        if (oa == biid) {
                            has_ext_use = true;
                            break;
                        }
                    }
                    if (has_ext_use) break;
                }
                if (has_ext_use) break;
            }
            if (has_ext_use) break;
        }
        if (has_ext_use) continue;

        // Verify unique external preheader initializes `idx_slot` to constant `0` AND guards `arr.length > 0`!
        var preheader_opt: ?ir.BlockId = null;
        var ext_preds: usize = 0;
        for (f.blocks.items) |other| {
            if (other.is_dead or other.id == body_bid) continue;
            for (other.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if ((ins.op == .br and ins.target_block == body_bid) or
                    (ins.op == .br_if and (ins.target_block == body_bid or ins.else_block == body_bid)))
                {
                    ext_preds += 1;
                    preheader_opt = other.id;
                }
            }
        }
        if (ext_preds != 1) continue;
        const pre_blk = &f.blocks.items[preheader_opt.?];
        var init_zero = false;
        var guards_non_empty = false;
        for (pre_blk.insts.items) |iid| {
            const ins = f.insts.items[iid];
            if (ins.dead) continue;
            if (ins.op == .store_local and ins.a == idx_slot.?) {
                const v = f.insts.items[ins.b];
                init_zero = (v.op == .const_i64 and v.imm_i64 == 0);
            } else if (ins.op == .br_if and ins.target_block == body_bid and ins.a != ir.NONE_VAL) {
                const gcmp = f.insts.items[ins.a];
                if (gcmp.op == .cmp_lt and gcmp.a != ir.NONE_VAL and gcmp.b != ir.NONE_VAL) {
                    const ga = f.insts.items[gcmp.a];
                    const gb = f.insts.items[gcmp.b];
                    const a_zero = (ga.op == .const_i64 and ga.imm_i64 == 0) or (ga.op == .load_local and ga.a == idx_slot.?);
                    const b_len = (gb.op == .array_len and gb.a == arr_val);
                    if (a_zero and b_len) guards_non_empty = true;
                } else if (gcmp.op == .cmp_gt and gcmp.a != ir.NONE_VAL and gcmp.b != ir.NONE_VAL) {
                    const ga = f.insts.items[gcmp.a];
                    const gb = f.insts.items[gcmp.b];
                    const a_len = (ga.op == .array_len and ga.a == arr_val);
                    const b_zero = (gb.op == .const_i64 and gb.imm_i64 == 0) or (gb.op == .load_local and gb.a == idx_slot.?);
                    if (a_len and b_zero) guards_non_empty = true;
                }
            }
        }
        if (!init_zero or !guards_non_empty) continue;

        // Rewrite `body_bid` to a single SIMD reduction + exit using a fresh live `array_len`!
        for (body_blk.insts.items) |iid| f.insts.items[iid].dead = true;
        body_blk.insts.clearRetainingCapacity();

        const live_len = try f.emit(body_bid, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = arr_val });
        const vsum = try f.emit(body_bid, .{
            .id = 0,
            .op = .packed_array_sum_i64,
            .ty = .i64_t,
            .a = arr_val,
        });
        const old_s = try f.emit(body_bid, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = sum_slot.? });
        const tot = try f.emit(body_bid, .{
            .id = 0,
            .op = .add_i64,
            .ty = .i64_t,
            .a = old_s,
            .b = vsum,
        });
        _ = try f.emit(body_bid, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = sum_slot.?, .b = tot });
        _ = try f.emit(body_bid, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx_slot.?, .b = live_len });
        _ = try f.emit(body_bid, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = exit_bid });
        stats.loops_vectorized += 1;
    }
}

// ============================================================================
// Pass 8c: Multi-Block Counted-Loop Bounds Check Elimination (BCE)
// ============================================================================

const BoundArrays = struct {
    arrs: [4]ir.ValueId = .{ ir.NONE_VAL, ir.NONE_VAL, ir.NONE_VAL, ir.NONE_VAL },
    count: usize = 0,
    /// `0 <= idx < arr.length - margin` (so `idx + off` is safe for `0 <= off <= margin`).
    margin: i64 = 0,

    fn matches(self: BoundArrays, arr: ir.ValueId) bool {
        for (self.arrs[0..self.count]) |a| {
            if (a == arr) return true;
        }
        return false;
    }
};

fn extractUpperBoundArrays(f: *const ir.FunctionIr, bound_val: ir.ValueId, is_le: bool) BoundArrays {
    var out = BoundArrays{};
    if (bound_val == ir.NONE_VAL or bound_val >= f.insts.items.len) return out;
    const bv = f.insts.items[bound_val];
    if (bv.dead) return out;

    if (bv.op == .array_len and bv.a != ir.NONE_VAL and !is_le) {
        out.arrs[0] = bv.a;
        out.count = 1;
        out.margin = 0;
        return out;
    }
    // `arr.length - k` (`sub_i64(array_len(arr), const k)` or `add_i64(array_len(arr), const -k)`)
    if ((bv.op == .sub_i64 or bv.op == .add_i64) and bv.a != ir.NONE_VAL and bv.b != ir.NONE_VAL) {
        const la = f.insts.items[bv.a];
        const lb = f.insts.items[bv.b];
        if (la.op == .array_len and la.a != ir.NONE_VAL and lb.op == .const_i64) {
            const k: i64 = if (bv.op == .sub_i64) lb.imm_i64 else -%lb.imm_i64;
            const eff_margin: i64 = if (is_le) k - 1 else k;
            if (eff_margin >= 0 and k >= 0) {
                out.arrs[0] = la.a;
                out.count = 1;
                out.margin = eff_margin;
                return out;
            }
        }
    }
    // `Math.min(a.length, b.length)` -> proves BOTH arrays!
    if (bv.op == .math_min and !is_le and bv.a != ir.NONE_VAL and bv.b != ir.NONE_VAL) {
        const la = f.insts.items[bv.a];
        const lb = f.insts.items[bv.b];
        if (la.op == .array_len and la.a != ir.NONE_VAL and lb.op == .array_len and lb.a != ir.NONE_VAL) {
            out.arrs[0] = la.a;
            out.arrs[1] = lb.a;
            out.count = 2;
            out.margin = 0;
            return out;
        }
    }
    // Fixed-size `alloc_packed_array_sized(bound_val)` (e.g. `new Int32Array(n)` with `i < n`):
    // if the array is never mutated in length (no push/pop), `arr.length == bound_val` holds!
    if (!is_le) {
        for (f.insts.items) |ins| {
            if (ins.dead or ins.op != .alloc_packed_array_sized or ins.a != bound_val) continue;
            var len_mutated = false;
            for (f.insts.items) |u| {
                if (u.dead) continue;
                if ((u.op == .packed_array_push or u.op == .packed_array_pop) and u.a == ins.id) {
                    len_mutated = true;
                    break;
                }
            }
            if (!len_mutated and out.count < out.arrs.len) {
                out.arrs[out.count] = ins.id;
                out.count += 1;
            }
        }
        if (out.count > 0) {
            out.margin = 0;
            return out;
        }
    }
    return out;
}

/// Proves `0 <= i + off < arr.length` across single-block AND multi-block natural loops:
/// - Ascending `i < arr.length`, `i < arr.length - k`, `i <= arr.length - k`, strided `i += step`
/// - Multi-array `i < Math.min(a.length, b.length)`
/// - Descending `for (let i = arr.length - k; i >= 0; i -= step)`
/// Marks proven `get_packed_elem`/`set_packed_elem` with `shape_id = 1` (`bounds_proved`).
fn eliminateLoopBoundsChecks(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    if (f.blocks.items.len < 2) return;

    var dom = try DomTree.build(allocator, f);
    defer dom.deinit(allocator);
    var loops = try findNaturalLoops(allocator, f, &dom);
    defer {
        for (loops.items) |*l| l.deinit(allocator);
        loops.deinit(allocator);
    }

    for (loops.items) |*nl| {
        if (nl.latches.items.len != 1) continue;
        const header = nl.header;
        const latch = nl.latches.items[0];

        // Find unique external predecessor `pre_bid` of `header`.
        var pre_opt: ?ir.BlockId = null;
        var ext_preds: usize = 0;
        for (dom.preds[header].items) |p| {
            if (!nl.in_loop[p]) {
                ext_preds += 1;
                pre_opt = p;
            }
        }
        if (ext_preds != 1) continue;

        // Inspect latch terminator (bottom-tested loop) OR header terminator (header-tested loop).
        const getLastLive = struct {
            fn find(func: *const ir.FunctionIr, bid: ir.BlockId) ?ir.InstId {
                const b = &func.blocks.items[bid];
                var s = b.insts.items.len;
                while (s > 0) {
                    s -= 1;
                    if (!func.insts.items[b.insts.items[s]].dead) return b.insts.items[s];
                }
                return null;
            }
        }.find;

        const latch_term_id = getLastLive(f, latch) orelse continue;
        const latch_term = f.insts.items[latch_term_id];
        const header_term_id = getLastLive(f, header) orelse continue;
        const header_term = f.insts.items[header_term_id];

        var is_bottom_tested = false;
        var cmp_id: ir.ValueId = ir.NONE_VAL;
        var cmp_inverted = false;

        if (latch_term.op == .br_if and latch_term.a != ir.NONE_VAL and
            ((latch_term.target_block == header and !nl.in_loop[latch_term.else_block]) or
                (latch_term.else_block == header and !nl.in_loop[latch_term.target_block])))
        {
            is_bottom_tested = true;
            cmp_id = latch_term.a;
            cmp_inverted = (latch_term.else_block == header);
        } else if (header != latch and header_term.op == .br_if and header_term.a != ir.NONE_VAL and
            ((nl.in_loop[header_term.target_block] and !nl.in_loop[header_term.else_block]) or
                (nl.in_loop[header_term.else_block] and !nl.in_loop[header_term.target_block])))
        {
            is_bottom_tested = false;
            cmp_id = header_term.a;
            cmp_inverted = nl.in_loop[header_term.else_block];
        } else {
            continue;
        }

        const raw_cmp = f.insts.items[cmp_id];
        if (raw_cmp.a == ir.NONE_VAL or raw_cmp.b == ir.NONE_VAL) continue;
        const eff_cmp_op = (if (cmp_inverted) invertCmpOpcode(raw_cmp.op) else raw_cmp.op) orelse continue;

        // Normalize comparison so induction variable expression is on LHS (`cmp_lhs`).
        var cmp_op = eff_cmp_op;
        var cmp_lhs = raw_cmp.a;
        var cmp_rhs = raw_cmp.b;

        var ascending = false;
        var descending = false;
        var bounds = BoundArrays{};

        if (cmp_op == .cmp_lt or cmp_op == .cmp_le) {
            bounds = extractUpperBoundArrays(f, cmp_rhs, cmp_op == .cmp_le);
            if (bounds.count > 0) ascending = true;
        } else if (cmp_op == .cmp_gt or cmp_op == .cmp_ge) {
            // Check canonicalized `bound > idx` / `bound >= idx` first.
            const swapped_bounds = extractUpperBoundArrays(f, cmp_lhs, cmp_op == .cmp_ge);
            if (swapped_bounds.count > 0) {
                bounds = swapped_bounds;
                const tmp = cmp_lhs;
                cmp_lhs = cmp_rhs;
                cmp_rhs = tmp;
                cmp_op = if (cmp_op == .cmp_gt) .cmp_lt else .cmp_le;
                ascending = true;
            } else {
                // Descending loop: `i >= 0` or `i > -1`!
                const rhs_i = f.insts.items[cmp_rhs];
                if (rhs_i.op == .const_i64 and ((cmp_op == .cmp_ge and rhs_i.imm_i64 == 0) or (cmp_op == .cmp_gt and rhs_i.imm_i64 == -1))) {
                    descending = true;
                }
            }
        }
        if (!ascending and !descending) continue;

        // Identify induction variable slot & step expression.
        var idx_slot: ir.ValueId = ir.NONE_VAL;
        var step_val_id: ir.ValueId = ir.NONE_VAL;

        if (is_bottom_tested) {
            const step_i = f.insts.items[cmp_lhs];
            if (step_i.a == ir.NONE_VAL or step_i.b == ir.NONE_VAL) continue;
            const rhs_k = f.insts.items[step_i.b];
            if (rhs_k.op != .const_i64) continue;
            const ld_i = f.insts.items[step_i.a];
            if (ld_i.op != .load_local or ld_i.a == ir.NONE_VAL) continue;

            if (ascending) {
                if (step_i.op != .add_i64 or rhs_k.imm_i64 < 1 or rhs_k.imm_i64 > 1024) continue;
            } else {
                const is_dec = (step_i.op == .sub_i64 and rhs_k.imm_i64 >= 1 and rhs_k.imm_i64 <= 1024) or
                    (step_i.op == .add_i64 and rhs_k.imm_i64 <= -1 and rhs_k.imm_i64 >= -1024);
                if (!is_dec) continue;
            }
            idx_slot = ld_i.a;
            step_val_id = cmp_lhs;
        } else {
            // Header-tested: `cmp_lhs` is directly `load_local(idx_slot)`.
            const ld_i = f.insts.items[cmp_lhs];
            if (ld_i.op != .load_local or ld_i.a == ir.NONE_VAL) continue;
            idx_slot = ld_i.a;
        }

        // Verify entire loop body has no array-resizing ops or calls, and `idx_slot` is stored ONLY ONCE!
        var idx_stores: u32 = 0;
        var idx_store_bid: ir.BlockId = 0;
        var idx_store_pos: usize = 0;
        var safe_body = true;

        for (nl.blocks.items) |bid| {
            for (f.blocks.items[bid].insts.items, 0..) |iid, bi| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                switch (ins.op) {
                    .packed_array_push, .packed_array_pop, .array_push, .call_static, .call_closure, .call_rt, .coro_suspend, .get_prop_ic, .set_prop_ic => {
                        safe_body = false;
                        break;
                    },
                    .store_local => {
                        if (ins.a == idx_slot) {
                            idx_stores += 1;
                            idx_store_bid = bid;
                            idx_store_pos = bi;
                            if (is_bottom_tested) {
                                if (ins.b != step_val_id) {
                                    safe_body = false;
                                    break;
                                }
                            } else {
                                // Header-tested: verify stored value is `add_i64(load(idx), +step)` or `sub_i64(load(idx), +step)`.
                                if (ins.b == ir.NONE_VAL) {
                                    safe_body = false;
                                    break;
                                }
                                const st_v = f.insts.items[ins.b];
                                if (st_v.a == ir.NONE_VAL or st_v.b == ir.NONE_VAL) {
                                    safe_body = false;
                                    break;
                                }
                                const sk = f.insts.items[st_v.b];
                                const sld = f.insts.items[st_v.a];
                                if (sld.op != .load_local or sld.a != idx_slot or sk.op != .const_i64) {
                                    safe_body = false;
                                    break;
                                }
                                if (ascending) {
                                    if (st_v.op != .add_i64 or sk.imm_i64 < 1 or sk.imm_i64 > 1024) {
                                        safe_body = false;
                                        break;
                                    }
                                } else {
                                    const is_dec = (st_v.op == .sub_i64 and sk.imm_i64 >= 1 and sk.imm_i64 <= 1024) or
                                        (st_v.op == .add_i64 and sk.imm_i64 <= -1 and sk.imm_i64 >= -1024);
                                    if (!is_dec) {
                                        safe_body = false;
                                        break;
                                    }
                                }
                            }
                        }
                    },
                    else => {},
                }
            }
            if (!safe_body) break;
        }
        if (!safe_body or idx_stores != 1) continue;

        // Walk through a single-pred unconditional LICM split preheader if present!
        var guard_bid = pre_opt.?;
        var guard_target: ir.BlockId = header;
        {
            const pblk = &f.blocks.items[guard_bid];
            var ends_uncond_to_hdr = false;
            var writes_idx_in_pre = false;
            for (pblk.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.op == .store_local and ins.a == idx_slot) writes_idx_in_pre = true;
                if (ins.op == .br and ins.target_block == header) ends_uncond_to_hdr = true;
            }
            if (ends_uncond_to_hdr and !writes_idx_in_pre and dom.preds[guard_bid].items.len == 1) {
                guard_target = guard_bid;
                guard_bid = dom.preds[guard_bid].items[0];
            }
        }

        const pre_blk = &f.blocks.items[guard_bid];
        if (ascending) {
            var init_nonneg = false;
            var init_val_id: ir.ValueId = ir.NONE_VAL;
            var init_const: i64 = 0;
            var entry_guarded = !is_bottom_tested; // header-tested loops check `< bound` before entering body!

            for (pre_blk.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.op == .store_local and ins.a == idx_slot and ins.b != ir.NONE_VAL) {
                    const v = f.insts.items[ins.b];
                    if (v.op == .const_i64 and v.imm_i64 >= 0) {
                        init_nonneg = true;
                        init_val_id = ins.b;
                        init_const = v.imm_i64;
                    } else {
                        init_nonneg = false;
                    }
                } else if (is_bottom_tested and ins.op == .br_if and ins.target_block == guard_target and ins.a != ir.NONE_VAL) {
                    const gcmp = f.insts.items[ins.a];
                    if (gcmp.a != ir.NONE_VAL and gcmp.b != ir.NONE_VAL) {
                        const ga = f.insts.items[gcmp.a];
                        const gb = f.insts.items[gcmp.b];
                        const a_is_init = (gcmp.a == init_val_id) or
                            (ga.op == .load_local and ga.a == idx_slot) or
                            (init_nonneg and ga.op == .const_i64 and ga.imm_i64 == init_const);
                        const b_is_init = (gcmp.b == init_val_id) or
                            (gb.op == .load_local and gb.a == idx_slot) or
                            (init_nonneg and gb.op == .const_i64 and gb.imm_i64 == init_const);
                        const b_matches = (gcmp.b == cmp_rhs) or
                            (bounds.count == 1 and bounds.margin == 0 and gb.op == .array_len and gb.a == bounds.arrs[0]);
                        const a_matches = (gcmp.a == cmp_rhs) or
                            (bounds.count == 1 and bounds.margin == 0 and ga.op == .array_len and ga.a == bounds.arrs[0]);
                        if (((gcmp.op == .cmp_lt or (cmp_op == .cmp_le and gcmp.op == .cmp_le)) and a_is_init and b_matches) or
                            ((gcmp.op == .cmp_gt or (cmp_op == .cmp_le and gcmp.op == .cmp_ge)) and a_matches and b_is_init) or
                            (gcmp.op == .cmp_ne and init_nonneg and init_const == 0 and bounds.margin == 0 and ((a_matches and b_is_init) or (b_matches and a_is_init))))
                        {
                            entry_guarded = true;
                        }
                    }
                }
            }
            if (!init_nonneg or !entry_guarded) continue;
        } else {
            // Descending: preheader must initialize `idx_slot` to `arr.length - k` (`k >= 1`)
            // and (if bottom-tested) guard entry with `init >= 0` / `init > -1`!
            var init_val_id: ir.ValueId = ir.NONE_VAL;
            var entry_guarded = !is_bottom_tested;
            for (pre_blk.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.op == .store_local and ins.a == idx_slot and ins.b != ir.NONE_VAL) {
                    const init_bounds = extractUpperBoundArrays(f, ins.b, true); // `arr.length - k` with k >= 1
                    if (init_bounds.count > 0) {
                        bounds = init_bounds;
                        init_val_id = ins.b;
                    } else {
                        bounds = .{};
                    }
                } else if (is_bottom_tested and ins.op == .br_if and ins.target_block == guard_target and ins.a != ir.NONE_VAL and init_val_id != ir.NONE_VAL) {
                    const gcmp = f.insts.items[ins.a];
                    if (gcmp.a != ir.NONE_VAL and gcmp.b != ir.NONE_VAL) {
                        const ga = f.insts.items[gcmp.a];
                        const gb = f.insts.items[gcmp.b];
                        const a_is_init = (gcmp.a == init_val_id) or (ga.op == .load_local and ga.a == idx_slot);
                        if (a_is_init and gb.op == .const_i64 and ((gcmp.op == .cmp_ge and gb.imm_i64 == 0) or (gcmp.op == .cmp_gt and gb.imm_i64 == -1))) {
                            entry_guarded = true;
                        }
                    }
                }
            }
            if (bounds.count == 0 or !entry_guarded) continue;
        }

        // Compute all loop blocks forward-reachable from `idx_store_bid` without crossing `header`
        // (even when `idx_store_bid` does not dominate them, e.g. `if (cond) i++; arr[i]`).
        const after_idx_store = try allocator.alloc(bool, f.blocks.items.len);
        defer allocator.free(after_idx_store);
        @memset(after_idx_store, false);
        var reach_q: std.ArrayListUnmanaged(ir.BlockId) = .empty;
        defer reach_q.deinit(allocator);
        {
            const store_term_id = getLastLive(f, idx_store_bid);
            if (store_term_id) |tid| {
                const st = f.insts.items[tid];
                if (st.op == .br and nl.in_loop[st.target_block] and st.target_block != header) {
                    after_idx_store[st.target_block] = true;
                    try reach_q.append(allocator, st.target_block);
                } else if (st.op == .br_if) {
                    if (nl.in_loop[st.target_block] and st.target_block != header and !after_idx_store[st.target_block]) {
                        after_idx_store[st.target_block] = true;
                        try reach_q.append(allocator, st.target_block);
                    }
                    if (nl.in_loop[st.else_block] and st.else_block != header and !after_idx_store[st.else_block]) {
                        after_idx_store[st.else_block] = true;
                        try reach_q.append(allocator, st.else_block);
                    }
                }
            }
            var qi: usize = 0;
            while (qi < reach_q.items.len) : (qi += 1) {
                const cur = reach_q.items[qi];
                const cur_term_id = getLastLive(f, cur) orelse continue;
                const ct = f.insts.items[cur_term_id];
                if (ct.op == .br and nl.in_loop[ct.target_block] and ct.target_block != header and !after_idx_store[ct.target_block]) {
                    after_idx_store[ct.target_block] = true;
                    try reach_q.append(allocator, ct.target_block);
                } else if (ct.op == .br_if) {
                    if (nl.in_loop[ct.target_block] and ct.target_block != header and !after_idx_store[ct.target_block]) {
                        after_idx_store[ct.target_block] = true;
                        try reach_q.append(allocator, ct.target_block);
                    }
                    if (nl.in_loop[ct.else_block] and ct.else_block != header and !after_idx_store[ct.else_block]) {
                        after_idx_store[ct.else_block] = true;
                        try reach_q.append(allocator, ct.else_block);
                    }
                }
            }
        }

        // Mark all proven `get_packed_elem` / `set_packed_elem` across all loop blocks guaranteed to execute before `idx_store`!
        for (nl.blocks.items) |bid| {
            // Skip any block reachable after `idx_store_bid` without re-entering `header`
            // (including `idx_store_bid` itself if it sits inside an inner loop); also skip
            // `header` itself for header-tested loops.
            if (!is_bottom_tested and bid == header) continue;
            if (after_idx_store[bid]) continue;
            const limit_pos = if (bid == idx_store_bid) idx_store_pos else f.blocks.items[bid].insts.items.len;
            for (f.blocks.items[bid].insts.items[0..limit_pos]) |iid| {
                const ins = &f.insts.items[iid];
                if (ins.dead or ins.shape_id == 1) continue;
                if ((ins.op == .get_packed_elem or ins.op == .set_packed_elem) and bounds.matches(ins.a) and ins.b != ir.NONE_VAL) {
                    const idx_v = f.insts.items[ins.b];
                    var proved = false;
                    if (idx_v.op == .load_local and idx_v.a == idx_slot) {
                        proved = true;
                    } else if (idx_v.op == .add_i64 and idx_v.a != ir.NONE_VAL and idx_v.b != ir.NONE_VAL) {
                        const base = f.insts.items[idx_v.a];
                        const off = f.insts.items[idx_v.b];
                        if (base.op == .load_local and base.a == idx_slot and off.op == .const_i64 and
                            off.imm_i64 >= 0 and off.imm_i64 <= bounds.margin)
                        {
                            proved = true;
                        }
                    }
                    if (proved) {
                        ins.shape_id = 1; // bounds_proved: 0 <= idx < arr.length!
                        stats.bounds_checks_eliminated += 1;
                    }
                }
            }
        }
    }
}

// ============================================================================
// Pass 10: Direct Tail-Call Optimization & Associative Accumulator Recursion Loopification
// ============================================================================

/// Transforms:
/// 1) Direct self-tail-calls `return self(a, b, ...)` into an in-place O(1)-stack loop.
/// 2) 1-param associative additive/multiplicative self-recursion like `fib(n)`:
///      `if (n < 2) return n; return fib(n - 1) + fib(n - 2);`
///    into a shrink-wrap-preserving accumulator loop:
///      `if (n < 2) return n; let acc = 0, cur = n; do { acc += fib(cur - 1); cur -= 2; } while (cur >= 2); return acc + cur;`
///    Halves recursive call count while keeping the 3-instruction base-case fast return!
fn optimizeTailAndAccumulatorRecursion(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    if (f.blocks.items.len < 2 or f.param_types.items.len == 0) return;

    // Pattern A: 1-parameter shrink-wrappable binary/accumulator recursion (`fib(n-1) + fib(n-2)` or `n * fact(n-1)`).
    if (f.param_types.items.len == 1 and f.return_type == .i64_t and f.param_types.items[0] == .i64_t) {
        if (try tryLoopifyAdditiveRecursion(allocator, f)) {
            stats.tail_loops_created += 1;
            return;
        }
    }

    // Pattern B: Direct self-tail-call `r = call_static @self(args...); ret r`.
    if (try tryLoopifyDirectTailCall(allocator, f)) {
        stats.tail_loops_created += 1;
    }
}

fn tryLoopifyAdditiveRecursion(allocator: std.mem.Allocator, f: *ir.FunctionIr) !bool {
    if (f.param_types.items.len != 1 or f.return_type != .i64_t or f.param_types.items[0] != .i64_t) return false;
    // Match canonical 3-block shape:
    //   bb0: param0 (p0), const K, cmp_lt/le(p0, K), br_if -> fast_ret_bb, rec_bb
    //   fast_ret_bb: ret p0 (or ret const)
    //   rec_bb: ... r1 = call_static @self(arg1); ... r2 = call_static @self(arg2); sum = add_i64(r1, r2); ret sum
    var live_blocks: usize = 0;
    for (f.blocks.items) |b| {
        if (!b.is_dead) live_blocks += 1;
    }
    if (live_blocks != 3) return false;

    const bb0 = &f.blocks.items[0];
    var p0_id: ?ir.ValueId = null;
    var cmp_id: ?ir.ValueId = null;
    var br_id: ?ir.ValueId = null;

    for (bb0.insts.items) |iid| {
        const ins = f.insts.items[iid];
        if (ins.dead) continue;
        switch (ins.op) {
            .param => {
                if (ins.imm_i64 != 0 or p0_id != null) return false;
                p0_id = iid;
            },
            .const_i64, .const_bool => {},
            .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge, .cmp_eq, .cmp_ne => {
                if (cmp_id != null) return false;
                cmp_id = iid;
            },
            .br_if => {
                if (br_id != null) return false;
                br_id = iid;
            },
            else => return false,
        }
    }
    const p0 = p0_id orelse return false;
    const cid = cmp_id orelse return false;
    const bid = br_id orelse return false;
    const cmp_inst = f.insts.items[cid];
    const br_inst = f.insts.items[bid];
    if (br_inst.a != cid or cmp_inst.a != p0 or cmp_inst.b == ir.NONE_VAL) return false;
    const cmp_rhs = f.insts.items[cmp_inst.b];
    if (cmp_rhs.op != .const_i64) return false;

    // Identify base_bb (pure `ret p0` or `ret const`) and rec_bb (ends with `add_i64(r1, r2); ret sum`).
    const base_bb_id = br_inst.target_block;
    const rec_bb_id = br_inst.else_block;
    if (base_bb_id == 0 or rec_bb_id == 0 or base_bb_id == rec_bb_id) return false;

    const base_blk = &f.blocks.items[base_bb_id];
    var base_ret_val: ?ir.ValueId = null;
    for (base_blk.insts.items) |iid| {
        const ins = f.insts.items[iid];
        if (ins.dead) continue;
        if (ins.op == .const_i64) continue;
        if (ins.op == .ret and ins.a != ir.NONE_VAL) {
            const rv = f.insts.items[ins.a];
            if (ins.a == p0 or rv.op == .const_i64) {
                base_ret_val = ins.a;
                continue;
            }
        }
        return false;
    }
    const base_rv = base_ret_val orelse return false;

    // Inspect rec_bb: must end with `r2 = call_static @self(arg2); sum = add_i64(r1, r2); ret sum`
    // where `r1` is computed before `r2` (e.g., `r1 = call_static @self(n - 1)` or `r1 = n`).
    const rec_blk = &f.blocks.items[rec_bb_id];
    var live_rec: std.ArrayListUnmanaged(ir.InstId) = .empty;
    defer live_rec.deinit(allocator);
    for (rec_blk.insts.items) |iid| {
        if (!f.insts.items[iid].dead) try live_rec.append(allocator, iid);
    }
    if (live_rec.items.len < 3) return false;
    const ret_iid = live_rec.items[live_rec.items.len - 1];
    const add_iid = live_rec.items[live_rec.items.len - 2];
    const call2_iid = live_rec.items[live_rec.items.len - 3];

    const ret_i = f.insts.items[ret_iid];
    const add_i = f.insts.items[add_iid];
    const call2_i = f.insts.items[call2_iid];

    if (ret_i.op != .ret or ret_i.a != add_iid) return false;
    if (add_i.op != .add_i64 and add_i.op != .mul_i64) return false;
    const accum_op = add_i.op;
    const accum_identity: i64 = if (accum_op == .mul_i64) 1 else 0;
    if (call2_i.op != .call_static or call2_i.catch_block != null or call2_i.symbol == null or !std.mem.eql(u8, call2_i.symbol.?, f.name)) return false;
    for (live_rec.items) |iid| {
        if (f.insts.items[iid].catch_block != null) return false;
    }
    const call2_args = f.argSlice(call2_i);
    if (call2_args.len != 1) return false;
    const next_n_val = call2_args[0];

    // Reject `r + r` / `r * r` (both operands are `call2_iid`) or any extra use of `call2_iid`.
    if (add_i.a == call2_iid and add_i.b == call2_iid) return false;
    var call2_uses: usize = 0;
    for (f.insts.items) |ins| {
        if (ins.dead) continue;
        if (ins.a == call2_iid) call2_uses += 1;
        if (ins.b == call2_iid) call2_uses += 1;
        if (ins.c == call2_iid) call2_uses += 1;
        for (f.argSlice(ins)) |oa| {
            if (oa == call2_iid) call2_uses += 1;
        }
    }
    if (call2_uses != 1) return false;

    const acc_term_val: ir.ValueId = if (add_i.a == call2_iid)
        add_i.b
    else if (add_i.b == call2_iid)
        add_i.a
    else
        return false;

    // Build transformed CFG preserving bb0 -> fast_ret_bb (for 3-instruction shrink-wrapping!)
    //   bb0: if (p0 < K) -> fast_ret_bb else -> init_bb
    //   init_bb: acc = alloc_local(0 or 1); cur = alloc_local(p0); br loop_body_bb
    //   loop_body_bb: [cloned rec_bb prefix with p0 -> cur_v]; acc = acc op acc_term; cur = next_n;
    //                 cmp(cur, K); br_if -> loop_exit_bb, loop_body_bb
    //   loop_exit_bb: ret acc op (base_rv == p0 ? cur : base_const)
    const init_bb = try f.addBlock();
    const loop_body_bb = try f.addBlock();
    const loop_exit_bb = try f.addBlock();

    // Redirect bb0 else_block from rec_bb_id to init_bb.
    f.insts.items[bid].else_block = init_bb;

    // Emit init_bb.
    const z0 = try f.emit(init_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = accum_identity });
    const acc_slot = try f.emit(init_bb, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
    _ = try f.emit(init_bb, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc_slot, .b = z0 });
    const cur_slot = try f.emit(init_bb, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
    _ = try f.emit(init_bb, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = cur_slot, .b = p0 });
    _ = try f.emit(init_bb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = loop_body_bb });

    // Emit loop_body_bb: load cur_slot, clone rec_bb instructions before call2_iid (substituting p0 -> cur_val).
    const cur_val = try f.emit(loop_body_bb, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = cur_slot });
    const vmap = try allocator.alloc(ir.ValueId, f.insts.items.len);
    defer allocator.free(vmap);
    for (0..vmap.len) |i| vmap[i] = @intCast(i);
    vmap[p0] = cur_val;

    // Check if `next_n_val` is used by any prefix instruction before deferring it!
    var next_n_used_in_prefix = false;
    for (live_rec.items[0 .. live_rec.items.len - 3]) |old_iid| {
        const oi = f.insts.items[old_iid];
        if (oi.a == next_n_val or oi.b == next_n_val or oi.c == next_n_val) {
            next_n_used_in_prefix = true;
            break;
        }
        if (oi.args_len > 0) {
            for (f.argSlice(oi)) |oa| {
                if (oa == next_n_val) {
                    next_n_used_in_prefix = true;
                    break;
                }
            }
        }
        if (next_n_used_in_prefix) break;
    }

    for (live_rec.items[0 .. live_rec.items.len - 3]) |old_iid| {
        if (!next_n_used_in_prefix and old_iid == next_n_val) continue; // emit next_n AFTER acc op r1 so r1 stays in x0!
        var cloned = f.insts.items[old_iid];
        if (cloned.a != ir.NONE_VAL and cloned.a < vmap.len) cloned.a = vmap[cloned.a];
        if (cloned.b != ir.NONE_VAL and cloned.b < vmap.len) cloned.b = vmap[cloned.b];
        if (cloned.c != ir.NONE_VAL and cloned.c < vmap.len) cloned.c = vmap[cloned.c];
        if (cloned.args_len > 0) {
            const old_args = f.argSlice(f.insts.items[old_iid]);
            var m_args = try allocator.alloc(ir.ValueId, old_args.len);
            defer allocator.free(m_args);
            for (old_args, 0..) |oa, k| m_args[k] = if (oa < vmap.len) vmap[oa] else oa;
            const span = try f.emitCallArgs(m_args);
            cloned.args_start = span.start;
            cloned.args_len = span.len;
            // Base-case call-site guard peeling: when `if (n < K) return n;` is proven on `@self`,
            // annotate self-call so backends emit `cmp x0, #K; b.<cond> +2; bl _self` — skipping
            // ALL leaf calls (cuts `fib(35)` BL count from 29.8M -> 9.2M)!
            if (cloned.op == .call_static and base_rv == p0 and cloned.args_len == 1 and
                cloned.symbol != null and std.mem.eql(u8, cloned.symbol.?, f.name) and
                cmp_rhs.imm_i64 >= 0 and cmp_rhs.imm_i64 <= 4095)
            {
                cloned.shape_id = @as(u32, @intFromEnum(cmp_inst.op)) + 1;
                cloned.imm_i64 = cmp_rhs.imm_i64;
            }
        }
        const nid = try f.emit(loop_body_bb, cloned);
        vmap[old_iid] = nid;
    }

    const mapped_acc_term = if (acc_term_val < vmap.len) vmap[acc_term_val] else acc_term_val;
    const old_acc = try f.emit(loop_body_bb, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = acc_slot });
    const new_acc = try f.emit(loop_body_bb, .{ .id = 0, .op = accum_op, .ty = .i64_t, .a = old_acc, .b = mapped_acc_term });
    _ = try f.emit(loop_body_bb, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc_slot, .b = new_acc });

    // Emit next_n (e.g. `cur - 2` or `cur - 1`) right before `store_local(cur_slot, next_n)` + `cmp`!
    var mapped_next_n = if (next_n_val < vmap.len) vmap[next_n_val] else next_n_val;
    if (mapped_next_n == next_n_val and next_n_val != p0) {
        var cloned_n = f.insts.items[next_n_val];
        if (cloned_n.a != ir.NONE_VAL and cloned_n.a < vmap.len) cloned_n.a = vmap[cloned_n.a];
        if (cloned_n.b != ir.NONE_VAL and cloned_n.b < vmap.len) cloned_n.b = vmap[cloned_n.b];
        if (cloned_n.c != ir.NONE_VAL and cloned_n.c < vmap.len) cloned_n.c = vmap[cloned_n.c];
        mapped_next_n = try f.emit(loop_body_bb, cloned_n);
    }
    _ = try f.emit(loop_body_bb, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = cur_slot, .b = mapped_next_n });

    // Bottom-tested loop exit check!
    const k_const = try f.emit(loop_body_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = cmp_rhs.imm_i64 });
    const loop_cmp = try f.emit(loop_body_bb, .{
        .id = 0,
        .op = cmp_inst.op,
        .ty = .bool_t,
        .a = mapped_next_n,
        .b = k_const,
    });
    _ = try f.emit(loop_body_bb, .{
        .id = 0,
        .op = .br_if,
        .ty = .void_t,
        .a = loop_cmp,
        .target_block = loop_exit_bb,
        .else_block = loop_body_bb,
    });

    // Emit loop_exit_bb: return acc op base_val!
    const final_acc = try f.emit(loop_exit_bb, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = acc_slot });
    const final_base = if (base_rv == p0)
        try f.emit(loop_exit_bb, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = cur_slot })
    else
        try f.emit(loop_exit_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = f.insts.items[base_rv].imm_i64 });
    const final_sum = try f.emit(loop_exit_bb, .{ .id = 0, .op = accum_op, .ty = .i64_t, .a = final_acc, .b = final_base });
    _ = try f.emit(loop_exit_bb, .{ .id = 0, .op = .ret, .ty = .void_t, .a = final_sum });

    // Mark old rec_bb dead.
    f.blocks.items[rec_bb_id].is_dead = true;
    for (f.blocks.items[rec_bb_id].insts.items) |old_iid| {
        f.insts.items[old_iid].dead = true;
    }

    return true;
}

fn tryLoopifyDirectTailCall(allocator: std.mem.Allocator, f: *ir.FunctionIr) !bool {
    // Find any block ending in `r = call_static @self(args...); ret r` with matching arity.
    var tail_sites: std.ArrayListUnmanaged(struct { bid: ir.BlockId, call_iid: ir.ValueId, ret_iid: ir.ValueId }) = .empty;
    defer tail_sites.deinit(allocator);

    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        var prev_live: ?ir.ValueId = null;
        for (blk.insts.items) |iid| {
            const ins = f.insts.items[iid];
            if (ins.dead) continue;
            if (ins.op == .ret and prev_live != null and ins.a == prev_live.?) {
                const call_i = f.insts.items[prev_live.?];
                if (call_i.op == .call_static and call_i.catch_block == null and
                    call_i.symbol != null and std.mem.eql(u8, call_i.symbol.?, f.name) and
                    call_i.args_len == f.param_types.items.len)
                {
                    try tail_sites.append(allocator, .{ .bid = blk.id, .call_iid = prev_live.?, .ret_iid = iid });
                }
            }
            prev_live = iid;
        }
    }
    if (tail_sites.items.len == 0) return false;

    // Collect param ValueIds in bb0.
    var param_ids = try allocator.alloc(ir.ValueId, f.param_types.items.len);
    defer allocator.free(param_ids);
    @memset(param_ids, ir.NONE_VAL);
    for (f.blocks.items[0].insts.items) |iid| {
        const ins = f.insts.items[iid];
        if (!ins.dead and ins.op == .param and ins.imm_i64 >= 0 and @as(usize, @intCast(ins.imm_i64)) < param_ids.len) {
            param_ids[@intCast(ins.imm_i64)] = iid;
        }
    }
    for (param_ids) |pid| {
        if (pid == ir.NONE_VAL) return false;
    }

    // Create new `loop_head` block containing all non-param instructions from bb0.
    const loop_head = try f.addBlock();
    const param_slots = try allocator.alloc(ir.ValueId, param_ids.len);
    defer allocator.free(param_slots);

    var bb0_new: std.ArrayListUnmanaged(ir.InstId) = .empty;
    errdefer bb0_new.deinit(f.allocator);
    var head_insts: std.ArrayListUnmanaged(ir.InstId) = .empty;
    errdefer head_insts.deinit(f.allocator);

    for (f.blocks.items[0].insts.items) |iid| {
        const ins = f.insts.items[iid];
        if (ins.dead) continue;
        if (ins.op == .param) {
            try bb0_new.append(f.allocator, iid);
        } else {
            try head_insts.append(f.allocator, iid);
        }
    }

    // Emit alloc_local + store_local for each param in bb0, and load_local in loop_head!
    for (param_ids, 0..) |pid, pi| {
        const pty = f.param_types.items[pi];
        const slot_id: ir.ValueId = @intCast(f.insts.items.len);
        try f.insts.append(f.allocator, .{ .id = slot_id, .op = .alloc_local, .ty = pty, .imm_i64 = 1 });
        try bb0_new.append(f.allocator, slot_id);
        const st_id: ir.ValueId = @intCast(f.insts.items.len);
        try f.insts.append(f.allocator, .{ .id = st_id, .op = .store_local, .ty = .void_t, .a = slot_id, .b = pid });
        try bb0_new.append(f.allocator, st_id);
        param_slots[pi] = slot_id;

        const ld_id: ir.ValueId = @intCast(f.insts.items.len);
        try f.insts.append(f.allocator, .{ .id = ld_id, .op = .load_local, .ty = pty, .a = slot_id });
        // Replace all uses of `pid` (except the initial `st_id` in bb0!) with `ld_id`.
        for (f.insts.items) |*inst| {
            if (inst.id == st_id) continue;
            if (inst.a == pid) inst.a = ld_id;
            if (inst.b == pid) inst.b = ld_id;
            if (inst.c == pid) inst.c = ld_id;
        }
        for (f.call_args.items) |*arg| {
            if (arg.* == pid) arg.* = ld_id;
        }
        try head_insts.insert(f.allocator, pi, ld_id);
    }

    const br_to_head_id: ir.ValueId = @intCast(f.insts.items.len);
    try f.insts.append(f.allocator, .{ .id = br_to_head_id, .op = .br, .ty = .void_t, .target_block = loop_head });
    try bb0_new.append(f.allocator, br_to_head_id);

    f.blocks.items[0].insts.deinit(f.allocator);
    f.blocks.items[0].insts = bb0_new;
    f.blocks.items[loop_head].insts = head_insts;

    // Rewrite each tail call site into stores to param_slots + `br loop_head`!
    for (tail_sites.items) |site| {
        const call_i = f.insts.items[site.call_iid];
        const args = try allocator.dupe(ir.ValueId, f.argSlice(call_i));
        defer allocator.free(args);

        f.insts.items[site.call_iid].dead = true;
        f.insts.items[site.ret_iid].dead = true;
        const target_bid = if (site.bid == 0) loop_head else site.bid;

        for (args, 0..) |av, pi| {
            _ = try f.emit(target_bid, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = param_slots[pi], .b = av });
        }
        _ = try f.emit(target_bid, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = loop_head });
    }
    return true;
}

// ============================================================================
// Pass 11: Dead Code Elimination, Hot/Cold Splitting, & Dead Function Stripping
// ============================================================================

fn deadCodeElimination(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    if (n == 0) return;
    const uses = try allocator.alloc(u32, n);
    defer allocator.free(uses);
    @memset(uses, 0);

    for (f.insts.items) |inst| {
        if (inst.dead) continue;
        if (inst.a != ir.NONE_VAL) uses[inst.a] += 1;
        if (inst.b != ir.NONE_VAL) uses[inst.b] += 1;
        if (inst.c != ir.NONE_VAL) uses[inst.c] += 1;
        for (f.argSlice(inst)) |arg| uses[arg] += 1;
    }

    // O(I) worklist DCE: pop zero-use pure instructions and decrement operand uses.
    // Preserve trapping ops (`div_i64`/`mod_i64`/`str_repeat`) so runtime traps/RangeErrors are never dropped.
    var worklist: std.ArrayListUnmanaged(ir.ValueId) = .empty;
    defer worklist.deinit(allocator);
    for (f.insts.items) |inst| {
        if (inst.dead or inst.op == .param or inst.op.hasSideEffects() or inst.op.mayTrap()) continue;
        if (uses[inst.id] == 0) try worklist.append(allocator, inst.id);
    }

    while (worklist.pop()) |id| {
        const inst = &f.insts.items[id];
        if (inst.dead or inst.op == .param or inst.op.hasSideEffects() or inst.op.mayTrap()) continue;
        if (uses[id] != 0) continue;
        inst.dead = true;
        stats.dead_insts_removed += 1;

        const ops = [_]ir.ValueId{ inst.a, inst.b, inst.c };
        for (ops) |op_id| {
            if (op_id != ir.NONE_VAL and uses[op_id] > 0) {
                uses[op_id] -= 1;
                if (uses[op_id] == 0) {
                    const dep = f.insts.items[op_id];
                    if (!dep.dead and dep.op != .param and !dep.op.hasSideEffects() and !dep.op.mayTrap()) {
                        try worklist.append(allocator, op_id);
                    }
                }
            }
        }
        for (f.argSlice(inst.*)) |arg_id| {
            if (arg_id != ir.NONE_VAL and uses[arg_id] > 0) {
                uses[arg_id] -= 1;
                if (uses[arg_id] == 0) {
                    const dep = f.insts.items[arg_id];
                    if (!dep.dead and dep.op != .param and !dep.op.hasSideEffects() and !dep.op.mayTrap()) {
                        try worklist.append(allocator, arg_id);
                    }
                }
            }
        }
    }
}

fn markColdBlocks(f: *ir.FunctionIr) void {
    for (f.blocks.items) |*blk| {
        if (blk.is_dead) continue;
        if (blk.is_catch_pad) blk.is_cold = true;
        if (blk.insts.items.len > 0) {
            const last = f.insts.items[blk.insts.items[blk.insts.items.len - 1]];
            if (!last.dead and last.op == .throw_exc) blk.is_cold = true;
        }
    }
}

fn utf16LenOpt(bytes: []const u8) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            units += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len) {
            units += 1;
            i += 1;
            continue;
        }
        units += if (seq_len == 4) 2 else 1;
        i += seq_len;
    }
    return units;
}

fn utf16ToByteOffOpt(bytes: []const u8, target_u16: usize) usize {
    var u16_pos: usize = 0;
    var i: usize = 0;
    while (i < bytes.len and u16_pos < target_u16) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            u16_pos += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len) {
            u16_pos += 1;
            i += 1;
            continue;
        }
        u16_pos += if (seq_len == 4) 2 else 1;
        i += seq_len;
    }
    return i;
}

fn utf16CharCodeAtOpt(bytes: []const u8, idx_raw: i64) i64 {
    if (idx_raw < 0) return -1;
    const target: usize = @intCast(idx_raw);
    var u16_pos: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            if (u16_pos == target) return bytes[i];
            u16_pos += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len) {
            if (u16_pos == target) return bytes[i];
            u16_pos += 1;
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(bytes[i .. i + seq_len]) catch bytes[i];
        if (cp <= 0xFFFF) {
            if (u16_pos == target) return @intCast(cp);
            u16_pos += 1;
        } else {
            const adj = cp - 0x10000;
            if (u16_pos == target) return @intCast(0xD800 + (adj >> 10));
            if (u16_pos + 1 == target) return @intCast(0xDC00 + (adj & 0x3FF));
            u16_pos += 2;
        }
        i += seq_len;
    }
    return -1;
}

fn strRepeatCannotOverflowJsMax(mod: *const ir.ModuleIr, f: *const ir.FunctionIr, str_val: ir.ValueId, count: i64) bool {
    // ECMAScript String max length (~2^28 - 16 in V8/JSC). `k == 0` and `k == 1` never exceed it.
    const JS_MAX_STR_LEN: usize = 0x0FFF_FFF0;
    if (count < 0) return false;
    if (count <= 1) return true;
    const base = f.insts.items[str_val];
    if (base.op == .const_str and base.imm_i64 >= 0 and @as(usize, @intCast(base.imm_i64)) < mod.strings.items.len) {
        const s = mod.strings.items[@intCast(base.imm_i64)];
        const u16_len = utf16LenOpt(s);
        if (u16_len == 0) return true;
        const cnt: usize = @intCast(count);
        const prod = std.math.mul(usize, u16_len, cnt) catch return false;
        return prod <= JS_MAX_STR_LEN;
    }
    return false;
}

/// Remove unused `str_repeat`s that are proven not to throw. `deadCodeElimination` keeps every
/// `str_repeat` because it cannot see the string table, so it cannot tell a safe one from one that
/// must still raise its RangeError (negative count, or a result that may be too long).
fn removeUnusedSafeRepeats(allocator: std.mem.Allocator, mod: *const ir.ModuleIr, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    const used = try allocator.alloc(bool, n);
    defer allocator.free(used);
    var changed = true;
    // Removing `s.repeat(a).repeat(b)` can leave `s.repeat(a)` unused, so repeat until stable.
    while (changed) {
        changed = false;
        @memset(used, false);
        for (f.insts.items) |inst| {
            if (inst.dead) continue;
            for ([_]ir.ValueId{ inst.a, inst.b, inst.c }) |v| {
                if (v != ir.NONE_VAL) used[v] = true;
            }
            for (f.argSlice(inst)) |v| {
                if (v != ir.NONE_VAL) used[v] = true;
            }
        }
        for (f.insts.items) |*inst| {
            if (inst.dead or inst.op != .str_repeat or used[inst.id]) continue;
            if (inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL) continue;
            if (f.insts.items[inst.a].ty != .js_string_t or f.insts.items[inst.b].op != .const_i64) continue;
            if (!strRepeatCannotOverflowJsMax(mod, f, inst.a, f.insts.items[inst.b].imm_i64)) continue;
            inst.dead = true;
            stats.dead_insts_removed += 1;
            changed = true;
        }
    }
}

/// Module-level compile-time constant string folding & string peepholes: collapses `str_len`,
/// `str_eq`, `str_ends_with`, `str_index_of`, `str_char_code_at`, `str_concat`, `str_trim`,
/// `str_to_upper`, `str_to_lower`, `str_repeat`, `str_slice`, `str_substring`, `i64_to_str`,
/// `f64_to_str`, and `bool_to_str`; reassociates `(x + "a") + "b" -> x + "ab"`, simplifies
/// `str_len(str_concat(a, b)) -> str_len(a) + str_len(b)`, `str_eq(a, "") -> str_len(a) == 0`,
/// `str_repeat(s, 1) -> s`, and idempotent `trim`/`toUpperCase`/`toLowerCase`!
fn foldConstStrings(allocator: std.mem.Allocator, mod: *ir.ModuleIr, stats: *OptStats) !void {
    const MAX_FOLD_STR_LEN: usize = 4096;
    for (mod.functions.items) |*f| {
        const orig_n = f.insts.items.len;
        if (orig_n == 0) continue;

        var remap: ?[]ir.ValueId = null;
        defer if (remap) |r| allocator.free(r);

        const setRemap = struct {
            fn put(alloc: std.mem.Allocator, rm: *?[]ir.ValueId, count: usize, old_v: ir.ValueId, new_v: ir.ValueId) !void {
                if (rm.* == null) {
                    const buf = try alloc.alloc(ir.ValueId, count);
                    @memset(buf, ir.NONE_VAL);
                    rm.* = buf;
                }
                rm.*.?[old_v] = resolveRemap(rm.*.?, new_v);
            }
        }.put;

        for (f.blocks.items, 0..) |_, bid_u| {
            if (f.blocks.items[bid_u].is_dead) continue;
            var pos: usize = 0;
            while (pos < f.blocks.items[bid_u].insts.items.len) : (pos += 1) {
                const iid = f.blocks.items[bid_u].insts.items[pos];
                if (iid >= orig_n) continue;
                const inst = &f.insts.items[iid];
                if (inst.dead) continue;
                if (remap) |r| {
                    if (inst.a != ir.NONE_VAL) inst.a = resolveRemap(r, inst.a);
                    if (inst.b != ir.NONE_VAL) inst.b = resolveRemap(r, inst.b);
                    if (inst.c != ir.NONE_VAL) inst.c = resolveRemap(r, inst.c);
                }

                switch (inst.op) {
                    .str_len => {
                        if (inst.a == ir.NONE_VAL) continue;
                        const src = f.insts.items[inst.a];
                        if (src.op == .const_str and src.imm_i64 >= 0 and @as(usize, @intCast(src.imm_i64)) < mod.strings.items.len) {
                            const s = mod.strings.items[@intCast(src.imm_i64)];
                            // Count UTF-16 code units matching ECMAScript `String.prototype.length`!
                            var u16_len: usize = 0;
                            var si: usize = 0;
                            while (si < s.len) {
                                const seq_len = std.unicode.utf8ByteSequenceLength(s[si]) catch {
                                    u16_len += 1;
                                    si += 1;
                                    continue;
                                };
                                if (si + seq_len > s.len) {
                                    u16_len += 1;
                                    si += 1;
                                    continue;
                                }
                                u16_len += if (seq_len == 4) 2 else 1;
                                si += seq_len;
                            }
                            inst.op = .const_i64;
                            inst.ty = .i64_t;
                            inst.a = ir.NONE_VAL;
                            inst.imm_i64 = @intCast(u16_len);
                            stats.constants_folded += 1;
                        } else if (src.op == .str_concat and src.a != ir.NONE_VAL and src.b != ir.NONE_VAL and
                            f.insts.items[src.a].ty == .js_string_t and f.insts.items[src.b].ty == .js_string_t)
                        {
                            // `str_len(str_concat(a, b)) -> add_i64(str_len(a), str_len(b))` (eliminates concat alloc!)
                            const sa_id = src.a;
                            const sb_id = src.b;
                            const la_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = la_id, .op = .str_len, .ty = .i64_t, .a = sa_id });
                            const lb_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = lb_id, .op = .str_len, .ty = .i64_t, .a = sb_id });
                            try f.blocks.items[bid_u].insts.insert(f.allocator, pos, la_id);
                            try f.blocks.items[bid_u].insts.insert(f.allocator, pos + 1, lb_id);
                            pos += 2;
                            f.insts.items[iid].op = .add_i64;
                            f.insts.items[iid].ty = .i64_t;
                            f.insts.items[iid].a = la_id;
                            f.insts.items[iid].b = lb_id;
                            stats.algebraic_simplified += 1;
                        } else if (src.op == .str_repeat and src.a != ir.NONE_VAL and src.b != ir.NONE_VAL and
                            f.insts.items[src.a].ty == .js_string_t and f.insts.items[src.b].op == .const_i64 and
                            strRepeatCannotOverflowJsMax(mod, f, src.a, f.insts.items[src.b].imm_i64))
                        {
                            // `str_len(str_repeat(s, k)) -> str_len(s) * k` when proven not to throw RangeError!
                            const base_s = src.a;
                            const rep_k = src.b;
                            const ls_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = ls_id, .op = .str_len, .ty = .i64_t, .a = base_s });
                            try f.blocks.items[bid_u].insts.insert(f.allocator, pos, ls_id);
                            pos += 1;
                            f.insts.items[iid].op = .mul_i64;
                            f.insts.items[iid].ty = .i64_t;
                            f.insts.items[iid].a = ls_id;
                            f.insts.items[iid].b = rep_k;
                            stats.algebraic_simplified += 1;
                        } else if ((src.op == .str_slice or src.op == .str_substring) and
                            src.a != ir.NONE_VAL and src.b != ir.NONE_VAL and src.c != ir.NONE_VAL and
                            f.insts.items[src.a].ty == .js_string_t and
                            f.insts.items[src.b].op == .const_i64 and f.insts.items[src.b].imm_i64 == 0 and
                            f.insts.items[src.c].op == .const_i64 and f.insts.items[src.c].imm_i64 >= 0)
                        {
                            // `s.slice(0, k).length === Math.min(s.length, k)` for `k >= 0` (eliminates slice alloc!)
                            const base_s = src.a;
                            const end_k = src.c;
                            const ls_id: ir.ValueId = @intCast(f.insts.items.len);
                            try f.insts.append(f.allocator, .{ .id = ls_id, .op = .str_len, .ty = .i64_t, .a = base_s });
                            try f.blocks.items[bid_u].insts.insert(f.allocator, pos, ls_id);
                            pos += 1;
                            f.insts.items[iid].op = .math_min;
                            f.insts.items[iid].ty = .i64_t;
                            f.insts.items[iid].a = ls_id;
                            f.insts.items[iid].b = end_k;
                            stats.algebraic_simplified += 1;
                        }
                    },
                    .str_eq, .str_ends_with, .str_index_of => {
                        if (inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL) continue;
                        if (inst.a == inst.b) {
                            if (inst.op == .str_index_of) {
                                inst.op = .const_i64;
                                inst.ty = .i64_t;
                                inst.imm_i64 = 0;
                            } else {
                                inst.op = .const_bool;
                                inst.ty = .bool_t;
                                inst.imm_i64 = 1;
                            }
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        const la = f.insts.items[inst.a];
                        const lb = f.insts.items[inst.b];
                        if (inst.op == .str_ends_with and la.op == .str_concat and la.b == inst.b) {
                            // `(x + y).endsWith(y) === true` (zero concat/search!)
                            inst.op = .const_bool;
                            inst.ty = .bool_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = 1;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if (inst.op == .str_ends_with and la.op == .str_concat and la.b != ir.NONE_VAL and
                            f.insts.items[la.b].op == .const_str and lb.op == .const_str)
                        {
                            const cb_i = f.insts.items[la.b];
                            if (cb_i.imm_i64 >= 0 and lb.imm_i64 >= 0 and
                                @as(usize, @intCast(cb_i.imm_i64)) < mod.strings.items.len and
                                @as(usize, @intCast(lb.imm_i64)) < mod.strings.items.len)
                            {
                                const tail_s = mod.strings.items[@intCast(cb_i.imm_i64)];
                                const suf_s = mod.strings.items[@intCast(lb.imm_i64)];
                                if (tail_s.len >= suf_s.len) {
                                    inst.op = .const_bool;
                                    inst.ty = .bool_t;
                                    inst.a = ir.NONE_VAL;
                                    inst.b = ir.NONE_VAL;
                                    inst.imm_i64 = if (std.mem.endsWith(u8, tail_s, suf_s)) 1 else 0;
                                    stats.algebraic_simplified += 1;
                                    continue;
                                } else if (!std.mem.endsWith(u8, suf_s, tail_s)) {
                                    inst.op = .const_bool;
                                    inst.ty = .bool_t;
                                    inst.a = ir.NONE_VAL;
                                    inst.b = ir.NONE_VAL;
                                    inst.imm_i64 = 0;
                                    stats.algebraic_simplified += 1;
                                    continue;
                                }
                            }
                        }
                        if (inst.op == .str_index_of and la.op == .str_concat and la.a == inst.b) {
                            // `(x + y).indexOf(x) === 0` (zero concat/search!)
                            inst.op = .const_i64;
                            inst.ty = .i64_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = 0;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if (inst.op == .str_index_of and la.op == .str_concat and la.a != ir.NONE_VAL and
                            f.insts.items[la.a].op == .const_str and lb.op == .const_str)
                        {
                            // `(const_a + b).indexOf(const_needle)` when `const_needle` already occurs in `const_a`!
                            const ca_i = f.insts.items[la.a];
                            if (ca_i.imm_i64 >= 0 and lb.imm_i64 >= 0 and
                                @as(usize, @intCast(ca_i.imm_i64)) < mod.strings.items.len and
                                @as(usize, @intCast(lb.imm_i64)) < mod.strings.items.len)
                            {
                                const head_s = mod.strings.items[@intCast(ca_i.imm_i64)];
                                const ndl_s = mod.strings.items[@intCast(lb.imm_i64)];
                                if (std.mem.indexOf(u8, head_s, ndl_s)) |p| {
                                    inst.op = .const_i64;
                                    inst.ty = .i64_t;
                                    inst.a = ir.NONE_VAL;
                                    inst.b = ir.NONE_VAL;
                                    inst.imm_i64 = @intCast(utf16LenOpt(head_s[0..p]));
                                    stats.algebraic_simplified += 1;
                                    continue;
                                }
                            }
                        }
                        if (la.op == .str_repeat and la.a == inst.b and la.b != ir.NONE_VAL and
                            f.insts.items[la.b].op == .const_i64 and f.insts.items[la.b].imm_i64 >= 1 and
                            strRepeatCannotOverflowJsMax(mod, f, la.a, f.insts.items[la.b].imm_i64))
                        {
                            // For `k >= 1`: `s.repeat(k).endsWith(s) === true`, `s.repeat(k).indexOf(s) === 0`!
                            if (inst.op == .str_ends_with) {
                                inst.op = .const_bool;
                                inst.ty = .bool_t;
                                inst.a = ir.NONE_VAL;
                                inst.b = ir.NONE_VAL;
                                inst.imm_i64 = 1;
                                stats.algebraic_simplified += 1;
                                continue;
                            } else if (inst.op == .str_index_of) {
                                inst.op = .const_i64;
                                inst.ty = .i64_t;
                                inst.a = ir.NONE_VAL;
                                inst.b = ir.NONE_VAL;
                                inst.imm_i64 = 0;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                        }
                        if (inst.op == .str_eq) {
                            // `(x + y) === x` -> `y.length === 0`, `(x + y) === y` -> `x.length === 0` (both orders)!
                            const rem_s: ?ir.ValueId = if (la.op == .str_concat and la.a == inst.b and la.b != ir.NONE_VAL and f.insts.items[la.b].ty == .js_string_t)
                                la.b
                            else if (la.op == .str_concat and la.b == inst.b and la.a != ir.NONE_VAL and f.insts.items[la.a].ty == .js_string_t)
                                la.a
                            else if (lb.op == .str_concat and lb.a == inst.a and lb.b != ir.NONE_VAL and f.insts.items[lb.b].ty == .js_string_t)
                                lb.b
                            else if (lb.op == .str_concat and lb.b == inst.a and lb.a != ir.NONE_VAL and f.insts.items[lb.a].ty == .js_string_t)
                                lb.a
                            else
                                null;
                            if (rem_s) |rs| {
                                const len_id: ir.ValueId = @intCast(f.insts.items.len);
                                try f.insts.append(f.allocator, .{ .id = len_id, .op = .str_len, .ty = .i64_t, .a = rs });
                                const z_id: ir.ValueId = @intCast(f.insts.items.len);
                                try f.insts.append(f.allocator, .{ .id = z_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                try f.blocks.items[bid_u].insts.insert(f.allocator, pos, len_id);
                                try f.blocks.items[bid_u].insts.insert(f.allocator, pos + 1, z_id);
                                pos += 2;
                                f.insts.items[iid].op = .cmp_eq;
                                f.insts.items[iid].ty = .bool_t;
                                f.insts.items[iid].a = len_id;
                                f.insts.items[iid].b = z_id;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                            // `s.repeat(k1) === s.repeat(k2)` (k1 != k2, k1,k2 >= 0) or `s.repeat(k) === s` (k >= 0, k != 1)
                            // holds if and only if `s.length === 0`!
                            const rep_base: ?ir.ValueId = blk_rb: {
                                if (la.op == .str_repeat and lb.op == .str_repeat and la.a == lb.a and
                                    la.a != ir.NONE_VAL and la.b != ir.NONE_VAL and lb.b != ir.NONE_VAL and
                                    f.insts.items[la.b].op == .const_i64 and f.insts.items[lb.b].op == .const_i64)
                                {
                                    const k1 = f.insts.items[la.b].imm_i64;
                                    const k2 = f.insts.items[lb.b].imm_i64;
                                    if (k1 >= 0 and k2 >= 0 and k1 != k2 and
                                        strRepeatCannotOverflowJsMax(mod, f, la.a, k1) and
                                        strRepeatCannotOverflowJsMax(mod, f, lb.a, k2))
                                    {
                                        break :blk_rb la.a;
                                    }
                                }
                                if (la.op == .str_repeat and la.a == inst.b and la.b != ir.NONE_VAL and
                                    f.insts.items[la.b].op == .const_i64 and f.insts.items[la.b].imm_i64 >= 0 and f.insts.items[la.b].imm_i64 != 1 and
                                    strRepeatCannotOverflowJsMax(mod, f, la.a, f.insts.items[la.b].imm_i64))
                                {
                                    break :blk_rb la.a;
                                }
                                if (lb.op == .str_repeat and lb.a == inst.a and lb.b != ir.NONE_VAL and
                                    f.insts.items[lb.b].op == .const_i64 and f.insts.items[lb.b].imm_i64 >= 0 and f.insts.items[lb.b].imm_i64 != 1 and
                                    strRepeatCannotOverflowJsMax(mod, f, lb.a, f.insts.items[lb.b].imm_i64))
                                {
                                    break :blk_rb lb.a;
                                }
                                break :blk_rb null;
                            };
                            if (rep_base) |rb| {
                                const len_id: ir.ValueId = @intCast(f.insts.items.len);
                                try f.insts.append(f.allocator, .{ .id = len_id, .op = .str_len, .ty = .i64_t, .a = rb });
                                const z_id: ir.ValueId = @intCast(f.insts.items.len);
                                try f.insts.append(f.allocator, .{ .id = z_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                try f.blocks.items[bid_u].insts.insert(f.allocator, pos, len_id);
                                try f.blocks.items[bid_u].insts.insert(f.allocator, pos + 1, z_id);
                                pos += 2;
                                f.insts.items[iid].op = .cmp_eq;
                                f.insts.items[iid].ty = .bool_t;
                                f.insts.items[iid].a = len_id;
                                f.insts.items[iid].b = z_id;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                        }
                        if (lb.op == .const_str and lb.imm_i64 >= 0 and @as(usize, @intCast(lb.imm_i64)) < mod.strings.items.len and
                            mod.strings.items[@intCast(lb.imm_i64)].len == 0 and (inst.op == .str_ends_with or inst.op == .str_index_of))
                        {
                            // Every string ends with "" (true) and has indexOf("") === 0!
                            if (inst.op == .str_index_of) {
                                inst.op = .const_i64;
                                inst.ty = .i64_t;
                                inst.imm_i64 = 0;
                            } else {
                                inst.op = .const_bool;
                                inst.ty = .bool_t;
                                inst.imm_i64 = 1;
                            }
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if (la.op == .const_str and lb.op == .const_str and
                            la.imm_i64 >= 0 and lb.imm_i64 >= 0 and
                            @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len and
                            @as(usize, @intCast(lb.imm_i64)) < mod.strings.items.len)
                        {
                            const sa = mod.strings.items[@intCast(la.imm_i64)];
                            const sb = mod.strings.items[@intCast(lb.imm_i64)];
                            if (inst.op == .str_index_of) {
                                inst.op = .const_i64;
                                inst.ty = .i64_t;
                                inst.imm_i64 = if (std.mem.indexOf(u8, sa, sb)) |p|
                                    @intCast(utf16LenOpt(sa[0..p]))
                                else
                                    -1;
                            } else {
                                const ok = if (inst.op == .str_eq) std.mem.eql(u8, sa, sb) else std.mem.endsWith(u8, sa, sb);
                                inst.op = .const_bool;
                                inst.ty = .bool_t;
                                inst.imm_i64 = if (ok) 1 else 0;
                            }
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            stats.constants_folded += 1;
                        } else if (inst.op == .str_index_of and lb.op == .const_str and lb.imm_i64 >= 0 and
                            @as(usize, @intCast(lb.imm_i64)) < mod.strings.items.len and
                            mod.strings.items[@intCast(lb.imm_i64)].len == 0)
                        {
                            // ECMA-262: `s.indexOf("") === 0` for every string `s`!
                            inst.op = .const_i64;
                            inst.ty = .i64_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = 0;
                            stats.algebraic_simplified += 1;
                        } else if (inst.op == .str_eq) {
                            // `str_eq(s, "")` or `str_eq("", s)` -> `cmp_eq(str_len(s), 0)` (zero runtime call!)
                            const a_empty = (la.op == .const_str and la.imm_i64 >= 0 and @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len and mod.strings.items[@intCast(la.imm_i64)].len == 0);
                            const b_empty = (lb.op == .const_str and lb.imm_i64 >= 0 and @as(usize, @intCast(lb.imm_i64)) < mod.strings.items.len and mod.strings.items[@intCast(lb.imm_i64)].len == 0);
                            const other_s: ?ir.ValueId = if (a_empty and lb.ty == .js_string_t) inst.b else if (b_empty and la.ty == .js_string_t) inst.a else null;
                            if (other_s) |os| {
                                const len_id: ir.ValueId = @intCast(f.insts.items.len);
                                try f.insts.append(f.allocator, .{ .id = len_id, .op = .str_len, .ty = .i64_t, .a = os });
                                const z_id: ir.ValueId = @intCast(f.insts.items.len);
                                try f.insts.append(f.allocator, .{ .id = z_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                try f.blocks.items[bid_u].insts.insert(f.allocator, pos, len_id);
                                try f.blocks.items[bid_u].insts.insert(f.allocator, pos + 1, z_id);
                                pos += 2;
                                f.insts.items[iid].op = .cmp_eq;
                                f.insts.items[iid].ty = .bool_t;
                                f.insts.items[iid].a = len_id;
                                f.insts.items[iid].b = z_id;
                                stats.algebraic_simplified += 1;
                            }
                        }
                    },
                    .str_char_code_at => {
                        if (inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL) continue;
                        const la = f.insts.items[inst.a];
                        const lb = f.insts.items[inst.b];
                        if (la.op == .const_str and lb.op == .const_i64 and
                            la.imm_i64 >= 0 and @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len)
                        {
                            const sa = mod.strings.items[@intCast(la.imm_i64)];
                            inst.op = .const_i64;
                            inst.ty = .i64_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = utf16CharCodeAtOpt(sa, lb.imm_i64);
                            stats.constants_folded += 1;
                        } else if (la.op == .str_concat and la.a != ir.NONE_VAL and
                            f.insts.items[la.a].op == .const_str and lb.op == .const_i64 and lb.imm_i64 >= 0)
                        {
                            // `(const_a + b).charCodeAt(k)` when `0 <= k < const_a.length`!
                            const ca_i = f.insts.items[la.a];
                            if (ca_i.imm_i64 >= 0 and @as(usize, @intCast(ca_i.imm_i64)) < mod.strings.items.len) {
                                const head_s = mod.strings.items[@intCast(ca_i.imm_i64)];
                                if (@as(usize, @intCast(lb.imm_i64)) < utf16LenOpt(head_s)) {
                                    inst.op = .const_i64;
                                    inst.ty = .i64_t;
                                    inst.a = ir.NONE_VAL;
                                    inst.b = ir.NONE_VAL;
                                    inst.imm_i64 = utf16CharCodeAtOpt(head_s, lb.imm_i64);
                                    stats.algebraic_simplified += 1;
                                }
                            }
                        } else if (la.op == .str_repeat and la.a != ir.NONE_VAL and la.b != ir.NONE_VAL and
                            f.insts.items[la.b].op == .const_i64 and f.insts.items[la.b].imm_i64 >= 1 and
                            lb.op == .const_i64 and lb.imm_i64 == 0)
                        {
                            // `s.repeat(k).charCodeAt(0) === s.charCodeAt(0)` for any `k >= 1`!
                            inst.a = la.a;
                            stats.algebraic_simplified += 1;
                        }
                    },
                    .str_concat => {
                        if (inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL) continue;
                        const la = f.insts.items[inst.a];
                        const lb = f.insts.items[inst.b];
                        // Identity elimination: `"" + s -> s` and `s + "" -> s` when `s` is already a string!
                        if (la.op == .const_str and la.imm_i64 >= 0 and @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len and
                            mod.strings.items[@intCast(la.imm_i64)].len == 0 and lb.ty == .js_string_t)
                        {
                            try setRemap(allocator, &remap, orig_n, iid, inst.b);
                            inst.dead = true;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if (lb.op == .const_str and lb.imm_i64 >= 0 and @as(usize, @intCast(lb.imm_i64)) < mod.strings.items.len and
                            mod.strings.items[@intCast(lb.imm_i64)].len == 0 and la.ty == .js_string_t)
                        {
                            try setRemap(allocator, &remap, orig_n, iid, inst.a);
                            inst.dead = true;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        // Reassociate `(x + "a") + "b"` -> `x + "ab"`!
                        if (la.op == .str_concat and la.a != ir.NONE_VAL and la.b != ir.NONE_VAL and
                            f.insts.items[la.a].ty == .js_string_t and f.insts.items[la.b].op == .const_str and
                            lb.op == .const_str)
                        {
                            const mid_c = f.insts.items[la.b];
                            if (mid_c.imm_i64 >= 0 and lb.imm_i64 >= 0 and
                                @as(usize, @intCast(mid_c.imm_i64)) < mod.strings.items.len and
                                @as(usize, @intCast(lb.imm_i64)) < mod.strings.items.len)
                            {
                                const sm = mod.strings.items[@intCast(mid_c.imm_i64)];
                                const sb = mod.strings.items[@intCast(lb.imm_i64)];
                                if (sm.len + sb.len <= MAX_FOLD_STR_LEN) {
                                    const buf = try allocator.alloc(u8, sm.len + sb.len);
                                    defer allocator.free(buf);
                                    @memcpy(buf[0..sm.len], sm);
                                    @memcpy(buf[sm.len..], sb);
                                    const sid = try mod.addString(buf);
                                    const base_x = la.a;
                                    const new_cs: ir.ValueId = @intCast(f.insts.items.len);
                                    try f.insts.append(f.allocator, .{ .id = new_cs, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                                    try f.blocks.items[bid_u].insts.insert(f.allocator, pos, new_cs);
                                    pos += 1;
                                    f.insts.items[iid].a = base_x;
                                    f.insts.items[iid].b = new_cs;
                                    stats.algebraic_simplified += 1;
                                    continue;
                                }
                            }
                        }
                        // Right-associate `"a" + ("b" + x)` -> `"ab" + x`!
                        if (la.op == .const_str and lb.op == .str_concat and lb.a != ir.NONE_VAL and lb.b != ir.NONE_VAL and
                            f.insts.items[lb.a].op == .const_str and f.insts.items[lb.b].ty == .js_string_t)
                        {
                            const mid_c = f.insts.items[lb.a];
                            if (la.imm_i64 >= 0 and mid_c.imm_i64 >= 0 and
                                @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len and
                                @as(usize, @intCast(mid_c.imm_i64)) < mod.strings.items.len)
                            {
                                const sa_p = mod.strings.items[@intCast(la.imm_i64)];
                                const sm_p = mod.strings.items[@intCast(mid_c.imm_i64)];
                                if (sa_p.len + sm_p.len <= MAX_FOLD_STR_LEN) {
                                    const buf = try allocator.alloc(u8, sa_p.len + sm_p.len);
                                    defer allocator.free(buf);
                                    @memcpy(buf[0..sa_p.len], sa_p);
                                    @memcpy(buf[sa_p.len..], sm_p);
                                    const sid = try mod.addString(buf);
                                    const tail_x = lb.b;
                                    const new_cs: ir.ValueId = @intCast(f.insts.items.len);
                                    try f.insts.append(f.allocator, .{ .id = new_cs, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                                    try f.blocks.items[bid_u].insts.insert(f.allocator, pos, new_cs);
                                    pos += 1;
                                    f.insts.items[iid].a = new_cs;
                                    f.insts.items[iid].b = tail_x;
                                    stats.algebraic_simplified += 1;
                                    continue;
                                }
                            }
                        }
                        var num_buf_a: [32]u8 = undefined;
                        var num_buf_b: [32]u8 = undefined;
                        const sa_opt: ?[]const u8 = switch (la.op) {
                            .const_str => if (la.imm_i64 >= 0 and @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len)
                                mod.strings.items[@intCast(la.imm_i64)]
                            else
                                null,
                            .const_i64 => std.fmt.bufPrint(&num_buf_a, "{d}", .{la.imm_i64}) catch null,
                            .const_bool => if (la.imm_i64 != 0) "true" else "false",
                            else => null,
                        };
                        const sb_opt: ?[]const u8 = switch (lb.op) {
                            .const_str => if (lb.imm_i64 >= 0 and @as(usize, @intCast(lb.imm_i64)) < mod.strings.items.len)
                                mod.strings.items[@intCast(lb.imm_i64)]
                            else
                                null,
                            .const_i64 => std.fmt.bufPrint(&num_buf_b, "{d}", .{lb.imm_i64}) catch null,
                            .const_bool => if (lb.imm_i64 != 0) "true" else "false",
                            else => null,
                        };
                        if (sa_opt != null and sb_opt != null) {
                            const sa = sa_opt.?;
                            const sb = sb_opt.?;
                            if (sa.len + sb.len <= MAX_FOLD_STR_LEN) {
                                const buf = try allocator.alloc(u8, sa.len + sb.len);
                                defer allocator.free(buf);
                                @memcpy(buf[0..sa.len], sa);
                                @memcpy(buf[sa.len..], sb);
                                const sid = try mod.addString(buf);
                                inst.op = .const_str;
                                inst.ty = .js_string_t;
                                inst.a = ir.NONE_VAL;
                                inst.b = ir.NONE_VAL;
                                inst.imm_i64 = sid;
                                stats.constants_folded += 1;
                            }
                        }
                    },
                    .str_trim, .str_to_upper, .str_to_lower => {
                        if (inst.a == ir.NONE_VAL) continue;
                        const la = f.insts.items[inst.a];
                        // Idempotent string transforms & opposite case absorption:
                        //   `s.trim().trim() -> s.trim()`, `s.toLowerCase().toUpperCase() -> s.toUpperCase()`!
                        if (la.op == inst.op) {
                            try setRemap(allocator, &remap, orig_n, iid, inst.a);
                            inst.dead = true;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if (((inst.op == .str_to_upper and la.op == .str_to_lower) or (inst.op == .str_to_lower and la.op == .str_to_upper)) and la.a != ir.NONE_VAL) {
                            inst.a = la.a;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if (la.op == .const_str and la.imm_i64 >= 0 and @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len) {
                            const sa = mod.strings.items[@intCast(la.imm_i64)];
                            if (sa.len <= MAX_FOLD_STR_LEN) {
                                const sid: u32 = if (inst.op == .str_trim)
                                    try mod.addString(std.mem.trim(u8, sa, " \t\n\r\x0B\x0C"))
                                else blk: {
                                    const buf = try allocator.alloc(u8, sa.len);
                                    defer allocator.free(buf);
                                    for (sa, 0..) |c, ci| {
                                        buf[ci] = if (inst.op == .str_to_upper) std.ascii.toUpper(c) else std.ascii.toLower(c);
                                    }
                                    break :blk try mod.addString(buf);
                                };
                                inst.op = .const_str;
                                inst.ty = .js_string_t;
                                inst.a = ir.NONE_VAL;
                                inst.imm_i64 = sid;
                                stats.constants_folded += 1;
                            }
                        }
                    },
                    .str_repeat => {
                        if (inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL) continue;
                        const la = f.insts.items[inst.a];
                        const lb = f.insts.items[inst.b];
                        if (lb.op == .const_i64 and lb.imm_i64 == 1 and la.ty == .js_string_t) {
                            try setRemap(allocator, &remap, orig_n, iid, inst.a);
                            inst.dead = true;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if (lb.op == .const_i64 and lb.imm_i64 == 0 and la.ty == .js_string_t) {
                            // `s.repeat(0) === ""` for any string `s`!
                            const sid = try mod.addString("");
                            inst.op = .const_str;
                            inst.ty = .js_string_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.imm_i64 = sid;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if (la.op == .str_repeat and la.a != ir.NONE_VAL and la.b != ir.NONE_VAL and
                            f.insts.items[la.a].ty == .js_string_t and f.insts.items[la.b].op == .const_i64 and
                            lb.op == .const_i64 and f.insts.items[la.b].imm_i64 >= 0 and lb.imm_i64 >= 0 and
                            (lb.imm_i64 > 0 or strRepeatCannotOverflowJsMax(mod, f, la.a, f.insts.items[la.b].imm_i64)))
                        {
                            // Nested `s.repeat(k1).repeat(k2) -> s.repeat(k1 * k2)` (eliminates intermediate alloc!)
                            const prod = std.math.mul(i64, f.insts.items[la.b].imm_i64, lb.imm_i64) catch null;
                            if (prod != null and prod.? <= 1_000_000) {
                                const base_s = la.a;
                                const nk_id: ir.ValueId = @intCast(f.insts.items.len);
                                try f.insts.append(f.allocator, .{ .id = nk_id, .op = .const_i64, .ty = .i64_t, .imm_i64 = prod.? });
                                try f.blocks.items[bid_u].insts.insert(f.allocator, pos, nk_id);
                                pos += 1;
                                f.insts.items[iid].a = base_s;
                                f.insts.items[iid].b = nk_id;
                                stats.algebraic_simplified += 1;
                                continue;
                            }
                        }
                        if (la.op == .const_str and lb.op == .const_i64 and
                            la.imm_i64 >= 0 and @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len)
                        {
                            const sa = mod.strings.items[@intCast(la.imm_i64)];
                            if (lb.imm_i64 < 0) continue; // preserve RangeError on negative repeat counts!
                            if (lb.imm_i64 == 0 or sa.len == 0) {
                                inst.op = .const_str;
                                inst.ty = .js_string_t;
                                inst.a = ir.NONE_VAL;
                                inst.b = ir.NONE_VAL;
                                inst.imm_i64 = try mod.addString("");
                                stats.constants_folded += 1;
                            } else {
                                const cnt: usize = @intCast(lb.imm_i64);
                                const total = std.math.mul(usize, sa.len, cnt) catch continue;
                                if (total <= MAX_FOLD_STR_LEN) {
                                    const buf = try allocator.alloc(u8, total);
                                    defer allocator.free(buf);
                                    var off: usize = 0;
                                    for (0..cnt) |_| {
                                        @memcpy(buf[off .. off + sa.len], sa);
                                        off += sa.len;
                                    }
                                    inst.op = .const_str;
                                    inst.ty = .js_string_t;
                                    inst.a = ir.NONE_VAL;
                                    inst.b = ir.NONE_VAL;
                                    inst.imm_i64 = try mod.addString(buf);
                                    stats.constants_folded += 1;
                                }
                            }
                        }
                    },
                    .str_slice, .str_substring => {
                        if (inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL or inst.c == ir.NONE_VAL) continue;
                        const la = f.insts.items[inst.a];
                        const lb = f.insts.items[inst.b];
                        const lc = f.insts.items[inst.c];
                        // Empty-span slice identity: `s.slice(i, i)` / `s.substring(i, i)` -> `""`!
                        if (la.ty == .js_string_t and inst.b == inst.c) {
                            inst.op = .const_str;
                            inst.ty = .js_string_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.c = ir.NONE_VAL;
                            inst.imm_i64 = try mod.addString("");
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        // Full-string identity slice: `s.slice(0, s.length)` / `s.substring(0, s.length)` -> `s`!
                        if (la.ty == .js_string_t and lb.op == .const_i64 and lb.imm_i64 == 0 and
                            lc.op == .str_len and lc.a == inst.a)
                        {
                            try setRemap(allocator, &remap, orig_n, iid, inst.a);
                            inst.dead = true;
                            stats.algebraic_simplified += 1;
                            continue;
                        }
                        if (la.op == .const_str and lb.op == .const_i64 and lc.op == .const_i64 and
                            la.imm_i64 >= 0 and @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len)
                        {
                            const sa = mod.strings.items[@intCast(la.imm_i64)];
                            const len_i: i64 = @intCast(utf16LenOpt(sa));
                            var a_idx: usize = 0;
                            var b_idx: usize = 0;
                            if (inst.op == .str_substring) {
                                a_idx = @intCast(std.math.clamp(lb.imm_i64, 0, len_i));
                                b_idx = @intCast(std.math.clamp(lc.imm_i64, 0, len_i));
                                if (a_idx > b_idx) std.mem.swap(usize, &a_idx, &b_idx);
                            } else {
                                a_idx = @intCast(std.math.clamp(if (lb.imm_i64 < 0) len_i + lb.imm_i64 else lb.imm_i64, 0, len_i));
                                b_idx = @intCast(std.math.clamp(if (lc.imm_i64 < 0) len_i + lc.imm_i64 else lc.imm_i64, 0, len_i));
                            }
                            const b_start = utf16ToByteOffOpt(sa, a_idx);
                            const b_end = utf16ToByteOffOpt(sa, b_idx);
                            const piece = if (b_end > b_start) sa[b_start..b_end] else "";
                            inst.op = .const_str;
                            inst.ty = .js_string_t;
                            inst.a = ir.NONE_VAL;
                            inst.b = ir.NONE_VAL;
                            inst.c = ir.NONE_VAL;
                            inst.imm_i64 = try mod.addString(piece);
                            stats.constants_folded += 1;
                        }
                    },
                    .i64_to_str => {
                        if (inst.a == ir.NONE_VAL) continue;
                        const la = f.insts.items[inst.a];
                        if (la.op == .const_i64) {
                            var buf: [32]u8 = undefined;
                            const txt = std.fmt.bufPrint(&buf, "{d}", .{la.imm_i64}) catch continue;
                            inst.op = .const_str;
                            inst.ty = .js_string_t;
                            inst.a = ir.NONE_VAL;
                            inst.imm_i64 = try mod.addString(txt);
                            stats.constants_folded += 1;
                        }
                    },
                    .f64_to_str => {
                        if (inst.a == ir.NONE_VAL) continue;
                        const la = f.insts.items[inst.a];
                        if (la.op == .const_f64) {
                            const fv = la.imm_f64;
                            var buf: [32]u8 = undefined;
                            const txt: ?[]const u8 = if (std.math.isNan(fv))
                                "NaN"
                            else if (std.math.isPositiveInf(fv))
                                "Infinity"
                            else if (std.math.isNegativeInf(fv))
                                "-Infinity"
                            else if (fv == 0.0)
                                "0"
                            else if (@trunc(fv) == fv and fv >= -9007199254740992.0 and fv <= 9007199254740992.0)
                                (std.fmt.bufPrint(&buf, "{d}", .{@as(i64, @intFromFloat(fv))}) catch null)
                            else
                                null;
                            if (txt) |t| {
                                inst.op = .const_str;
                                inst.ty = .js_string_t;
                                inst.a = ir.NONE_VAL;
                                inst.imm_i64 = try mod.addString(t);
                                stats.constants_folded += 1;
                            }
                        }
                    },
                    .bool_to_str => {
                        if (inst.a == ir.NONE_VAL) continue;
                        const la = f.insts.items[inst.a];
                        if (la.op == .const_bool or la.op == .const_i64) {
                            inst.op = .const_str;
                            inst.ty = .js_string_t;
                            inst.a = ir.NONE_VAL;
                            inst.imm_i64 = try mod.addString(if (la.imm_i64 != 0) "true" else "false");
                            stats.constants_folded += 1;
                        }
                    },
                    .str_to_f64 => {
                        if (inst.a == ir.NONE_VAL) continue;
                        const la = f.insts.items[inst.a];
                        if (la.op == .const_str and la.imm_i64 >= 0 and @as(usize, @intCast(la.imm_i64)) < mod.strings.items.len) {
                            const raw = std.mem.trim(u8, mod.strings.items[@intCast(la.imm_i64)], " \t\n\r\x0B\x0C");
                            const parsed: ?f64 = if (raw.len == 0)
                                0.0
                            else if (std.mem.eql(u8, raw, "Infinity") or std.mem.eql(u8, raw, "+Infinity"))
                                std.math.inf(f64)
                            else if (std.mem.eql(u8, raw, "-Infinity"))
                                -std.math.inf(f64)
                            else
                                std.fmt.parseFloat(f64, raw) catch null;
                            if (parsed) |fv| {
                                inst.op = .const_f64;
                                inst.ty = .f64_t;
                                inst.a = ir.NONE_VAL;
                                inst.imm_f64 = fv;
                                stats.constants_folded += 1;
                            }
                        }
                    },
                    else => {},
                }
            }
        }
        if (remap) |r| applyValueRemap(f, r);
        try removeUnusedSafeRepeats(allocator, mod, f, stats);
    }
}

fn stripDeadFunctions(allocator: std.mem.Allocator, mod: *ir.ModuleIr, stats: *OptStats) !void {
    const nf = mod.functions.items.len;
    if (nf <= 1) return;

    // Only strip when a root `main` function is present (unit tests with standalone functions stay intact).
    var has_main = false;
    for (mod.functions.items) |*f| {
        if (std.mem.eql(u8, f.name, "main")) {
            has_main = true;
            break;
        }
    }
    if (!has_main) return;

    var name_to_idx = std.StringHashMap(usize).init(allocator);
    defer name_to_idx.deinit();
    for (mod.functions.items, 0..) |*f, idx| try name_to_idx.put(f.name, idx);

    const live = try allocator.alloc(bool, nf);
    defer allocator.free(live);
    @memset(live, false);

    var queue: std.ArrayListUnmanaged(usize) = .empty;
    defer queue.deinit(allocator);

    for (mod.functions.items, 0..) |*f, idx| {
        if (std.mem.eql(u8, f.name, "main") or std.mem.startsWith(u8, f.name, "__mod_init_")) {
            live[idx] = true;
            try queue.append(allocator, idx);
        }
    }

    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const f = &mod.functions.items[queue.items[qi]];
        for (f.insts.items) |ins| {
            if (ins.dead) continue;
            if (ins.symbol) |sym| {
                if (name_to_idx.get(sym)) |target_idx| {
                    if (!live[target_idx]) {
                        live[target_idx] = true;
                        try queue.append(allocator, target_idx);
                    }
                }
            }
        }
    }

    var write_idx: usize = 0;
    for (mod.functions.items, 0..) |*f, idx| {
        if (live[idx]) {
            if (write_idx != idx) mod.functions.items[write_idx] = f.*;
            write_idx += 1;
        } else {
            f.deinit();
            stats.dead_funcs_stripped += 1;
        }
    }
    mod.functions.items.len = write_idx;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "SSA optimizer eliminates box/unbox pairs, folds constants, stack-promotes & SROA-forwards non-escaping objects, and DCEs (#1086)" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "sroa_demo", .i64_t);
    defer f.deinit();

    const bb0 = try f.addBlock();
    const c10 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const c32 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 32 });
    const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = c10, .b = c32 });
    const boxed = try f.emit(bb0, .{ .id = 0, .op = .box_i64, .ty = .nanbox_t, .a = sum });
    const unboxed = try f.emit(bb0, .{ .id = 0, .op = .unbox_i64, .ty = .i64_t, .a = boxed });
    const obj = try f.emit(bb0, .{ .id = 0, .op = .alloc_aot_obj, .ty = .aot_obj_t, .shape_id = 1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .shape_guard, .ty = .void_t, .a = obj, .shape_id = 1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .shape_guard, .ty = .void_t, .a = obj, .shape_id = 1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = obj, .b = unboxed, .slot_index = 0 });
    const loaded = try f.emit(bb0, .{ .id = 0, .op = .load_field, .ty = .i64_t, .a = obj, .slot_index = 0 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = loaded });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);

    try testing.expectEqual(@as(usize, 1), stats.boxes_eliminated);
    try testing.expectEqual(@as(usize, 1), stats.constants_folded);
    try testing.expectEqual(@as(usize, 1), stats.allocs_stack_promoted);
    try testing.expectEqual(@as(usize, 1), stats.loads_forwarded);
    try testing.expectEqual(@as(usize, 1), stats.allocs_eliminated);
    try testing.expectEqual(@as(usize, 1), stats.guards_eliminated);
    try testing.expect(stats.dead_insts_removed >= 1);
    const ret_inst = f.insts.items[f.blocks.items[0].insts.items[f.blocks.items[0].insts.items.len - 1]];
    try testing.expectEqual(@as(i64, 42), f.insts.items[ret_inst.a].imm_i64);
}

test "SSA optimizer inlines Vec2 ctor + method, SROA-eliminates object, folds to constant 25, and loopifies fib recursion" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // Helper: sq(x) = x * x
    var sq = try ir.FunctionIr.init(testing.allocator, "sq", .i64_t);
    try sq.param_types.append(testing.allocator, .i64_t);
    const sq0 = try sq.addBlock();
    const xp = try sq.emit(sq0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const mul = try sq.emit(sq0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = xp, .b = xp });
    _ = try sq.emit(sq0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = mul });
    try mod.functions.append(testing.allocator, sq);

    // Recursive fib(n)
    var fib = try ir.FunctionIr.init(testing.allocator, "fib", .i64_t);
    try fib.param_types.append(testing.allocator, .i64_t);
    const fb0 = try fib.addBlock();
    const fb1 = try fib.addBlock();
    const fb2 = try fib.addBlock();
    const np = try fib.emit(fb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const c2 = try fib.emit(fb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
    const lt = try fib.emit(fb0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = np, .b = c2 });
    _ = try fib.emit(fb0, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = lt, .target_block = fb1, .else_block = fb2 });
    _ = try fib.emit(fb1, .{ .id = 0, .op = .ret, .ty = .void_t, .a = np });
    const c1 = try fib.emit(fb2, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const nm1 = try fib.emit(fb2, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = np, .b = c1 });
    const a1 = try fib.emitCallArgs(&.{nm1});
    const r1 = try fib.emit(fb2, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try fib.internSymbol("fib"), .args_start = a1.start, .args_len = a1.len });
    const c2b = try fib.emit(fb2, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
    const nm2 = try fib.emit(fb2, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = np, .b = c2b });
    const a2 = try fib.emitCallArgs(&.{nm2});
    const r2 = try fib.emit(fb2, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try fib.internSymbol("fib"), .args_start = a2.start, .args_len = a2.len });
    const fsum = try fib.emit(fb2, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = r1, .b = r2 });
    _ = try fib.emit(fb2, .{ .id = 0, .op = .ret, .ty = .void_t, .a = fsum });
    try mod.functions.append(testing.allocator, fib);

    // main: sq(3) + sq(4) + fib(10)
    var main_f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
    const m0 = try main_f.addBlock();
    const k3 = try main_f.emit(m0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const k4 = try main_f.emit(m0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
    const ma1 = try main_f.emitCallArgs(&.{k3});
    const sq3 = try main_f.emit(m0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try main_f.internSymbol("sq"), .args_start = ma1.start, .args_len = ma1.len });
    const ma2 = try main_f.emitCallArgs(&.{k4});
    const sq4 = try main_f.emit(m0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try main_f.internSymbol("sq"), .args_start = ma2.start, .args_len = ma2.len });
    const s25 = try main_f.emit(m0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sq3, .b = sq4 });
    const k10 = try main_f.emit(m0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const ma3 = try main_f.emitCallArgs(&.{k10});
    const f10 = try main_f.emit(m0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try main_f.internSymbol("fib"), .args_start = ma3.start, .args_len = ma3.len });
    const tot = try main_f.emit(m0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s25, .b = f10 });
    _ = try main_f.emit(m0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, main_f);

    const stats = try optimizeModule(testing.allocator, &mod, .O2);
    try testing.expectEqual(@as(usize, 2), stats.inlined_calls);
    try testing.expectEqual(@as(usize, 1), stats.tail_loops_created);
    try testing.expectEqual(@as(usize, 1), stats.dead_funcs_stripped); // `sq` fully inlined & stripped!
    try mod.verify();
}

test "SSA optimizer merges linear blocks, folds negated comparisons, eliminates write-only locals, and loopifies multiplicative fact(n)" {
    const testing = std.testing;

    // 1. Linear block merging + negated comparison + write-only local elimination + algebraic identities
    var f = try ir.FunctionIr.init(testing.allocator, "alg_cfg", .i64_t);
    defer f.deinit();
    try f.param_types.append(testing.allocator, .i64_t);
    const b0 = try f.addBlock();
    const b1 = try f.addBlock();
    const p0 = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const dead_slot = try f.emit(b0, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
    _ = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = dead_slot, .b = p0 });
    const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const mod1 = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = p0, .b = k1 });
    _ = try f.emit(b0, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = b1 });
    const k10 = try f.emit(b1, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const lt = try f.emit(b1, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = p0, .b = k10 });
    const k0 = try f.emit(b1, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const not_lt = try f.emit(b1, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = lt, .b = k0 });
    const sum = try f.emit(b1, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = mod1, .b = not_lt });
    _ = try f.emit(b1, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    // b1 merged into b0 -> only 1 live block!
    try testing.expect(f.blocks.items[b1].is_dead);
    // dead_slot + its store removed!
    try testing.expect(f.insts.items[dead_slot].dead);
    // !(p0 < 10) folded to cmp_ge(p0, 10)!
    try testing.expectEqual(ir.Opcode.cmp_ge, f.insts.items[not_lt].op);

    // 2. Multiplicative recursion loopification: fact(n) = n <= 1 ? 1 : n * fact(n - 1)
    var fact = try ir.FunctionIr.init(testing.allocator, "fact", .i64_t);
    defer fact.deinit();
    try fact.param_types.append(testing.allocator, .i64_t);
    const fb0 = try fact.addBlock();
    const fb1 = try fact.addBlock();
    const fb2 = try fact.addBlock();
    const np = try fact.emit(fb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const c1 = try fact.emit(fb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const le = try fact.emit(fb0, .{ .id = 0, .op = .cmp_le, .ty = .bool_t, .a = np, .b = c1 });
    _ = try fact.emit(fb0, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = le, .target_block = fb1, .else_block = fb2 });
    const c1_ret = try fact.emit(fb1, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    _ = try fact.emit(fb1, .{ .id = 0, .op = .ret, .ty = .void_t, .a = c1_ret });
    const nm1 = try fact.emit(fb2, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = np, .b = c1 });
    const fargs = try fact.emitCallArgs(&.{nm1});
    const rec = try fact.emit(fb2, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try fact.internSymbol("fact"), .args_start = fargs.start, .args_len = fargs.len });
    const prod = try fact.emit(fb2, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = np, .b = rec });
    _ = try fact.emit(fb2, .{ .id = 0, .op = .ret, .ty = .void_t, .a = prod });

    var fstats = OptStats{};
    try optimizeFunction(testing.allocator, &fact, .O2, &fstats);
    try ir.verifyFunction(&fact);
    try testing.expectEqual(@as(usize, 1), fstats.tail_loops_created);
    // Zero remaining live recursive call_static instructions!
    for (fact.insts.items) |ins| {
        if (!ins.dead) try testing.expect(ins.op != .call_static);
    }
}

test "SSA optimizer folds reassociated constants, lowers select min/max, hoists load_field/str_len via LICM, and proves counted-loop BCE" {
    const testing = std.testing;

    // 1. Constant reassociation + select min/max peepholes
    {
        var f = try ir.FunctionIr.init(testing.allocator, "reassoc_minmax", .i64_t);
        defer f.deinit();
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
        const b0 = try f.addBlock();
        const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const k10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
        const k25 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 25 });
        const xp10 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = k10 });
        const xp35 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = xp10, .b = k25 });
        const lt = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = xp35, .b = y });
        const mn = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt, .b = xp35, .c = y });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = mn });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        try testing.expect(stats.algebraic_simplified >= 2);
        // xp35 should be add_i64(x, const_i64(35))
        try testing.expectEqual(ir.Opcode.add_i64, f.insts.items[xp35].op);
        try testing.expectEqual(x, f.insts.items[xp35].a);
        try testing.expectEqual(@as(i64, 35), f.insts.items[f.insts.items[xp35].b].imm_i64);
        // select(xp35 < y, xp35, y) should become math_min(xp35, y)
        try testing.expectEqual(ir.Opcode.math_min, f.insts.items[mn].op);
    }

    // 2. LICM load_field/str_len + Counted-loop BCE on in-place array transform `arr[i] = arr[i] + obj.bias + s.length`
    {
        var f = try ir.FunctionIr.init(testing.allocator, "scale_inplace", .i64_t);
        defer f.deinit();
        try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .aot_obj_t, .js_string_t });
        const pre = try f.addBlock();
        const body = try f.addBlock();
        const exit = try f.addBlock();

        const arr = try f.emit(pre, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
        const obj = try f.emit(pre, .{ .id = 0, .op = .param, .ty = .aot_obj_t, .imm_i64 = 1 });
        const str = try f.emit(pre, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 2 });
        const i_slot = try f.emit(pre, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const k0 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        _ = try f.emit(pre, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = k0 });
        const len0 = try f.emit(pre, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = arr });
        const guard = try f.emit(pre, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = k0, .b = len0 });
        _ = try f.emit(pre, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = guard, .target_block = body, .else_block = exit });

        // Body: bias = obj.f0; slen = str.len; arr[i] = arr[i] + bias + slen; i = i + 1; if (i < len0) goto body
        const i_cur = try f.emit(body, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
        const bias = try f.emit(body, .{ .id = 0, .op = .load_field, .ty = .i64_t, .a = obj, .slot_index = 0 });
        const slen = try f.emit(body, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = str });
        const elem = try f.emit(body, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = i_cur });
        const s1 = try f.emit(body, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = elem, .b = bias });
        const s2 = try f.emit(body, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = slen });
        const st = try f.emit(body, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = i_cur, .c = s2 });
        const k1 = try f.emit(body, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const i_next = try f.emit(body, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = i_cur, .b = k1 });
        _ = try f.emit(body, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = i_next });
        const cond = try f.emit(body, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = i_next, .b = len0 });
        _ = try f.emit(body, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = cond, .target_block = body, .else_block = exit });

        _ = try f.emit(exit, .{ .id = 0, .op = .ret, .ty = .void_t, .a = len0 });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        // LICM must hoist bias (`load_field`) and slen (`str_len`) out of `body` into `pre`!
        try testing.expect(stats.licm_hoisted >= 2);
        // BCE must prove both `get_packed_elem` and `set_packed_elem` safe!
        try testing.expectEqual(@as(usize, 2), stats.bounds_checks_eliminated);
        try testing.expectEqual(@as(u32, 1), f.insts.items[elem].shape_id);
        try testing.expectEqual(@as(u32, 1), f.insts.items[st].shape_id);
    }
}

test "SSA optimizer hoists out of a second loop what depends on the first loop's guarded hoist" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "two_loops", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .aot_obj_t, .i64_t, .bool_t });
    const pre = try f.addBlock();
    const first = try f.addBlock();
    const second = try f.addBlock();
    const exit = try f.addBlock();

    const obj = try f.emit(pre, .{ .id = 0, .op = .param, .ty = .aot_obj_t, .imm_i64 = 0 });
    const n = try f.emit(pre, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const guard = try f.emit(pre, .{ .id = 0, .op = .param, .ty = .bool_t, .imm_i64 = 2 });
    _ = try f.emit(pre, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = guard, .target_block = first, .else_block = exit });
    // The load may only run once the guard passed, so its edge is split.
    const bias = try f.emit(first, .{ .id = 0, .op = .load_field, .ty = .i64_t, .a = obj, .slot_index = 0 });
    const again = try f.emit(first, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = bias, .b = n });
    _ = try f.emit(first, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = again, .target_block = first, .else_block = second });
    const sum = try f.emit(second, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = bias, .b = n });
    const more = try f.emit(second, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = sum, .b = n });
    _ = try f.emit(second, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = second, .else_block = exit });
    _ = try f.emit(exit, .{ .id = 0, .op = .ret, .ty = .void_t, .a = n });

    var stats = OptStats{};
    try hoistLoopInvariants(testing.allocator, &f, &stats);
    try ir.verifyFunction(&f);
    try testing.expect(std.mem.indexOfScalar(ir.InstId, f.blocks.items[first].insts.items, bias) == null);
    try testing.expect(std.mem.indexOfScalar(ir.InstId, f.blocks.items[pre].insts.items, bias) == null);
    try testing.expect(std.mem.indexOfScalar(ir.InstId, f.blocks.items[second].insts.items, sum) == null);
}

test "SSA optimizer folds constant strings, Math.fround/cbrt, select constants, and negation arithmetic" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "str_math_fold", .i64_t);
    const b0 = try f.addBlock();
    const s_raw = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("  hi ") });
    const s_trim = try f.emit(b0, .{ .id = 0, .op = .str_trim, .ty = .js_string_t, .a = s_raw });
    const s_up = try f.emit(b0, .{ .id = 0, .op = .str_to_upper, .ty = .js_string_t, .a = s_trim });
    const s_bang = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("!") });
    const s_cat = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = s_up, .b = s_bang });
    const s_len = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = s_cat });
    const f27 = try f.emit(b0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 27.0 });
    const cb = try f.emit(b0, .{ .id = 0, .op = .math_cbrt, .ty = .f64_t, .a = f27 });
    const cbi = try f.emit(b0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = cb });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s_len, .b = cbi });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);

    const stats = try optimizeModule(testing.allocator, &mod, .O2);
    try mod.verify();
    // `"  hi ".trim().toUpperCase() + "!"` -> `"HI!"` (len 3) + cbrt(27) (3) = constant 6!
    try testing.expect(stats.constants_folded >= 6);
    const out_f = &mod.functions.items[0];
    const ret_i = out_f.insts.items[out_f.blocks.items[0].insts.items[out_f.blocks.items[0].insts.items.len - 1]];
    try testing.expectEqual(@as(i64, 6), out_f.insts.items[ret_i.a].imm_i64);
}

test "SSA optimizer simplifies negated comparisons/selects, folds str_to_f64, and hoists invariant load_local" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // 1. De Morgan `!(a < b)` -> `a >= b` + `str_to_f64("12.5")` -> `12.5`
    {
        var f = try ir.FunctionIr.init(testing.allocator, "neg_cmp_and_str_f64", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
        const b0 = try f.addBlock();
        const a = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const b = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const lt = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = a, .b = b });
        const z = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const not_lt = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = lt, .b = z });
        const k10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
        const k20 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 20 });
        const sel = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = not_lt, .b = k10, .c = k20 });
        const sf = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString(" 12.5 ") });
        const fv = try f.emit(b0, .{ .id = 0, .op = .str_to_f64, .ty = .f64_t, .a = sf });
        const fi = try f.emit(b0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = fv });
        const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sel, .b = fi });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
        try mod.functions.append(testing.allocator, f);

        const stats = try optimizeModule(testing.allocator, &mod, .O2);
        try mod.verify();
        const out_f = &mod.functions.items[0];
        // `not_lt` folded via select-swap (or De Morgan), `str_to_f64(" 12.5 ")` folded to 12,
        // and `select(cond, 20, 10) + 12` distributed into `select(cond, 32, 22)`!
        try testing.expect(stats.constants_folded >= 2);
        var saw_const_32 = false;
        var saw_const_22 = false;
        for (out_f.insts.items) |ins| {
            try testing.expect(ins.op != .str_to_f64);
            try testing.expect(ins.op != .cmp_eq);
            if (ins.op == .const_i64 and ins.imm_i64 == 32) saw_const_32 = true;
            if (ins.op == .const_i64 and ins.imm_i64 == 22) saw_const_22 = true;
        }
        try testing.expect(saw_const_32 and saw_const_22);
        // Dead `" 12.5 "` string was GC'd after folding!
        try testing.expectEqual(@as(usize, 0), mod.strings.items.len);
        try testing.expectEqual(@as(usize, 1), stats.strings_gc_freed);
    }

    // 2. LICM hoists loop-invariant `load_local` out of self-loop!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "licm_local", .i64_t);
        defer f.deinit();
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
        const b0 = try f.addBlock();
        const pre = try f.addBlock();
        const body = try f.addBlock();
        const exit = try f.addBlock();

        const n_p = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const k_p = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const factor = try f.emit(b0, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const acc = try f.emit(b0, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const idx = try f.emit(b0, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const z = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        _ = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = factor, .b = k_p });
        _ = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc, .b = z });
        _ = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx, .b = z });
        const c_pos = try f.emit(b0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = n_p, .b = z });
        _ = try f.emit(b0, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = c_pos, .target_block = pre, .else_block = exit });

        // Second store to `factor` in `pre` prevents entry single-store mem2reg, testing LICM `load_local` hoisting!
        const k2 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
        const f2 = try f.emit(pre, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = k_p, .b = k2 });
        _ = try f.emit(pre, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = factor, .b = f2 });
        _ = try f.emit(pre, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = body });

        const lf = try f.emit(body, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = factor });
        const la = try f.emit(body, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = acc });
        const na = try f.emit(body, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = la, .b = lf });
        _ = try f.emit(body, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc, .b = na });
        const li = try f.emit(body, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = idx });
        const k1 = try f.emit(body, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const ni = try f.emit(body, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = li, .b = k1 });
        _ = try f.emit(body, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx, .b = ni });
        const more = try f.emit(body, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = n_p });
        _ = try f.emit(body, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = body, .else_block = exit });

        const res = try f.emit(exit, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = acc });
        _ = try f.emit(exit, .{ .id = 0, .op = .ret, .ty = .void_t, .a = res });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        try testing.expect(stats.licm_hoisted >= 1);
        // `lf` must no longer reside in `body`!
        var still_in_body = false;
        for (f.blocks.items[body].insts.items) |biid| {
            if (biid == lf and !f.insts.items[biid].dead) still_in_body = true;
        }
        try testing.expect(!still_in_body);
    }

    // 5. Soundness regressions:
    //   (a) Escape analysis MUST mark `set_packed_elem`'s stored value `inst.c` (not index `inst.b`) as escaping!
    //   (b) Try/catch local DSE MUST NOT delete a store preceding a throwing call with `catch_block != null`!
    //   (c) Negative `str_repeat` MUST NOT fold to `""` (preserves RangeError)!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "escapeElemVal", .void_t);
        defer f.deinit();
        try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .i64_t });
        const b0 = try f.addBlock();
        const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
        const idx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const obj = try f.emit(b0, .{ .id = 0, .op = .alloc_aot_obj, .ty = .aot_obj_t, .imm_i64 = 2 });
        _ = try f.emit(b0, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = idx, .c = obj });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        // `obj` escaped into `arr[idx]`, so it MUST remain heap `.alloc_aot_obj` (never `.alloc_stack_obj`)!
        try testing.expectEqual(ir.Opcode.alloc_aot_obj, f.insts.items[obj].op);
    }
    {
        var f = try ir.FunctionIr.init(testing.allocator, "tryCatchDse", .i64_t);
        defer f.deinit();
        const b0 = try f.addBlock();
        const b_catch = try f.addBlock();
        f.blocks.items[b_catch].is_catch_pad = true;
        const slot = try f.emit(b0, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const c1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 11 });
        const st1 = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = c1 });
        _ = try f.emit(b0, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try f.internSymbol("mayThrow"), .catch_block = b_catch });
        const c2 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 22 });
        _ = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = c2 });
        const r_ok = try f.emit(b0, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = slot });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = r_ok });

        _ = try f.emit(b_catch, .{ .id = 0, .op = .catch_exc, .ty = .i64_t });
        const r_err = try f.emit(b_catch, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = slot });
        _ = try f.emit(b_catch, .{ .id = 0, .op = .ret, .ty = .void_t, .a = r_err });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        // `st1` MUST remain live because `b_catch` reads `slot` if `mayThrow` throws!
        try testing.expect(!f.insts.items[st1].dead);
    }
}

test "SSA optimizer reduces non-negative div/mod pow2 to shift/mask and folds diff-zero/abs-neg/div-neg1" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "nonneg_and_identities", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .i64_t, .f64_t });
    const b0 = try f.addBlock();
    const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const fx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 2 });

    const len = try f.emit(b0, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = arr });
    const k8 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
    const d8 = try f.emit(b0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = len, .b = k8 }); // -> ushr(len, 3)
    const m8 = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = len, .b = k8 }); // -> bit_and(len, 7)

    const diff = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = x, .b = len });
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const eq0 = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = diff, .b = k0 }); // -> cmp_eq(x, len)
    const ge0 = try f.emit(b0, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = len, .b = k0 }); // -> const_bool(1)

    const km1f = try f.emit(b0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = -1.0 });
    const divn1 = try f.emit(b0, .{ .id = 0, .op = .div_f64, .ty = .f64_t, .a = fx, .b = km1f }); // -> neg_f64(fx)
    const abs_neg = try f.emit(b0, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = divn1 }); // -> math_abs(fx)
    const fi = try f.emit(b0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = abs_neg });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = d8, .b = m8 });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = eq0 });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = ge0 });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = fi });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = s4 });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expectEqual(ir.Opcode.ushr, f.insts.items[d8].op);
    try testing.expectEqual(ir.Opcode.bit_and, f.insts.items[m8].op);
    try testing.expectEqual(x, f.insts.items[eq0].a);
    try testing.expectEqual(len, f.insts.items[eq0].b);
    try testing.expectEqual(ir.Opcode.const_bool, f.insts.items[ge0].op);
    try testing.expectEqual(@as(i64, 1), f.insts.items[ge0].imm_i64);
    try testing.expectEqual(fx, f.insts.items[abs_neg].a);
}

test "SSA optimizer dominator-tree GVN, field/elem CSE & forwarding, multi-block LICM, and wider BCE" {
    const testing = std.testing;

    // 1. Dominator-tree GVN + shape_guard + get_packed_elem CSE (`arr[i] * arr[i] + arr[i]` -> 1 load!) + store_field forwarding
    {
        var f = try ir.FunctionIr.init(testing.allocator, "gvn_cse_fwd", .i64_t);
        defer f.deinit();
        try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .aot_obj_t, .i64_t, .bool_t });
        const b0 = try f.addBlock();
        const b_then = try f.addBlock();
        const b_else = try f.addBlock();

        const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
        const obj = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .aot_obj_t, .imm_i64 = 1 });
        const idx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 2 });
        const cond = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .bool_t, .imm_i64 = 3 });
        _ = try f.emit(b0, .{ .id = 0, .op = .shape_guard, .ty = .void_t, .a = obj, .shape_id = 7 });
        _ = try f.emit(b0, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = obj, .b = idx, .slot_index = 2 });
        const e1 = try f.emit(b0, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = idx });
        const e2 = try f.emit(b0, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = idx });
        const e3 = try f.emit(b0, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = idx });
        const prod = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = e1, .b = e2 });
        const sum0 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = prod, .b = e3 });
        _ = try f.emit(b0, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = cond, .target_block = b_then, .else_block = b_else });

        // Dominated child `b_then`: redundant shape_guard, redundant load_field (forwarded from store_field!), redundant mul_i64!
        const dup_guard = try f.emit(b_then, .{ .id = 0, .op = .shape_guard, .ty = .void_t, .a = obj, .shape_id = 7 });
        const fwd_fld = try f.emit(b_then, .{ .id = 0, .op = .load_field, .ty = .i64_t, .a = obj, .slot_index = 2 });
        const dup_prod = try f.emit(b_then, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = e1, .b = e1 });
        const t_res = try f.emit(b_then, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = fwd_fld, .b = dup_prod });
        _ = try f.emit(b_then, .{ .id = 0, .op = .ret, .ty = .void_t, .a = t_res });

        _ = try f.emit(b_else, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum0 });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        try testing.expect(f.insts.items[e2].dead);
        try testing.expect(f.insts.items[e3].dead);
        try testing.expect(f.insts.items[dup_guard].dead);
        try testing.expect(f.insts.items[fwd_fld].dead);
        try testing.expect(f.insts.items[dup_prod].dead);
        try testing.expect(stats.cse_eliminated >= 3);
        try testing.expectEqual(@as(usize, 1), stats.loads_forwarded);
        try testing.expectEqual(@as(usize, 1), stats.guards_eliminated);
    }

    // 2. Multi-block natural loop LICM + BCE (`i < arr.length - 1` proving BOTH `arr[i]` and `arr[i + 1]` inside `if/else`!)
    {
        var f = try ir.FunctionIr.init(testing.allocator, "multiblock_licm_bce", .i64_t);
        defer f.deinit();
        try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .i64_t });
        const pre = try f.addBlock();
        const hdr = try f.addBlock();
        const then_b = try f.addBlock();
        const latch = try f.addBlock();
        const exit = try f.addBlock();

        const arr = try f.emit(pre, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
        const factor = try f.emit(pre, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const i_slot = try f.emit(pre, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const acc_slot = try f.emit(pre, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const k0 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const k1 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const k7 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
        _ = try f.emit(pre, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = k0 });
        _ = try f.emit(pre, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc_slot, .b = k0 });
        const len0 = try f.emit(pre, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = arr });
        const limit = try f.emit(pre, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = len0, .b = k1 });
        const g0 = try f.emit(pre, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = k0, .b = limit });
        _ = try f.emit(pre, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g0, .target_block = hdr, .else_block = exit });

        // hdr: inv = factor * 7 (loop-invariant!), v0 = arr[i], if (v0 > 0) goto then_b else latch
        const inv = try f.emit(hdr, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = factor, .b = k7 });
        const ic0 = try f.emit(hdr, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
        const elem0 = try f.emit(hdr, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = ic0 });
        const pos_c = try f.emit(hdr, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = elem0, .b = k0 });
        _ = try f.emit(hdr, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = pos_c, .target_block = then_b, .else_block = latch });

        // then_b: elem1 = arr[i + 1]; acc += elem0 + elem1 + inv; br latch
        const ic1 = try f.emit(then_b, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
        const ip1 = try f.emit(then_b, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ic1, .b = k1 });
        const elem1 = try f.emit(then_b, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = ip1 });
        const a_cur = try f.emit(then_b, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = acc_slot });
        const s1 = try f.emit(then_b, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = elem0, .b = elem1 });
        const s2 = try f.emit(then_b, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = inv });
        const a_nxt = try f.emit(then_b, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a_cur, .b = s2 });
        _ = try f.emit(then_b, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc_slot, .b = a_nxt });
        _ = try f.emit(then_b, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = latch });

        // latch: i = i + 1; if (i < limit) goto hdr else exit
        const ic2 = try f.emit(latch, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
        const i_nxt = try f.emit(latch, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ic2, .b = k1 });
        _ = try f.emit(latch, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = i_nxt });
        const lcmp = try f.emit(latch, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = i_nxt, .b = limit });
        _ = try f.emit(latch, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = lcmp, .target_block = hdr, .else_block = exit });

        const out_a = try f.emit(exit, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = acc_slot });
        _ = try f.emit(exit, .{ .id = 0, .op = .ret, .ty = .void_t, .a = out_a });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        // LICM must hoist `inv = factor * 7` out of the multi-block loop!
        try testing.expect(stats.licm_hoisted >= 1);
        // BCE must prove BOTH `arr[i]` AND `arr[i + 1]` in the multi-block loop!
        try testing.expectEqual(@as(usize, 2), stats.bounds_checks_eliminated);
        try testing.expectEqual(@as(u32, 1), f.insts.items[elem0].shape_id);
        try testing.expectEqual(@as(u32, 1), f.insts.items[elem1].shape_id);
    }

    // 3. Descending loop BCE (`for (let i = arr.length - 1; i >= 0; i--)`)
    {
        var f = try ir.FunctionIr.init(testing.allocator, "desc_bce", .i64_t);
        defer f.deinit();
        try f.param_types.append(testing.allocator, .js_array_t);
        const pre = try f.addBlock();
        const body = try f.addBlock();
        const exit = try f.addBlock();

        const arr = try f.emit(pre, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
        const i_slot = try f.emit(pre, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const sum_slot = try f.emit(pre, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const k0 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const k1 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const len0 = try f.emit(pre, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = arr });
        const init_i = try f.emit(pre, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = len0, .b = k1 });
        _ = try f.emit(pre, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = init_i });
        _ = try f.emit(pre, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = sum_slot, .b = k0 });
        const g0 = try f.emit(pre, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = init_i, .b = k0 });
        _ = try f.emit(pre, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g0, .target_block = body, .else_block = exit });

        const ic = try f.emit(body, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
        const elem = try f.emit(body, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = ic });
        const sc = try f.emit(body, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = sum_slot });
        const sn = try f.emit(body, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sc, .b = elem });
        _ = try f.emit(body, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = sum_slot, .b = sn });
        const i_dec = try f.emit(body, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = ic, .b = k1 });
        _ = try f.emit(body, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = i_dec });
        const lcmp = try f.emit(body, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = i_dec, .b = k0 });
        _ = try f.emit(body, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = lcmp, .target_block = body, .else_block = exit });

        const ret_s = try f.emit(exit, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = sum_slot });
        _ = try f.emit(exit, .{ .id = 0, .op = .ret, .ty = .void_t, .a = ret_s });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        try testing.expectEqual(@as(usize, 1), stats.bounds_checks_eliminated);
        try testing.expectEqual(@as(u32, 1), f.insts.items[elem].shape_id);
    }
}

test "SSA optimizer devirtualizes closures, triangle if-converts max, applies VRP, folds string peepholes, and unrolls/unswitches loops" {
    const testing = std.testing;

    // 1. Closure devirtualization -> inlining -> constant folding!
    {
        var mod = ir.ModuleIr.init(testing.allocator);
        defer mod.deinit();

        var inc = try ir.FunctionIr.init(testing.allocator, "inc_cb", .i64_t);
        try inc.param_types.append(testing.allocator, .i64_t);
        const ib0 = try inc.addBlock();
        const xp = try inc.emit(ib0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const k1 = try inc.emit(ib0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const add1 = try inc.emit(ib0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = xp, .b = k1 });
        _ = try inc.emit(ib0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = add1 });
        try mod.functions.append(testing.allocator, inc);

        var main_f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const mb0 = try main_f.addBlock();
        const clo = try main_f.emit(mb0, .{ .id = 0, .op = .alloc_closure, .ty = .js_closure_t, .symbol = try main_f.internSymbol("inc_cb") });
        const k41 = try main_f.emit(mb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 41 });
        const cargs = try main_f.emitCallArgs(&.{k41});
        const res = try main_f.emit(mb0, .{ .id = 0, .op = .call_closure, .ty = .i64_t, .a = clo, .args_start = cargs.start, .args_len = cargs.len });
        _ = try main_f.emit(mb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = res });
        try mod.functions.append(testing.allocator, main_f);

        const stats = try optimizeModule(testing.allocator, &mod, .O2);
        try mod.verify();
        try testing.expectEqual(@as(usize, 1), stats.closures_devirtualized);
        try testing.expectEqual(@as(usize, 1), stats.inlined_calls);
        try testing.expectEqual(@as(usize, 1), stats.dead_funcs_stripped);
        const out_m = &mod.functions.items[0];
        const ret_i = out_m.insts.items[out_m.blocks.items[0].insts.items[out_m.blocks.items[0].insts.items.len - 1]];
        try testing.expectEqual(@as(i64, 42), out_m.insts.items[ret_i.a].imm_i64);
    }

    // 2. Triangle if-conversion (`if (x > cur) cur = x;`) -> branchless `math_max` + VRP branch refinement!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "tri_and_vrp", .i64_t);
        defer f.deinit();
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .js_array_t });
        const b0 = try f.addBlock();
        const b_upd = try f.addBlock();
        const b_merge = try f.addBlock();
        const b_pos = try f.addBlock();
        const b_neg = try f.addBlock();

        const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 2 });
        const max_slot = try f.emit(b0, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        _ = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = max_slot, .b = y });
        const gt = try f.emit(b0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = x, .b = y });
        _ = try f.emit(b0, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = gt, .target_block = b_upd, .else_block = b_merge });

        _ = try f.emit(b_upd, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = max_slot, .b = x });
        _ = try f.emit(b_upd, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = b_merge });

        const mx = try f.emit(b_merge, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = max_slot });
        const k0 = try f.emit(b_merge, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const ge0 = try f.emit(b_merge, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = mx, .b = k0 });
        _ = try f.emit(b_merge, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = ge0, .target_block = b_pos, .else_block = b_neg });

        // Inside `b_pos`, VRP knows `mx >= 0`, so `mx / 8` becomes `ushr(mx, 3)`!
        // Also `f64_to_i64(i64_to_f64(arr.length))` collapses directly to `arr.length`!
        const k8 = try f.emit(b_pos, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
        const div8 = try f.emit(b_pos, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = mx, .b = k8 });
        const alen = try f.emit(b_pos, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = arr });
        const flen = try f.emit(b_pos, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = alen });
        const ilen = try f.emit(b_pos, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = flen });
        const pos_sum = try f.emit(b_pos, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = div8, .b = ilen });
        _ = try f.emit(b_pos, .{ .id = 0, .op = .ret, .ty = .void_t, .a = pos_sum });

        _ = try f.emit(b_neg, .{ .id = 0, .op = .ret, .ty = .void_t, .a = k0 });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        try testing.expect(f.blocks.items[b_upd].is_dead);
        try testing.expectEqual(ir.Opcode.ushr, f.insts.items[div8].op);
        try testing.expect(f.insts.items[ilen].dead);
        try testing.expect(stats.vrp_simplified >= 2);
    }

    // 3. String peepholes: reassociate `(s + "a") + "b"`, `str_len(a + b)`, `str_eq(s, "")`, `str_repeat(s, 1)`, `f64_to_str(42.0)`
    {
        var mod = ir.ModuleIr.init(testing.allocator);
        defer mod.deinit();

        var f = try ir.FunctionIr.init(testing.allocator, "str_peepholes", .i64_t);
        try f.param_types.append(testing.allocator, .js_string_t);
        const b0 = try f.addBlock();
        const s = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 0 });
        const sa = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("a") });
        const sb = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("b") });
        const empty = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("") });
        const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const rep1 = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = s, .b = k1 });
        const c1 = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = rep1, .b = sa });
        const c2 = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = c1, .b = sb });
        const clen = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = c2 });
        const is_emp = try f.emit(b0, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = s, .b = empty });
        const f42 = try f.emit(b0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 42.0 });
        const f42s = try f.emit(b0, .{ .id = 0, .op = .f64_to_str, .ty = .js_string_t, .a = f42 });
        const f42l = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = f42s });
        const t1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = clen, .b = is_emp });
        const t2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t1, .b = f42l });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = t2 });
        try mod.functions.append(testing.allocator, f);

        const stats = try optimizeModule(testing.allocator, &mod, .O2);
        try mod.verify();
        try testing.expect(stats.algebraic_simplified >= 3);
        const out_f = &mod.functions.items[0];
        // Every `str_concat`, `str_repeat`, `str_eq`, and `f64_to_str` should be eliminated!
        for (out_f.insts.items) |ins| {
            try testing.expect(ins.op != .str_concat);
            try testing.expect(ins.op != .str_repeat);
            try testing.expect(ins.op != .str_eq);
            try testing.expect(ins.op != .f64_to_str);
        }
    }

    // 4. Small constant-trip loop unrolling (`for (let i = 0; i < 4; i++) acc += i;` -> constant 6!)
    {
        var f = try ir.FunctionIr.init(testing.allocator, "unroll_sum4", .i64_t);
        defer f.deinit();
        const pre = try f.addBlock();
        const body = try f.addBlock();
        const exit = try f.addBlock();

        const i_slot = try f.emit(pre, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const acc_slot = try f.emit(pre, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        const k0 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const k1 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const k4 = try f.emit(pre, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
        _ = try f.emit(pre, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = k0 });
        _ = try f.emit(pre, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc_slot, .b = k0 });
        _ = try f.emit(pre, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = body });

        const ic = try f.emit(body, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
        const ac = try f.emit(body, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = acc_slot });
        const an = try f.emit(body, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ac, .b = ic });
        _ = try f.emit(body, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc_slot, .b = an });
        const inxt = try f.emit(body, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ic, .b = k1 });
        _ = try f.emit(body, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = inxt });
        const cmp = try f.emit(body, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = inxt, .b = k4 });
        _ = try f.emit(body, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = cmp, .target_block = body, .else_block = exit });

        const out_a = try f.emit(exit, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = acc_slot });
        _ = try f.emit(exit, .{ .id = 0, .op = .ret, .ty = .void_t, .a = out_a });

        var stats = OptStats{};
        try optimizeFunction(testing.allocator, &f, .O2, &stats);
        try ir.verifyFunction(&f);
        try testing.expectEqual(@as(usize, 1), stats.loops_unrolled);
        // After unrolling + local forwarding + constant folding, the entire loop collapses to constant 6!
        const ret_id = f.blocks.items[0].insts.items[f.blocks.items[0].insts.items.len - 1];
        const ret_i = f.insts.items[ret_id];
        try testing.expectEqual(ir.Opcode.ret, ret_i.op);
        try testing.expectEqual(@as(i64, 6), f.insts.items[ret_i.a].imm_i64);
    }
}

test "SSA optimizer folds affine/xor/neg equality cmps, absorbs bitwise masks, and prunes nested select" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "w10_opt", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .i64_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const a = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const b = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 2 });

    // 1. (x + 10) == 25 -> x == 15
    const k10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const k25 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 25 });
    const xp10 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = k10 });
    const cmp_aff = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = xp10, .b = k25 });

    // 2. (-x) != -7 -> x != 7
    const nx = try f.emit(b0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = x });
    const km7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -7 });
    const cmp_neg = try f.emit(b0, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = nx, .b = km7 });

    // 3. Bitwise mask absorption: (x | 0xFF) & 0x0F -> 0x0F; (x & 0x0F) >>> 8 -> 0; (x | 0xF0) & 0x0F -> x & 0x0F
    const kff = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFF });
    const k0f = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x0F });
    const kf0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xF0 });
    const k8 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
    const or_ff = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = x, .b = kff });
    const mask_const = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = or_ff, .b = k0f });
    const and_0f = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = k0f });
    const zero_sh = try f.emit(b0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = and_0f, .b = k8 });
    const or_f0 = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = x, .b = kf0 });
    const drop_or = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = or_f0, .b = k0f });

    // 4. Nested select duplicate-condition pruning: select(cmp_aff, a, select(cmp_aff, x, b)) -> select(cmp_aff, a, b)
    const inner_sel = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = cmp_aff, .b = x, .c = b });
    const outer_sel = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = cmp_aff, .b = a, .c = inner_sel });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = outer_sel, .b = cmp_neg });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = mask_const });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = zero_sh });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = drop_or });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expectEqual(x, f.insts.items[cmp_aff].a);
    try testing.expectEqual(@as(i64, 15), f.insts.items[f.insts.items[cmp_aff].b].imm_i64);
    try testing.expectEqual(x, f.insts.items[cmp_neg].a);
    try testing.expectEqual(@as(i64, 7), f.insts.items[f.insts.items[cmp_neg].b].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[mask_const].op);
    try testing.expectEqual(@as(i64, 0x0F), f.insts.items[mask_const].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[zero_sh].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[zero_sh].imm_i64);
    try testing.expectEqual(x, f.insts.items[drop_or].a);
    try testing.expectEqual(b, f.insts.items[outer_sel].c);
    try testing.expect(f.insts.items[inner_sel].dead);
}

test "SSA optimizer distributes ops over constant-armed select, factors bitwise ops, cancels add/sub/xor, and eliminates redundant int rounding" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "select_dist_and_identities", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });

    // 1. (x > 0 ? 10 : 20) == 10 -> x > 0; (x > 0 ? 10 : 20) + 5 -> x > 0 ? 15 : 25
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const k10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const k20 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 20 });
    const k5 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
    const gt0 = try f.emit(b0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = x, .b = k0 });
    const sel_c = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = gt0, .b = k10, .c = k20 });
    const cmp_sel = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = sel_c, .b = k10 });
    const add_sel = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sel_c, .b = k5 });

    // 2. (x & 0x0F) | (x & 0xF0) -> x & 0xFF; (x << 4) & 0x0F -> 0
    const k0f = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x0F });
    const kf0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xF0 });
    const k4 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
    const m1 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = k0f });
    const m2 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = kf0 });
    const factored = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = m1, .b = m2 });
    const sh4 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = x, .b = k4 });
    const sh_zero = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = sh4, .b = k0f });

    // 3. Cancellation & neg-sub & floor(i64_to_f64(x)): ((x + y) - y) + (-(x - y)) + trunc(floor(f64(x)))
    const xpy = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = y });
    const cancel_sub = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = xpy, .b = y });
    const xmy = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = x, .b = y });
    const neg_sub = try f.emit(b0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = xmy });
    const fx = try f.emit(b0, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = x });
    const fl = try f.emit(b0, .{ .id = 0, .op = .math_floor, .ty = .f64_t, .a = fx });
    const fli = try f.emit(b0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = fl });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = cmp_sel, .b = add_sel });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = factored });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = sh_zero });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = cancel_sub });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = neg_sub });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = fli });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expect(f.insts.items[cmp_sel].dead);
    try testing.expectEqual(ir.Opcode.select, f.insts.items[add_sel].op);
    try testing.expectEqual(@as(i64, 15), f.insts.items[f.insts.items[add_sel].b].imm_i64);
    try testing.expectEqual(@as(i64, 25), f.insts.items[f.insts.items[add_sel].c].imm_i64);
    try testing.expectEqual(ir.Opcode.bit_and, f.insts.items[factored].op);
    try testing.expectEqual(@as(i64, 0xFF), f.insts.items[f.insts.items[factored].b].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[sh_zero].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[sh_zero].imm_i64);
    try testing.expect(f.insts.items[cancel_sub].dead);
    try testing.expectEqual(ir.Opcode.sub_i64, f.insts.items[neg_sub].op);
    try testing.expectEqual(y, f.insts.items[neg_sub].a);
    try testing.expectEqual(x, f.insts.items[neg_sub].b);
    try testing.expect(f.insts.items[fl].dead);
}

test "SSA optimizer applies two's-complement identities, boolean absorption, De Morgan xor, and min/max cmp tautologies" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "twos_comp_and_absorption", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });

    // 1. (~x) + 1 -> -x; (-y) - 1 -> ~y
    const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const nx = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = x });
    const neg_via_not = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = nx, .b = k1 });
    const ny = try f.emit(b0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = y });
    const not_via_neg = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = ny, .b = k1 });

    // 2. x & (x | y) -> x; x | (x & y) -> x; (~x) ^ (~y) -> x ^ y; x - (x - y) -> y
    const xory = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = x, .b = y });
    const abs_and = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = xory });
    const not_x2 = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = x });
    const not_y2 = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = y });
    const xor_nots = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = not_x2, .b = not_y2 });
    const xmy = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = x, .b = y });
    const sub_self = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = x, .b = xmy });

    // 3. min(x, y) <= x -> true; (~x) == 42 -> x == ~42
    const mn = try f.emit(b0, .{ .id = 0, .op = .math_min, .ty = .i64_t, .a = x, .b = y });
    const taut = try f.emit(b0, .{ .id = 0, .op = .cmp_le, .ty = .bool_t, .a = mn, .b = x });
    const not_x3 = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = x });
    const k42 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 42 });
    const cmp_not = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = not_x3, .b = k42 });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = neg_via_not, .b = not_via_neg });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = abs_and });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = xor_nots });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = sub_self });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = taut });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = cmp_not });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expectEqual(ir.Opcode.neg_i64, f.insts.items[neg_via_not].op);
    try testing.expectEqual(ir.Opcode.bit_not, f.insts.items[not_via_neg].op);
    try testing.expect(f.insts.items[abs_and].dead);
    try testing.expectEqual(x, f.insts.items[xor_nots].a);
    try testing.expectEqual(y, f.insts.items[xor_nots].b);
    try testing.expect(f.insts.items[sub_self].dead);
    try testing.expectEqual(ir.Opcode.const_bool, f.insts.items[taut].op);
    try testing.expectEqual(@as(i64, 1), f.insts.items[taut].imm_i64);
    try testing.expectEqual(x, f.insts.items[cmp_not].a);
    try testing.expectEqual(@as(i64, ~@as(i64, 42)), f.insts.items[f.insts.items[cmp_not].b].imm_i64);
}

test "SSA optimizer factors distributive multiplies, applies complement bitwise laws, eliminates redundant ushr masks, and normalizes bool comparisons" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "mul_factor_comp_and_ushr_mask", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });

    // 1. x*3 + x*4 -> x*7; x*4 + x -> x*5; x - x*4 -> x*(-3)
    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const k4 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
    const x3 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k3 });
    const x4 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k4 });
    const f_sum = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x3, .b = x4 });
    const f_plus1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x4, .b = x });
    const f_sub = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = x, .b = x4 });

    // 2. x & ~x -> 0; x | ~x -> -1; x + ~x -> -1
    const nx = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = x });
    const c_and = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = nx });
    const c_or = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = x, .b = nx });
    const c_add = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = nx });

    // 3. (x >>> 56) & 0xFF -> x >>> 56; 0 << y -> 0; (-1) >> y -> -1
    const k56 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 56 });
    const kff = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFF });
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const km1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
    const shr56 = try f.emit(b0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = x, .b = k56 });
    const red_mask = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = shr56, .b = kff });
    const sh0 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = k0, .b = y });
    const shm1 = try f.emit(b0, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = km1, .b = y });

    // 4. (x < y) != 1 -> x >= y; (x < y) == 5 -> false
    const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const k5 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
    const lt = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = x, .b = y });
    const ne1 = try f.emit(b0, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = lt, .b = k1 });
    const eq5 = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = lt, .b = k5 });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = f_sum, .b = f_plus1 });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = f_sub });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = c_and });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = c_or });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = c_add });
    const s6 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = red_mask });
    const s7 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s6, .b = sh0 });
    const s8 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s7, .b = shm1 });
    const s9 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s8, .b = ne1 });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s9, .b = eq5 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expectEqual(ir.Opcode.mul_i64, f.insts.items[f_sum].op);
    try testing.expectEqual(@as(i64, 7), f.insts.items[f.insts.items[f_sum].b].imm_i64);
    try testing.expectEqual(ir.Opcode.mul_i64, f.insts.items[f_plus1].op);
    try testing.expectEqual(@as(i64, 5), f.insts.items[f.insts.items[f_plus1].b].imm_i64);
    try testing.expectEqual(ir.Opcode.mul_i64, f.insts.items[f_sub].op);
    try testing.expectEqual(@as(i64, -3), f.insts.items[f.insts.items[f_sub].b].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[c_and].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[c_and].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[c_or].op);
    try testing.expectEqual(@as(i64, -1), f.insts.items[c_or].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[c_add].op);
    try testing.expectEqual(@as(i64, -1), f.insts.items[c_add].imm_i64);
    try testing.expect(f.insts.items[red_mask].dead);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[sh0].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[sh0].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[shm1].op);
    try testing.expectEqual(@as(i64, -1), f.insts.items[shm1].imm_i64);
    try testing.expectEqual(ir.Opcode.cmp_ge, f.insts.items[ne1].op);
    try testing.expectEqual(ir.Opcode.const_bool, f.insts.items[eq5].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[eq5].imm_i64);
}

test "SSA optimizer recognizes integer abs idioms, odd-mul zero cmp, sub-add cancellation, XOR factoring, and string identities" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "abs_odd_mul_and_strings", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .js_string_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const s = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 2 });

    // 1. x < 0 ? -x : x -> math_abs(x); abs(-y) -> math_abs(y)
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const lt0 = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = x, .b = k0 });
    const nx = try f.emit(b0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = x });
    const abs_idiom = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt0, .b = nx, .c = x });
    const ny = try f.emit(b0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = y });
    const abs_neg = try f.emit(b0, .{ .id = 0, .op = .math_abs, .ty = .i64_t, .a = ny });

    // 2. (x * 7) == 0 -> x == 0; x - (x + y) -> -y; (x & 0x0F) ^ (x & 0x33) -> x & 0x3C; (x ^ 0xF0) & 0x0F -> x & 0x0F
    const k7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
    const m7 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k7 });
    const odd_z = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = m7, .b = k0 });
    const xpy = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = y });
    const sub_sum = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = x, .b = xpy });
    const k0f = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x0F });
    const k33 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x33 });
    const kf0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xF0 });
    const xm1 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = k0f });
    const xm2 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = k33 });
    const xor_fac = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = xm1, .b = xm2 });
    const x_xf0 = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = x, .b = kf0 });
    const dead_xor = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x_xf0, .b = k0f });

    // 3. String identities: endsWith(s, "") -> true, indexOf(s, s) -> 0, slice(s, 0, len(s)) -> s, toUpper(toLower(s)) -> toUpper(s), "a" + ("b" + s) -> "ab" + s
    const empty_s = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("") });
    const lit_a = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("a") });
    const lit_b = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("b") });
    const ew_empty = try f.emit(b0, .{ .id = 0, .op = .str_ends_with, .ty = .bool_t, .a = s, .b = empty_s });
    const io_self = try f.emit(b0, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = s, .b = s });
    const slen = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = s });
    const full_sl = try f.emit(b0, .{ .id = 0, .op = .str_slice, .ty = .js_string_t, .a = s, .b = k0, .c = slen });
    const lo_s = try f.emit(b0, .{ .id = 0, .op = .str_to_lower, .ty = .js_string_t, .a = full_sl });
    const up_s = try f.emit(b0, .{ .id = 0, .op = .str_to_upper, .ty = .js_string_t, .a = lo_s });
    const b_plus_s = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = lit_b, .b = up_s });
    const ab_plus_s = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = lit_a, .b = b_plus_s });
    const final_len = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = ab_plus_s });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = abs_idiom, .b = abs_neg });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = odd_z });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = sub_sum });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = xor_fac });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = dead_xor });
    const s6 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = ew_empty });
    const s7 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s6, .b = io_self });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s7, .b = final_len });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);

    var stats = OptStats{};
    try foldConstStrings(testing.allocator, &mod, &stats);
    try optimizeFunction(testing.allocator, &mod.functions.items[0], .O2, &stats);
    try foldConstStrings(testing.allocator, &mod, &stats);
    try mod.verify();
    const fn0 = &mod.functions.items[0];
    try testing.expectEqual(ir.Opcode.math_abs, fn0.insts.items[abs_idiom].op);
    try testing.expectEqual(x, fn0.insts.items[abs_idiom].a);
    try testing.expectEqual(y, fn0.insts.items[abs_neg].a);
    try testing.expectEqual(x, fn0.insts.items[odd_z].a);
    try testing.expectEqual(ir.Opcode.neg_i64, fn0.insts.items[sub_sum].op);
    try testing.expectEqual(y, fn0.insts.items[sub_sum].a);
    try testing.expectEqual(ir.Opcode.bit_and, fn0.insts.items[xor_fac].op);
    try testing.expectEqual(@as(i64, 0x3C), fn0.insts.items[fn0.insts.items[xor_fac].b].imm_i64);
    try testing.expectEqual(x, fn0.insts.items[dead_xor].a);
    try testing.expectEqual(ir.Opcode.const_bool, fn0.insts.items[ew_empty].op);
    try testing.expectEqual(@as(i64, 1), fn0.insts.items[ew_empty].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, fn0.insts.items[io_self].op);
    try testing.expectEqual(@as(i64, 0), fn0.insts.items[io_self].imm_i64);
    try testing.expect(fn0.insts.items[full_sl].dead);
    try testing.expectEqual(s, fn0.insts.items[up_s].a);
}

test "SSA optimizer folds shift-alignment masks, neg/float cancellation, bijection comparisons, and commutative str_eq CSE" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "align_neg_bijection_cse", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .f64_t, .f64_t, .js_string_t, .js_string_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const fx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 2 });
    const fy = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 3 });
    const sa = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 4 });
    const sb = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 5 });

    // 1. (x >>> 4) << 4 -> x & -16; (-x) * (-y) -> x * y; (-x) * 5 -> x * -5
    const k4 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
    const k5 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
    const r4 = try f.emit(b0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = x, .b = k4 });
    const align16 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = r4, .b = k4 });
    const nx = try f.emit(b0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = x });
    const ny = try f.emit(b0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = y });
    const mul_nn = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = nx, .b = ny });
    const mul_nc = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = nx, .b = k5 });

    // 2. Float: fx + (-fy) -> fx - fy; (-fx) * (-fy) -> fx * fy
    const nfy = try f.emit(b0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = fy });
    const nfx = try f.emit(b0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = fx });
    const f_add_neg = try f.emit(b0, .{ .id = 0, .op = .add_f64, .ty = .f64_t, .a = fx, .b = nfy });
    const f_mul_nn = try f.emit(b0, .{ .id = 0, .op = .mul_f64, .ty = .f64_t, .a = nfx, .b = nfy });
    const f_sum = try f.emit(b0, .{ .id = 0, .op = .add_f64, .ty = .f64_t, .a = f_add_neg, .b = f_mul_nn });
    const f_int = try f.emit(b0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = f_sum });

    // 3. Bijection cmps: (~x) < (~y) -> x > y; (x + y) == (x + 5) -> y == 5; (-x) == (-y) -> x == y
    const bnx = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = x });
    const bny = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = y });
    const cmp_not_lt = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = bnx, .b = bny });
    const xpy = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = y });
    const xp5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = k5 });
    const cmp_add = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = xpy, .b = xp5 });
    const cmp_neg = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = nx, .b = ny });

    // 4. Commutative str_eq CSE: (sa === sb) + (sb === sa) -> deduplicated!
    const eq1 = try f.emit(b0, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = sa, .b = sb });
    const eq2 = try f.emit(b0, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = sb, .b = sa });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = align16, .b = mul_nn });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = mul_nc });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = f_int });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = cmp_not_lt });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = cmp_add });
    const s6 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = cmp_neg });
    const s7 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s6, .b = eq1 });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s7, .b = eq2 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expectEqual(ir.Opcode.bit_and, f.insts.items[align16].op);
    try testing.expectEqual(@as(i64, -16), f.insts.items[f.insts.items[align16].b].imm_i64);
    try testing.expectEqual(x, f.insts.items[mul_nn].a);
    try testing.expectEqual(y, f.insts.items[mul_nn].b);
    try testing.expectEqual(@as(i64, -5), f.insts.items[f.insts.items[mul_nc].b].imm_i64);
    try testing.expectEqual(ir.Opcode.sub_f64, f.insts.items[f_add_neg].op);
    try testing.expectEqual(fx, f.insts.items[f_mul_nn].a);
    try testing.expectEqual(fy, f.insts.items[f_mul_nn].b);
    try testing.expectEqual(ir.Opcode.cmp_gt, f.insts.items[cmp_not_lt].op);
    try testing.expectEqual(x, f.insts.items[cmp_not_lt].a);
    try testing.expectEqual(y, f.insts.items[cmp_not_lt].b);
    try testing.expectEqual(y, f.insts.items[cmp_add].a);
    try testing.expectEqual(k5, f.insts.items[cmp_add].b);
    try testing.expectEqual(x, f.insts.items[cmp_neg].a);
    try testing.expectEqual(y, f.insts.items[cmp_neg].b);
    try testing.expect(f.insts.items[eq2].dead);
}

test "SSA optimizer folds bitwise absorption, Hacker's Delight sums, abs-square, nested min/max, cross-round, pow(-1), mask-before-shift, and empty slice/indexOf" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();
    const empty_sid = try mod.addString("");

    var f = try ir.FunctionIr.init(testing.allocator, "bitwise_hd_minmax_pow_str", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .f64_t, .js_string_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const fx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 2 });
    const s = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 3 });

    // 1. (x & ~y) | y -> x | y; (x | y) + (x & y) -> x + y; (x ^ y) + (x & y) -> x | y; (x | y) - (x & y) -> x ^ y
    const ny = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = y });
    const x_and_ny = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = ny });
    const abs_or = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = x_and_ny, .b = y });
    const xoy = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = x, .b = y });
    const xay = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = y });
    const xxy = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = x, .b = y });
    const hd_sum = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = xoy, .b = xay });
    const hd_or = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = xxy, .b = xay });
    const hd_xor = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = xoy, .b = xay });

    // 2. abs(x) * abs(x) -> x * x; min(x, max(x, y)) -> x; (x & 0xFFFF_FFFF) << 32 -> x << 32
    const ax = try f.emit(b0, .{ .id = 0, .op = .math_abs, .ty = .i64_t, .a = x });
    const abs_sq = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = ax, .b = ax });
    const mx = try f.emit(b0, .{ .id = 0, .op = .math_max, .ty = .i64_t, .a = x, .b = y });
    const mn_mx = try f.emit(b0, .{ .id = 0, .op = .math_min, .ty = .i64_t, .a = x, .b = mx });
    const m32 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFFFF_FFFF });
    const k32 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 32 });
    const masked = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = m32 });
    const red_shl = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = masked, .b = k32 });

    // 3. floor(ceil(fx)) -> ceil(fx); Math.pow(fx, -1.0) -> 1.0 / fx
    const cx = try f.emit(b0, .{ .id = 0, .op = .math_ceil, .ty = .f64_t, .a = fx });
    const fl_cx = try f.emit(b0, .{ .id = 0, .op = .math_floor, .ty = .f64_t, .a = cx });
    const km1 = try f.emit(b0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = -1.0 });
    const recip = try f.emit(b0, .{ .id = 0, .op = .math_pow, .ty = .f64_t, .a = fx, .b = km1 });
    const fsum = try f.emit(b0, .{ .id = 0, .op = .add_f64, .ty = .f64_t, .a = fl_cx, .b = recip });
    const fi = try f.emit(b0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = fsum });

    // 4. s.indexOf("") -> 0; s.slice(x, x).length -> 0
    const es = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = empty_sid });
    const io_e = try f.emit(b0, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = s, .b = es });
    const sl_e = try f.emit(b0, .{ .id = 0, .op = .str_slice, .ty = .js_string_t, .a = s, .b = x, .c = x });
    const sl_l = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = sl_e });

    const a1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = abs_or, .b = hd_sum });
    const a2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a1, .b = hd_or });
    const a3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a2, .b = hd_xor });
    const a4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a3, .b = abs_sq });
    const a5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a4, .b = mn_mx });
    const a6 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a5, .b = red_shl });
    const a7 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a6, .b = fi });
    const a8 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a7, .b = io_e });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a8, .b = sl_l });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);

    var stats = OptStats{};
    try foldConstStrings(testing.allocator, &mod, &stats);
    try optimizeFunction(testing.allocator, &mod.functions.items[0], .O2, &stats);
    try foldConstStrings(testing.allocator, &mod, &stats);
    try mod.verify();

    const fn0 = &mod.functions.items[0];
    try testing.expectEqual(x, fn0.insts.items[abs_or].a);
    try testing.expectEqual(y, fn0.insts.items[abs_or].b);
    try testing.expectEqual(x, fn0.insts.items[hd_sum].a);
    try testing.expectEqual(y, fn0.insts.items[hd_sum].b);
    try testing.expectEqual(ir.Opcode.bit_or, fn0.insts.items[hd_or].op);
    try testing.expectEqual(ir.Opcode.bit_xor, fn0.insts.items[hd_xor].op);
    try testing.expectEqual(x, fn0.insts.items[abs_sq].a);
    try testing.expectEqual(x, fn0.insts.items[abs_sq].b);
    try testing.expect(fn0.insts.items[mn_mx].dead);
    try testing.expectEqual(x, fn0.insts.items[red_shl].a);
    try testing.expect(fn0.insts.items[fl_cx].dead);
    try testing.expectEqual(ir.Opcode.div_f64, fn0.insts.items[recip].op);
    try testing.expectEqual(ir.Opcode.const_i64, fn0.insts.items[io_e].op);
    try testing.expectEqual(@as(i64, 0), fn0.insts.items[io_e].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, fn0.insts.items[sl_l].op);
    try testing.expectEqual(@as(i64, 0), fn0.insts.items[sl_l].imm_i64);
}

test "Dominator-tree VRP eliminates disjoint min/max, small-dividend div/mod, redundant bit_and masks, non-positive abs, and mod-range cmps" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "vrp_intervals", .i64_t);
    defer f.deinit();
    try f.param_types.append(testing.allocator, .i64_t);
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });

    const k7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
    const k10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const kff = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFF });
    const km1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
    const k100 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 100 });

    // `small = x & 7` in [0, 7]
    const small = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = k7 });
    // 1. Disjoint `min(small, 100) -> small` & `max(small, -1) -> small`
    const mn_disj = try f.emit(b0, .{ .id = 0, .op = .math_min, .ty = .i64_t, .a = small, .b = k100 });
    const mx_disj = try f.emit(b0, .{ .id = 0, .op = .math_max, .ty = .i64_t, .a = small, .b = km1 });
    // 2. Small-dividend `small / 10 -> 0` & `small % 10 -> small`
    const div_z = try f.emit(b0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = small, .b = k10 });
    const mod_id = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = small, .b = k10 });
    // 3. Redundant mask `((x % 10) + 10) & 0xFF`? Even simpler: `(small + 1) & 0xFF -> small + 1` (range [1, 8] <= 255)
    const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const sp1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = small, .b = k1 });
    const red_mask = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = sp1, .b = kff });
    // 4. Non-positive `abs(-small) -> neg(-small) -> small` (Wait: `abs(neg_small)` where `neg_small = -sp1` in [-8, -1] -> `neg_i64`)
    const neg_s = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = km1, .b = small }); // [-8, -1]
    const abs_neg = try f.emit(b0, .{ .id = 0, .op = .math_abs, .ty = .i64_t, .a = neg_s }); // -> neg_i64(neg_s)!
    // 5. Mod-range comparison: `(x % 10) < 10 -> true`!
    const x_mod10 = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = x, .b = k10 });
    const cmp_lt10 = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = x_mod10, .b = k10 });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = mn_disj, .b = mx_disj });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = div_z });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = mod_id });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = red_mask });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = abs_neg });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = cmp_lt10 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try propagateValueRanges(testing.allocator, &f, &stats);
    try ir.verifyFunction(&f);
    try testing.expect(f.insts.items[mn_disj].dead);
    try testing.expect(f.insts.items[mx_disj].dead);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[div_z].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[div_z].imm_i64);
    try testing.expect(f.insts.items[mod_id].dead);
    try testing.expect(f.insts.items[red_mask].dead);
    try testing.expectEqual(ir.Opcode.neg_i64, f.insts.items[abs_neg].op);
    try testing.expectEqual(ir.Opcode.const_bool, f.insts.items[cmp_lt10].op);
    try testing.expectEqual(@as(i64, 1), f.insts.items[cmp_lt10].imm_i64);
}

test "SSA optimizer normalizes negative mod, folds divisor-chain/pow2-mult mod, pushes neg into mul, cancels offset sub, and CSEs f64 min/max" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "mod_negmul_offset_cse", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .f64_t, .f64_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const fa = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 1 });
    const fb = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 2 });

    const km7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -7 });
    const k100 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 100 });
    const k10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const k12 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 12 });
    const k4 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
    const k7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });

    // 1. x % -7 -> x % 7; (x % 100) % 10 -> x % 10; (x * 12) % 4 -> 0
    const mod_neg = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = x, .b = km7 });
    const m100 = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = x, .b = k100 });
    const m_chain = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = m100, .b = k10 });
    const xm12 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k12 });
    const m_zero = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = xm12, .b = k4 });

    // 2. -(x * 7) -> x * -7; (x + 10) - (x + 3) -> 7
    const xm7 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k7 });
    const neg_xm7 = try f.emit(b0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = xm7 });
    const xp10 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = k10 });
    const xp3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = k3 });
    const off_diff = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = xp10, .b = xp3 });

    // 3. Commutative f64 Math.min CSE: min(fa, fb) + min(fb, fa) -> deduplicated!
    const fmin1 = try f.emit(b0, .{ .id = 0, .op = .math_min, .ty = .f64_t, .a = fa, .b = fb });
    const fmin2 = try f.emit(b0, .{ .id = 0, .op = .math_min, .ty = .f64_t, .a = fb, .b = fa });
    const fsum = try f.emit(b0, .{ .id = 0, .op = .add_f64, .ty = .f64_t, .a = fmin1, .b = fmin2 });
    const fi = try f.emit(b0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = fsum });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = mod_neg, .b = m_chain });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = m_zero });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = neg_xm7 });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = off_diff });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = fi });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expectEqual(@as(i64, 7), f.insts.items[f.insts.items[mod_neg].b].imm_i64);
    try testing.expectEqual(x, f.insts.items[m_chain].a);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[m_zero].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[m_zero].imm_i64);
    try testing.expectEqual(ir.Opcode.mul_i64, f.insts.items[neg_xm7].op);
    try testing.expectEqual(@as(i64, -7), f.insts.items[f.insts.items[neg_xm7].b].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[off_diff].op);
    try testing.expectEqual(@as(i64, 7), f.insts.items[off_diff].imm_i64);
    try testing.expect(f.insts.items[fmin2].dead);
}

test "SSA optimizer combines integer comparisons, folds impossible bitmask-cmps, cancels self-offset eq, and canonicalizes bool select" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "cmp_combine_bitmask_selfoff", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const b0 = try f.addBlock();
    const a = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const b = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });

    const k1 = try f.emit(b0, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
    const k10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const k20 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 20 });
    const k4 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
    const k7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
    const k8 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
    const z0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });

    // 1. select(a < b, true, a == b) -> (a < b) | (a == b) -> a <= b!
    const lt = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = a, .b = b });
    const eq = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = a, .b = b });
    const sel_or = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .bool_t, .a = lt, .b = k1, .c = eq });

    // 2. select(a <= b, a >= b, false) -> (a <= b) & (a >= b) -> a == b!
    const le = try f.emit(b0, .{ .id = 0, .op = .cmp_le, .ty = .bool_t, .a = a, .b = b });
    const ge = try f.emit(b0, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = a, .b = b });
    const sel_and = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .bool_t, .a = le, .b = ge, .c = k0 });

    // 3. Same-operand range combining: (a < 10) & (a < 20) -> a < 10
    const lt10 = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = a, .b = k10 });
    const lt20 = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = a, .b = k20 });
    const range_and = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .bool_t, .a = lt10, .b = lt20 });

    // 4. Impossible bitmask/OR comparisons: (a | 4) == 0 -> false; (a & 7) != 8 -> true
    const or4 = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = a, .b = k4 });
    const imp_or = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = or4, .b = z0 });
    const and7 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = a, .b = k7 });
    const imp_and = try f.emit(b0, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = and7, .b = k8 });

    // 5. Self-offset equality: (a + b) == a -> b == 0
    const apb = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a, .b = b });
    const self_eq = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = apb, .b = a });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sel_or, .b = sel_and });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = range_and });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = imp_or });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = imp_and });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = self_eq });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expectEqual(ir.Opcode.cmp_le, f.insts.items[sel_or].op);
    try testing.expectEqual(ir.Opcode.cmp_eq, f.insts.items[sel_and].op);
    try testing.expect(f.insts.items[range_and].dead);
    try testing.expectEqual(ir.Opcode.const_bool, f.insts.items[imp_or].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[imp_or].imm_i64);
    try testing.expectEqual(ir.Opcode.const_bool, f.insts.items[imp_and].op);
    try testing.expectEqual(@as(i64, 1), f.insts.items[imp_and].imm_i64);
    try testing.expectEqual(b, f.insts.items[self_eq].a);
    try testing.expectEqual(@as(i64, 0), f.insts.items[f.insts.items[self_eq].b].imm_i64);
}

test "SSA optimizer normalizes pow2-bitmask eq, folds shift-overflow/zext-shift/disjoint-bitwise, and matches select clamp/identity" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "pow2_mask_shift_clamp", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .f64_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const fx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 1 });

    const k16 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 16 });
    const k40 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 40 });
    const k30 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 30 });
    const k48 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 48 });
    const k_f0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xF0 });
    const k_0f = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x0F });
    const k_ff = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFF });
    const k_z1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const k_z2 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const k_f4 = try f.emit(b0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 4.0 });

    // 1. (x & 16) == 16 -> (x & 16) != 0!
    const m16 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = k16 });
    const eq16 = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = m16, .b = k16 });

    // 2. Shift-overflow: (x << 40) << 30 -> 0; (x >> 40) >> 30 -> x >> 63
    const sh1 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = x, .b = k40 });
    const sh_ov = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = sh1, .b = k30 });
    const asr1 = try f.emit(b0, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = x, .b = k40 });
    const asr_ov = try f.emit(b0, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = asr1, .b = k30 });

    // 3. Zero-ext shift pair: (x << 48) >>> 48 -> x & 0xFFFF
    const sh48 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = x, .b = k48 });
    const zext16 = try f.emit(b0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = sh48, .b = k48 });

    // 4. Disjoint/absorbing bitwise: (x | 0xF0) & 0x0F -> x & 0x0F; (x & 0x0F) | 0xFF -> 0xFF
    const or_f0 = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = x, .b = k_f0 });
    const disj = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = or_f0, .b = k_0f });
    const and_0f = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = k_0f });
    const absorb = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = and_0f, .b = k_ff });

    // 5. Distinct-const-ID select clamp `x < 0 ? 0 : x -> math_max(x, 0)` & `-(fx / 4.0) -> fx * -0.25`
    const lt0 = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = x, .b = k_z1 });
    const clamp0 = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt0, .b = k_z2, .c = x });
    const fdiv4 = try f.emit(b0, .{ .id = 0, .op = .div_f64, .ty = .f64_t, .a = fx, .b = k_f4 });
    const neg_fdiv4 = try f.emit(b0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = fdiv4 });
    const fi = try f.emit(b0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = neg_fdiv4 });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = eq16, .b = sh_ov });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = asr_ov });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = zext16 });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = disj });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = absorb });
    const s6 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = clamp0 });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s6, .b = fi });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expectEqual(ir.Opcode.cmp_ne, f.insts.items[eq16].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[f.insts.items[eq16].b].imm_i64);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[sh_ov].op);
    try testing.expectEqual(@as(i64, 0), f.insts.items[sh_ov].imm_i64);
    try testing.expectEqual(@as(i64, 63), f.insts.items[f.insts.items[asr_ov].b].imm_i64);
    try testing.expectEqual(ir.Opcode.bit_and, f.insts.items[zext16].op);
    try testing.expectEqual(@as(i64, 0xFFFF), f.insts.items[f.insts.items[zext16].b].imm_i64);
    try testing.expectEqual(x, f.insts.items[disj].a);
    try testing.expectEqual(ir.Opcode.const_i64, f.insts.items[absorb].op);
    try testing.expectEqual(@as(i64, 0xFF), f.insts.items[absorb].imm_i64);
    try testing.expectEqual(ir.Opcode.math_max, f.insts.items[clamp0].op);
    try testing.expectEqual(ir.Opcode.mul_f64, f.insts.items[neg_fdiv4].op);
}

test "SSA optimizer applies De Morgan collapse, telescoping sub/xor cancel, sign-shift cmp, and shl/bit_or VRP" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "demorgan_tele_signsh_vrp", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .i64_t });
    const b0 = try f.addBlock();
    const a = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const b = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const c = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 2 });

    const k63 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 63 });
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const k7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const k100 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 100 });

    // 1. De Morgan: ~((~a) & (~b)) -> a | b; ~((~a) | 7) -> a & (~7)
    const na = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = a });
    const nb = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = b });
    const na_and_nb = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = na, .b = nb });
    const dm_or = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = na_and_nb });
    const na_or_7 = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = na, .b = k7 });
    const dm_and = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = na_or_7 });

    // 2. Telescoping cancel: (a - b) + (b - c) -> a - c; (a ^ b) ^ (b ^ c) -> a ^ c
    const amb = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = a, .b = b });
    const bmc = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = b, .b = c });
    const tele_sub = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = amb, .b = bmc });
    const axb = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = a, .b = b });
    const bxc = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = b, .b = c });
    const tele_xor = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = axb, .b = bxc });

    // 3. Sign-bit shift comparison: (a >> 63) == 0 -> a >= 0; (b >>> 63) == 1 -> b < 0
    const sra63 = try f.emit(b0, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = a, .b = k63 });
    const sign_ge = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = sra63, .b = k0 });
    const srl63 = try f.emit(b0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = b, .b = k63 });
    const sign_lt = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = srl63, .b = k1 });

    // 4. VRP for shl + bit_or: ((a & 7) << 3) | 1 is in [1, 63], so < 100 folds to true!
    const low3 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = a, .b = k7 });
    const sh3 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = low3, .b = k3 });
    const or1 = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = sh3, .b = k1 });
    const vrp_lt = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = or1, .b = k100 });
    const vrp_gt0 = try f.emit(b0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = or1, .b = k0 });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = dm_or, .b = dm_and });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = tele_sub });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = tele_xor });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = sign_ge });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = sign_lt });
    const s6 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = vrp_lt });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s6, .b = vrp_gt0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);
    try ir.verifyFunction(&f);
    try testing.expectEqual(ir.Opcode.bit_or, f.insts.items[dm_or].op);
    try testing.expectEqual(a, f.insts.items[dm_or].a);
    try testing.expectEqual(ir.Opcode.bit_and, f.insts.items[dm_and].op);
    try testing.expectEqual(ir.Opcode.sub_i64, f.insts.items[tele_sub].op);
    try testing.expectEqual(a, f.insts.items[tele_sub].a);
    try testing.expectEqual(c, f.insts.items[tele_sub].b);
    try testing.expectEqual(a, f.insts.items[tele_xor].a);
    try testing.expectEqual(c, f.insts.items[tele_xor].b);
    try testing.expectEqual(ir.Opcode.cmp_ge, f.insts.items[sign_ge].op);
    try testing.expectEqual(a, f.insts.items[sign_ge].a);
    try testing.expectEqual(ir.Opcode.cmp_lt, f.insts.items[sign_lt].op);
    try testing.expectEqual(b, f.insts.items[sign_lt].a);
    try testing.expectEqual(ir.Opcode.const_bool, f.insts.items[vrp_lt].op);
    try testing.expectEqual(@as(i64, 1), f.insts.items[vrp_lt].imm_i64);
    try testing.expectEqual(ir.Opcode.const_bool, f.insts.items[vrp_gt0].op);
    try testing.expectEqual(@as(i64, 1), f.insts.items[vrp_gt0].imm_i64);
}

test "SSA optimizer cancels odd-mul eq, flips double-neg/not sub, collapses min/max clamps, and folds repeat/concat string ops" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "oddMulMinMaxStr", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .js_string_t, .js_string_t });
    const b0 = try f.addBlock();
    const a = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const b = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const sa = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 2 });
    const sb = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 3 });

    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const k100 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 100 });
    const k50 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 50 });

    // 1. (a * 3) == (b * 3) -> a == b; (~a) - (~b) -> b - a
    const am3 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = a, .b = k3 });
    const bm3 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = b, .b = k3 });
    const odd_eq = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = am3, .b = bm3 });
    const na = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = a });
    const nb = try f.emit(b0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = b });
    const not_sub = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = na, .b = nb });

    // 2. min(min(a, 100), 50) -> min(a, 50); min(max(a, 100), 50) -> 50
    const mn100 = try f.emit(b0, .{ .id = 0, .op = .math_min, .ty = .i64_t, .a = a, .b = k100 });
    const mn_chain = try f.emit(b0, .{ .id = 0, .op = .math_min, .ty = .i64_t, .a = mn100, .b = k50 });
    const mx100 = try f.emit(b0, .{ .id = 0, .op = .math_max, .ty = .i64_t, .a = a, .b = k100 });
    const mn_contra = try f.emit(b0, .{ .id = 0, .op = .math_min, .ty = .i64_t, .a = mx100, .b = k50 });

    // 3. sa.repeat(3).length stays (`sa` may be long enough to throw); sa.repeat(0).length -> 0; (sa + sb).endsWith(sb) -> true; (sa + sb).indexOf(sa) -> 0
    const rep3 = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = sa, .b = k3 });
    const r3len = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = rep3 });
    const rep0 = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = sa, .b = k0 });
    const r0len = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = rep0 });
    const cat = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = sa, .b = sb });
    const ew = try f.emit(b0, .{ .id = 0, .op = .str_ends_with, .ty = .bool_t, .a = cat, .b = sb });
    const idx0 = try f.emit(b0, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = cat, .b = sa });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = odd_eq, .b = not_sub });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = mn_chain });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = mn_contra });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = r3len });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = r0len });
    const s6 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = ew });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s6, .b = idx0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);

    _ = try optimizeModule(testing.allocator, &mod, .O2);
    try mod.verify();
    const fn0 = &mod.functions.items[0];
    // Verify every dead op was eliminated and every simplified op is present!
    var saw_eq_ab = false;
    var saw_sub_ba = false;
    var saw_min_a50 = false;
    var repeat_cnt: usize = 0;
    var saw_len_rep3 = false;
    var saw_const_50 = false;
    for (fn0.insts.items) |inst| {
        if (inst.dead) continue;
        // All eliminated intermediate/string ops must be completely gone!
        try testing.expect(inst.op != .bit_not);
        try testing.expect(inst.op != .math_max);
        if (inst.op == .str_repeat) repeat_cnt += 1;
        try testing.expect(inst.op != .str_concat);
        try testing.expect(inst.op != .str_ends_with);
        try testing.expect(inst.op != .str_index_of);
        if (inst.op == .cmp_eq and inst.a == a and inst.b == b) saw_eq_ab = true;
        if (inst.op == .sub_i64 and inst.a == b and inst.b == a) saw_sub_ba = true;
        if (inst.op == .math_min and inst.a == a and fn0.insts.items[inst.b].op == .const_i64 and fn0.insts.items[inst.b].imm_i64 == 50) saw_min_a50 = true;
        if (inst.op == .str_len and fn0.insts.items[inst.a].op == .str_repeat and fn0.insts.items[inst.a].a == sa and
            fn0.insts.items[fn0.insts.items[inst.a].b].imm_i64 == 3) saw_len_rep3 = true;
        if (inst.op == .const_i64 and inst.imm_i64 == 50) saw_const_50 = true;
    }
    try testing.expect(saw_eq_ab);
    try testing.expect(saw_sub_ba);
    try testing.expect(saw_min_a50);
    // Only `sa.repeat(3)` is left: it must still throw its RangeError when `sa` is too long.
    try testing.expectEqual(@as(usize, 1), repeat_cnt);
    try testing.expect(saw_len_rep3);
    try testing.expect(saw_const_50);
}

test "SSA optimizer folds (a&b)^(a|b), distributive bit/mul combines, indexOf VRP, and concat-eq/repeat string ops" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "distBitMulStr", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .js_string_t, .js_string_t });
    const b0 = try f.addBlock();
    const a = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const b = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const sa = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 2 });
    const sb = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 3 });

    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const k5 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
    const k12 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 12 });
    const km1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });

    // 1. (a & b) ^ (a | b) -> a ^ b
    const aandb = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = a, .b = b });
    const aorb = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = a, .b = b });
    const xor_ab = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = aandb, .b = aorb });

    // 2. (a & 3) | (a & 12) -> a & 15; (b * 3) + (b * 5) -> b * 8 -> b << 3; (a * 5) + a -> a * 6
    const a3 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = a, .b = k3 });
    const a12 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = a, .b = k12 });
    const dist_and = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = a3, .b = a12 });
    const b3 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = b, .b = k3 });
    const b5 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = b, .b = k5 });
    const dist_mul = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = b3, .b = b5 });
    const a5 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = a, .b = k5 });
    const mul_plus_x = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a5, .b = a });

    // 3. VRP: sa.indexOf(sb) >= -1 -> true; string: (sa + sb) === sa -> sb.length === 0; sa.repeat(3).endsWith(sa) stays (may throw)
    const idx = try f.emit(b0, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = sa, .b = sb });
    const idx_ge = try f.emit(b0, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = idx, .b = km1 });
    const cat = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = sa, .b = sb });
    const cat_eq = try f.emit(b0, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = cat, .b = sa });
    const rep3 = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = sa, .b = k3 });
    const rep_ew = try f.emit(b0, .{ .id = 0, .op = .str_ends_with, .ty = .bool_t, .a = rep3, .b = sa });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = xor_ab, .b = dist_and });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = dist_mul });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = mul_plus_x });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = idx_ge });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = cat_eq });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = rep_ew });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);

    _ = try optimizeModule(testing.allocator, &mod, .O2);
    try mod.verify();
    const fn0 = &mod.functions.items[0];
    var saw_xor_ab = false;
    var saw_and_15 = false;
    var saw_mul_6 = false;
    var saw_len_sb_eq0 = false;
    var saw_rep_ends_with = false;
    for (fn0.insts.items) |inst| {
        if (inst.dead) continue;
        try testing.expect(inst.op != .bit_or);
        try testing.expect(inst.op != .str_index_of);
        try testing.expect(inst.op != .str_concat);
        try testing.expect(inst.op != .str_eq);
        if (inst.op == .str_ends_with and fn0.insts.items[inst.a].op == .str_repeat and fn0.insts.items[inst.a].a == sa) saw_rep_ends_with = true;
        if (inst.op == .bit_xor and inst.a == a and inst.b == b) saw_xor_ab = true;
        if (inst.op == .bit_and and inst.a == a and fn0.insts.items[inst.b].op == .const_i64 and fn0.insts.items[inst.b].imm_i64 == 15) saw_and_15 = true;
        if (inst.op == .mul_i64 and inst.a == a and fn0.insts.items[inst.b].op == .const_i64 and fn0.insts.items[inst.b].imm_i64 == 6) saw_mul_6 = true;
        if (inst.op == .cmp_eq and fn0.insts.items[inst.a].op == .str_len and fn0.insts.items[inst.a].a == sb and
            fn0.insts.items[inst.b].op == .const_i64 and fn0.insts.items[inst.b].imm_i64 == 0) saw_len_sb_eq0 = true;
    }
    try testing.expect(saw_xor_ab);
    try testing.expect(saw_and_15);
    try testing.expect(saw_mul_6);
    try testing.expect(saw_len_sb_eq0);
    try testing.expect(saw_rep_ends_with);
}

test "SSA optimizer folds f64 double-neg sub, chained shifts, extreme-bound cmps, nested repeat, and concat-suffix endsWith" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "shiftExtremeRepeat", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .f64_t, .f64_t, .js_string_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const fa = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 1 });
    const fb = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 2 });
    const s = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 3 });

    const k2 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const k40 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 40 });
    const k30 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 30 });
    const kmin = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = std.math.minInt(i64) });
    const kmax = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = std.math.maxInt(i64) });
    const c_tail = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString(".json") });
    const c_suf = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("json") });
    const c_bad = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString(".toml") });

    // 1. (-fa) - (-fb) -> fb - fa
    const nfa = try f.emit(b0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = fa });
    const nfb = try f.emit(b0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = fb });
    const fsub = try f.emit(b0, .{ .id = 0, .op = .sub_f64, .ty = .f64_t, .a = nfa, .b = nfb });
    const fsub_i = try f.emit(b0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = fsub });

    // 2. Chained shifts: (x << 2) << 3 -> x << 5; (x >>> 40) >>> 30 -> 0; (x >> 40) >> 30 -> x >> 63
    const sh1 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = x, .b = k2 });
    const sh2 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = sh1, .b = k3 });
    const us1 = try f.emit(b0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = x, .b = k40 });
    const us2 = try f.emit(b0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = us1, .b = k30 });
    const sr1 = try f.emit(b0, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = x, .b = k40 });
    const sr2 = try f.emit(b0, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = sr1, .b = k30 });

    // 3. Extreme-bound cmps: x >= minInt -> true; x > maxInt -> false
    const ge_min = try f.emit(b0, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = x, .b = kmin });
    const gt_max = try f.emit(b0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = x, .b = kmax });

    // 4. Nested repeat + concat const-suffix endsWith
    const r2 = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = s, .b = k2 });
    const r23 = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = r2, .b = k3 });
    const rlen = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = r23 });
    const cat = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = s, .b = c_tail });
    const ew_ok = try f.emit(b0, .{ .id = 0, .op = .str_ends_with, .ty = .bool_t, .a = cat, .b = c_suf });
    const ew_no = try f.emit(b0, .{ .id = 0, .op = .str_ends_with, .ty = .bool_t, .a = cat, .b = c_bad });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = fsub_i, .b = sh2 });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = us2 });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = sr2 });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = ge_min });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = gt_max });
    const s6 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = rlen });
    const s7 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s6, .b = ew_ok });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s7, .b = ew_no });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);

    _ = try optimizeModule(testing.allocator, &mod, .O2);
    try mod.verify();
    const fn0 = &mod.functions.items[0];
    var saw_fsub_ba = false;
    var saw_shl_5 = false;
    var saw_shr_63 = false;
    var saw_len_rep6 = false;
    for (fn0.insts.items) |inst| {
        if (inst.dead) continue;
        try testing.expect(inst.op != .neg_f64);
        try testing.expect(inst.op != .ushr);
        try testing.expect(inst.op != .cmp_ge);
        try testing.expect(inst.op != .cmp_gt);
        try testing.expect(inst.op != .str_concat);
        try testing.expect(inst.op != .str_ends_with);
        if (inst.op == .sub_f64 and inst.a == fb and inst.b == fa) saw_fsub_ba = true;
        if (inst.op == .shl and inst.a == x and fn0.insts.items[inst.b].op == .const_i64 and fn0.insts.items[inst.b].imm_i64 == 5) saw_shl_5 = true;
        if (inst.op == .shr and inst.a == x and fn0.insts.items[inst.b].op == .const_i64 and fn0.insts.items[inst.b].imm_i64 == 63) saw_shr_63 = true;
        if (inst.op == .str_len and fn0.insts.items[inst.a].op == .str_repeat and fn0.insts.items[inst.a].a == s and
            fn0.insts.items[fn0.insts.items[inst.a].b].imm_i64 == 6) saw_len_rep6 = true;
    }
    try testing.expect(saw_fsub_ba);
    try testing.expect(saw_shl_5);
    try testing.expect(saw_shr_63);
    try testing.expect(saw_len_rep6);
}

test "SSA optimizer flips negated float cmps, eliminates shift/mul pow2 mods, combines range cmps, and folds concat-head string ops" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "negFpModRangeStr", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .f64_t, .f64_t, .js_string_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const fa = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 1 });
    const fb = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 2 });
    const s = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 3 });

    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const k4 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
    const k5 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
    const k8 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
    const k10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const c_head = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("prefix:") });
    const c_ndl = try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString("fix") });

    // 1. (-fa) < (-fb) -> fa > fb
    const nfa = try f.emit(b0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = fa });
    const nfb = try f.emit(b0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = fb });
    const flt = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = nfa, .b = nfb });

    // 2. (x << 3) % 8 -> 0; (x * 8) % 4 -> 0
    const sh3 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = x, .b = k3 });
    const mod8 = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = sh3, .b = k8 });
    const m8 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k8 });
    const mod4 = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = m8, .b = k4 });

    // 3. (x >= 10) & (x <= 5) -> false; (x >= 5) & (x <= 5) -> x == 5
    const ge10 = try f.emit(b0, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = x, .b = k10 });
    const le5 = try f.emit(b0, .{ .id = 0, .op = .cmp_le, .ty = .bool_t, .a = x, .b = k5 });
    const contra = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .bool_t, .a = ge10, .b = le5 });
    const ge5 = try f.emit(b0, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = x, .b = k5 });
    const eq5 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .bool_t, .a = ge5, .b = le5 });

    // 4. ("prefix:" + s).indexOf("fix") -> 3; ("prefix:" + s).charCodeAt(0) -> 'p' (112); s.slice(0, 5).length -> min(s.length, 5)
    const cat = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = c_head, .b = s });
    const idx3 = try f.emit(b0, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = cat, .b = c_ndl });
    const cc0 = try f.emit(b0, .{ .id = 0, .op = .str_char_code_at, .ty = .i64_t, .a = cat, .b = k0 });
    const sl5 = try f.emit(b0, .{ .id = 0, .op = .str_slice, .ty = .js_string_t, .a = s, .b = k0, .c = k5 });
    const sl5_len = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = sl5 });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = flt, .b = mod8 });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = mod4 });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = contra });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = eq5 });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = idx3 });
    const s6 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = cc0 });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s6, .b = sl5_len });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);

    _ = try optimizeModule(testing.allocator, &mod, .O2);
    try mod.verify();
    const fn0 = &mod.functions.items[0];
    var saw_fgt = false;
    var saw_eq5 = false;
    var saw_min5 = false;
    for (fn0.insts.items) |inst| {
        if (inst.dead) continue;
        try testing.expect(inst.op != .neg_f64);
        try testing.expect(inst.op != .mod_i64);
        try testing.expect(inst.op != .str_concat);
        try testing.expect(inst.op != .str_index_of);
        try testing.expect(inst.op != .str_char_code_at);
        try testing.expect(inst.op != .str_slice);
        if (inst.op == .cmp_gt and inst.a == fa and inst.b == fb) saw_fgt = true;
        if (inst.op == .cmp_eq and inst.a == x and fn0.insts.items[inst.b].op == .const_i64 and fn0.insts.items[inst.b].imm_i64 == 5) saw_eq5 = true;
        if (inst.op == .math_min and fn0.insts.items[inst.a].op == .str_len and fn0.insts.items[inst.b].op == .const_i64 and fn0.insts.items[inst.b].imm_i64 == 5) saw_min5 = true;
    }
    try testing.expect(saw_fgt);
    try testing.expect(saw_eq5);
    try testing.expect(saw_min5);
}

fn hasSingleUse(f: *const ir.FunctionIr, vid: ir.ValueId) bool {
    var uses: usize = 0;
    for (f.insts.items) |it| {
        if (it.dead) continue;
        if (it.a == vid) uses += 1;
        if (it.b == vid) uses += 1;
        if (it.c == vid) uses += 1;
        if (it.args_len > 0) {
            const slice = f.call_args.items[it.args_start .. it.args_start + it.args_len];
            for (slice) |av| {
                if (av == vid) uses += 1;
            }
        }
        if (uses > 1) return false;
    }
    return uses == 1;
}

test "SSA optimizer simplifies abs-zero/f64-lt0 cmps, factors distributive bitwise ops, folds repeat string ops, and tracks unbox_bool VRP" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "absBitwiseRepeatVrp", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .i64_t, .f64_t, .js_string_t, .nanbox_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const m = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 2 });
    const fx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 3 });
    const s = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 4 });
    const nb = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .nanbox_t, .imm_i64 = 5 });

    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const k2 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const kf0 = try f.emit(b0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 });

    // 1. abs(x) == 0 -> x == 0; abs(fx) < 0.0 -> false
    const ax = try f.emit(b0, .{ .id = 0, .op = .math_abs, .ty = .i64_t, .a = x });
    const az = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = ax, .b = k0 });
    const afx = try f.emit(b0, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = fx });
    const aflt = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = afx, .b = kf0 });

    // 2. (x & m) ^ (y & m) -> (x ^ y) & m
    const xm = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = m });
    const ym = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = y, .b = m });
    const dist = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = xm, .b = ym });

    // 3. s.repeat(3).charCodeAt(0) -> s.charCodeAt(0); s.repeat(2) === s.repeat(3) stays (either may throw)
    const r2 = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = s, .b = k2 });
    const r3 = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = s, .b = k3 });
    const cc0 = try f.emit(b0, .{ .id = 0, .op = .str_char_code_at, .ty = .i64_t, .a = r3, .b = k0 });
    const req = try f.emit(b0, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = r2, .b = r3 });

    // 4. unbox_bool VRP: unbox_bool(nb) < 2 -> true
    const ub = try f.emit(b0, .{ .id = 0, .op = .unbox_bool, .ty = .bool_t, .a = nb });
    const ublt2 = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ub, .b = k2 });

    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = az, .b = aflt });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = dist });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = cc0 });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = req });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = ublt2 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);

    _ = try optimizeModule(testing.allocator, &mod, .O2);
    try mod.verify();
    const fn0 = &mod.functions.items[0];
    var bit_and_cnt: usize = 0;
    var saw_x_eq_0 = false;
    var saw_cc0_s = false;
    var saw_repeat_eq = false;
    for (fn0.insts.items) |inst| {
        if (inst.dead) continue;
        try testing.expect(inst.op != .math_abs);
        try testing.expect(inst.op != .cmp_lt);
        if (inst.op == .str_eq and fn0.insts.items[inst.a].op == .str_repeat and fn0.insts.items[inst.b].op == .str_repeat) saw_repeat_eq = true;
        if (inst.op == .bit_and) bit_and_cnt += 1;
        if (inst.op == .cmp_eq and inst.a == x and fn0.insts.items[inst.b].op == .const_i64 and fn0.insts.items[inst.b].imm_i64 == 0) saw_x_eq_0 = true;
        if (inst.op == .str_char_code_at and inst.a == s) saw_cc0_s = true;
    }
    try testing.expectEqual(@as(usize, 1), bit_and_cnt);
    try testing.expect(saw_x_eq_0);
    try testing.expect(saw_cc0_s);
    try testing.expect(saw_repeat_eq);
}

test "SSA optimizer folds and removes str_repeat only when it is proven not to throw" {
    const testing = std.testing;
    const max_len: i64 = 0x0FFF_FFF0;
    const Case = struct { text: ?[]const u8, count: i64, kept: bool };
    const cases = [_]Case{
        // Too long to become a constant string, but proven to fit: the repeat goes away.
        .{ .text = "ab", .count = 100_000, .kept = false },
        .{ .text = "ab", .count = max_len / 2, .kept = false },
        // One past the maximum length, a negative count and an unknown string can all throw.
        .{ .text = "ab", .count = max_len / 2 + 1, .kept = true },
        .{ .text = "ab", .count = -1, .kept = true },
        .{ .text = null, .count = 3, .kept = true },
    };
    // Each case runs with the repeat used in one of these ways.
    const Use = enum { unused, len, ends_with, eq_base, nested_len };
    for (cases) |case| {
        for (std.enums.values(Use)) |use| {
            var mod = ir.ModuleIr.init(testing.allocator);
            defer mod.deinit();
            var f = try ir.FunctionIr.init(testing.allocator, "repeatSafety", .i64_t);
            try f.param_types.append(testing.allocator, .js_string_t);
            const b0 = try f.addBlock();
            const p = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 0 });
            const s = if (case.text) |t|
                try f.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try mod.addString(t) })
            else
                p;
            const k = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = case.count });
            const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
            const rep = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = s, .b = k });
            const res = switch (use) {
                .unused => k1,
                .len => try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = rep }),
                .ends_with => try f.emit(b0, .{ .id = 0, .op = .str_ends_with, .ty = .bool_t, .a = rep, .b = s }),
                .eq_base => try f.emit(b0, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = rep, .b = s }),
                .nested_len => blk: {
                    const outer = try f.emit(b0, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = rep, .b = k1 });
                    break :blk try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = outer });
                },
            };
            _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = res });
            try mod.functions.append(testing.allocator, f);

            _ = try optimizeModule(testing.allocator, &mod, .O2);
            try mod.verify();
            var kept = false;
            for (mod.functions.items[0].insts.items) |inst| {
                if (!inst.dead and inst.op == .str_repeat) kept = true;
            }
            try testing.expectEqual(case.kept, kept);
        }
    }
}
