//! Stackless State-Machine Coroutine Lowering for `async`/`await` & Generators (#1085, D017).
//!
//! Splits any SSA function containing `coro_suspend` points into:
//! - A GC-traced state struct layout (`CoroutineStateLayout`: `state_id`, result promise,
//!   `resume_fn`, parameters, and only SSA values live across `coro_suspend` boundaries)
//! - A native `<fn>__resume(rt, state_ptr, resume_val, is_throw)` state-dispatch SSA function
//!   that preserves all real body computations, spills/reloads cross-suspend live values into
//!   state-frame slots, uses the NaN-box-safe `__home_rt_await_attach_val` ABI, and resolves or
//!   rejects the coroutine's result promise on `libhome-aot-rt`'s microtask queue.

const std = @import("std");
const ir = @import("ir.zig");

pub const CoroutineStateLayout = struct {
    fn_name: []u8,
    suspend_count: u32,
    live_slot_types: std.ArrayListUnmanaged(ir.ValType) = .empty,

    pub fn deinit(self: *CoroutineStateLayout, allocator: std.mem.Allocator) void {
        allocator.free(self.fn_name);
        self.live_slot_types.deinit(allocator);
    }

    pub fn unboxedBitmap(self: *const CoroutineStateLayout) u64 {
        var mask: u64 = 0;
        for (self.live_slot_types.items, 0..) |ty, i| {
            if (i < 64 and !ty.isGcTraced()) {
                mask |= (@as(u64, 1) << @intCast(i));
            }
        }
        return mask;
    }
};

pub const CoroutineTransformResult = struct {
    state_layout: CoroutineStateLayout,
    resume_fn: ir.FunctionIr,

    pub fn deinit(self: *CoroutineTransformResult, allocator: std.mem.Allocator) void {
        self.state_layout.deinit(allocator);
        self.resume_fn.deinit();
    }
};

fn isBlockTerminated(f: *const ir.FunctionIr, bb: ir.BlockId) bool {
    const insts = f.blocks.items[bb].insts.items;
    if (insts.len == 0) return false;
    const last = f.insts.items[insts[insts.len - 1]];
    return last.op.isTerminator();
}

/// Transform an async/generator `FunctionIr` into a verified stackless resume state machine
/// preserving real instructions, intra-segment control flow, and cross-suspend live values.
pub fn lowerCoroutine(allocator: std.mem.Allocator, src: *const ir.FunctionIr) !CoroutineTransformResult {
    const n_insts = src.insts.items.len;

    // 1. Collect all non-dead `coro_suspend` instructions in CFG block order and assign every
    //    instruction to its linear segment index `0..suspend_count`.
    var suspend_insts: std.ArrayListUnmanaged(ir.InstId) = .empty;
    defer suspend_insts.deinit(allocator);

    const inst_seg = try allocator.alloc(u32, n_insts);
    defer allocator.free(inst_seg);
    @memset(inst_seg, 0);

    var cur_seg: u32 = 0;
    for (src.blocks.items) |blk| {
        if (blk.is_dead) continue;
        for (blk.insts.items) |iid| {
            const ins = src.insts.items[iid];
            if (ins.dead) continue;
            if (ins.op == .coro_suspend) {
                // `coro_suspend` consumes its operand in `cur_seg` and produces its resumed
                // value at the start of `cur_seg + 1`.
                inst_seg[iid] = cur_seg + 1;
                try suspend_insts.append(allocator, iid);
                cur_seg += 1;
            } else {
                inst_seg[iid] = cur_seg;
            }
        }
    }

    const num_suspends = suspend_insts.items.len;
    const num_states: usize = num_suspends + 1;

    var layout = CoroutineStateLayout{
        .fn_name = try allocator.dupe(u8, src.name),
        .suspend_count = @intCast(num_suspends),
    };
    errdefer layout.deinit(allocator);

    // Fixed header slots:
    //   Slot 0 = state_id (i64)
    //   Slot 1 = result promise (raw_ptr)
    //   Slot 2 = resume_fn (raw_ptr)
    //   Slots 3..3+P-1 = function parameters
    //   Slots 3+P.. = SSA values live across any `coro_suspend` boundary
    try layout.live_slot_types.append(allocator, .i64_t);
    try layout.live_slot_types.append(allocator, .raw_ptr_t);
    try layout.live_slot_types.append(allocator, .raw_ptr_t);
    for (src.param_types.items) |pt| {
        try layout.live_slot_types.append(allocator, pt);
    }

    // 2. Identify every SSA value live across a `coro_suspend` boundary (including cross-block
    //    or loop-carried values whenever a function suspends!) and assign state slots.
    //    Also promote every `alloc_local` directly to a dedicated state-frame slot so stack-slot
    //    addresses never escape across suspend points or break `load_local`/`store_local` invariants.
    const slot_of = try allocator.alloc(?u16, n_insts);
    defer allocator.free(slot_of);
    @memset(slot_of, null);

    const local_slot_of = try allocator.alloc(?u16, n_insts);
    defer allocator.free(local_slot_of);
    @memset(local_slot_of, null);

    const def_block = try allocator.alloc(ir.BlockId, n_insts);
    defer allocator.free(def_block);
    @memset(def_block, 0);
    for (src.blocks.items, 0..) |blk, bi| {
        if (blk.is_dead) continue;
        for (blk.insts.items) |iid| def_block[iid] = @intCast(bi);
    }

    // Map `.param` instructions directly to their parameter slots (3 + param_idx),
    // and promote every `.alloc_local` to a dedicated state-frame slot.
    for (src.insts.items) |ins| {
        if (ins.dead) continue;
        if (ins.op == .param and ins.imm_i64 >= 0) {
            const p_idx: usize = @intCast(ins.imm_i64);
            if (p_idx < src.param_types.items.len) {
                slot_of[ins.id] = @intCast(3 + p_idx);
            }
        } else if (ins.op == .alloc_local) {
            local_slot_of[ins.id] = @intCast(layout.live_slot_types.items.len);
            try layout.live_slot_types.append(allocator, ins.ty);
        }
    }

    const markCrossLive = struct {
        fn check(
            alloc: std.mem.Allocator,
            src_fn: *const ir.FunctionIr,
            i_seg: []const u32,
            d_blk: []const ir.BlockId,
            slots: []?u16,
            lay: *CoroutineStateLayout,
            use_seg: u32,
            use_blk: ir.BlockId,
            operand: ir.ValueId,
        ) !void {
            if (operand == ir.NONE_VAL or operand >= src_fn.insts.items.len) return;
            if (slots[operand] != null) return;
            const def_ins = src_fn.insts.items[operand];
            if (def_ins.dead or def_ins.op == .param or def_ins.op == .alloc_local) return;
            // Spill whenever an SSA value crosses either a suspend segment OR a CFG block boundary
            // so per-block reloads always satisfy SSA dominance (including loops & branches)!
            if (i_seg[operand] != use_seg or d_blk[operand] != use_blk) {
                slots[operand] = @intCast(lay.live_slot_types.items.len);
                try lay.live_slot_types.append(alloc, def_ins.ty);
            }
        }
    }.check;

    for (src.blocks.items, 0..) |blk, bi| {
        if (blk.is_dead) continue;
        const use_blk: ir.BlockId = @intCast(bi);
        for (blk.insts.items) |iid| {
            const ins = src.insts.items[iid];
            if (ins.dead) continue;
            // `coro_suspend` reads its awaited operand in the segment BEFORE suspending (`inst_seg[iid] - 1`).
            const use_seg: u32 = if (ins.op == .coro_suspend and inst_seg[iid] > 0) inst_seg[iid] - 1 else inst_seg[iid];
            try markCrossLive(allocator, src, inst_seg, def_block, slot_of, &layout, use_seg, use_blk, ins.a);
            try markCrossLive(allocator, src, inst_seg, def_block, slot_of, &layout, use_seg, use_blk, ins.b);
            try markCrossLive(allocator, src, inst_seg, def_block, slot_of, &layout, use_seg, use_blk, ins.c);
            for (src.argSlice(ins)) |arg_v| {
                try markCrossLive(allocator, src, inst_seg, def_block, slot_of, &layout, use_seg, use_blk, arg_v);
            }
        }
    }

    var is_generator = src.is_generator;
    if (!is_generator) {
        for (suspend_insts.items) |sid| {
            if (src.insts.items[sid].imm_i64 == 1) {
                is_generator = true;
                break;
            }
        }
    }

    // 3. Build `<name>__resume(rt_p, state_p, val_p, is_throw_p)`.
    const resume_name = try std.fmt.allocPrint(allocator, "{s}__resume", .{src.name});
    defer allocator.free(resume_name);
    var rf = try ir.FunctionIr.init(allocator, resume_name, .void_t);
    errdefer rf.deinit();
    try rf.param_types.appendSlice(allocator, &.{ .raw_ptr_t, .raw_ptr_t, .nanbox_t, .bool_t });

    const entry = try rf.addBlock();
    const rt_p = try rf.emit(entry, .{ .id = 0, .op = .param, .ty = .raw_ptr_t, .imm_i64 = 0 });
    const state_p = try rf.emit(entry, .{ .id = 0, .op = .param, .ty = .raw_ptr_t, .imm_i64 = 1 });
    const val_p = try rf.emit(entry, .{ .id = 0, .op = .param, .ty = .nanbox_t, .imm_i64 = 2 });
    const is_throw_p = try rf.emit(entry, .{ .id = 0, .op = .param, .ty = .bool_t, .imm_i64 = 3 });
    const state_id_v = try rf.emit(entry, .{
        .id = 0,
        .op = .load_field,
        .ty = .i64_t,
        .a = state_p,
        .slot_index = 0,
    });

    const throw_dispatch_bb = try rf.addBlock();
    const reject_bb = try rf.addBlock();
    const dispatch_bb = try rf.addBlock();
    _ = try rf.emit(entry, .{
        .id = 0,
        .op = .br_if,
        .ty = .void_t,
        .a = is_throw_p,
        .target_block = throw_dispatch_bb,
        .else_block = dispatch_bb,
    });

    var state_blocks = try allocator.alloc(ir.BlockId, num_states);
    defer allocator.free(state_blocks);
    for (0..num_states) |si| {
        state_blocks[si] = try rf.addBlock();
    }
    const done_bb = try rf.addBlock();

    // Rejection / uncaught throw path: mark state terminal (-1) and reject outer promise (async)
    // or record thrown value in slot 1 (generator).
    const reject_sym = try rf.internSymbol("__home_rt_promise_reject");
    {
        const term_id = try rf.emit(reject_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
        _ = try rf.emit(reject_bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = term_id, .slot_index = 0 });
        if (is_generator) {
            _ = try rf.emit(reject_bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = val_p, .slot_index = 1 });
        } else {
            const prom = try rf.emit(reject_bb, .{ .id = 0, .op = .load_field, .ty = .raw_ptr_t, .a = state_p, .slot_index = 1 });
            const rargs = try rf.emitCallArgs(&.{ rt_p, prom, val_p });
            _ = try rf.emit(reject_bb, .{
                .id = 0,
                .op = .call_static,
                .ty = .void_t,
                .symbol = reject_sym,
                .args_start = rargs.start,
                .args_len = rargs.len,
            });
        }
        _ = try rf.emit(reject_bb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
    }

    // Emit normal state dispatch chain starting from dispatch_bb.
    var cur_dispatch = dispatch_bb;
    for (0..num_states) |si| {
        const c_idx = try rf.emit(cur_dispatch, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(si) });
        const cmp = try rf.emit(cur_dispatch, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = state_id_v, .b = c_idx });
        const next_dispatch = if (si + 1 < num_states) try rf.addBlock() else done_bb;
        _ = try rf.emit(cur_dispatch, .{
            .id = 0,
            .op = .br_if,
            .ty = .void_t,
            .a = cmp,
            .target_block = state_blocks[si],
            .else_block = next_dispatch,
        });
        cur_dispatch = next_dispatch;
    }

    // 4. Lower each state segment's real instructions, spilling/reloading cross-suspend values
    //    and emitting `__home_rt_await_attach_val` (async) or yield store (generator) at suspends.
    const attach_sym = try rf.internSymbol("__home_rt_await_attach_val");
    const resolve_sym = try rf.internSymbol("__home_rt_promise_resolve");

    // Pre-allocate cloned intra-segment blocks for any source block that starts a new CFG block
    // within a segment (after the first block of that segment).
    const src_block_to_rf = try allocator.alloc(?ir.BlockId, src.blocks.items.len);
    defer allocator.free(src_block_to_rf);
    @memset(src_block_to_rf, null);

    var seg_first_block_assigned = try allocator.alloc(bool, num_states);
    defer allocator.free(seg_first_block_assigned);
    @memset(seg_first_block_assigned, false);

    {
        var scan_seg: u32 = 0;
        for (src.blocks.items, 0..) |blk, bi| {
            if (blk.is_dead) continue;
            if (!seg_first_block_assigned[scan_seg]) {
                src_block_to_rf[bi] = state_blocks[scan_seg];
                seg_first_block_assigned[scan_seg] = true;
            } else {
                src_block_to_rf[bi] = try rf.addBlock();
            }
            for (blk.insts.items) |iid| {
                const ins = src.insts.items[iid];
                if (!ins.dead and ins.op == .coro_suspend) {
                    scan_seg += 1;
                    seg_first_block_assigned[scan_seg] = true;
                }
            }
        }
    }

    // Emit per-state throw dispatch so rejected awaits inside `try { await p; } catch (e) { ... }`
    // branch directly into the enclosing `catch_block` instead of unconditionally rejecting the outer promise.
    {
        var cur_throw_bb = throw_dispatch_bb;
        for (suspend_insts.items, 0..) |sid, si| {
            const s_ins = src.insts.items[sid];
            const mapped_cb = if (s_ins.catch_block) |cb|
                (if (cb < src_block_to_rf.len) src_block_to_rf[cb] else null)
            else
                null;
            if (mapped_cb) |cb| {
                const resume_state_id: i64 = @intCast(si + 1);
                const c_idx = try rf.emit(cur_throw_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = resume_state_id });
                const cmp = try rf.emit(cur_throw_bb, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = state_id_v, .b = c_idx });
                const throw_hit_bb = try rf.addBlock();
                const next_throw_bb = try rf.addBlock();
                _ = try rf.emit(cur_throw_bb, .{
                    .id = 0,
                    .op = .br_if,
                    .ty = .void_t,
                    .a = cmp,
                    .target_block = throw_hit_bb,
                    .else_block = next_throw_bb,
                });
                _ = try rf.emit(throw_hit_bb, .{
                    .id = 0,
                    .op = .throw_exc,
                    .ty = .void_t,
                    .a = val_p,
                    .catch_block = cb,
                });
                cur_throw_bb = next_throw_bb;
            }
        }
        _ = try rf.emit(cur_throw_bb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = reject_bb });
    }

    const val_map = try allocator.alloc(ir.ValueId, n_insts);
    defer allocator.free(val_map);
    @memset(val_map, ir.NONE_VAL);

    const Helper = struct {
        fn resolveOp(
            rf_fn: *ir.FunctionIr,
            src_fn: *const ir.FunctionIr,
            cur_bb: ir.BlockId,
            st_ptr: ir.ValueId,
            slots: []const ?u16,
            vmap: []ir.ValueId,
            orig_v: ir.ValueId,
        ) !ir.ValueId {
            if (orig_v == ir.NONE_VAL or orig_v >= src_fn.insts.items.len) return ir.NONE_VAL;
            if (vmap[orig_v] != ir.NONE_VAL) return vmap[orig_v];
            if (slots[orig_v]) |sl| {
                const ty = src_fn.insts.items[orig_v].ty;
                const loaded = try rf_fn.emit(cur_bb, .{
                    .id = 0,
                    .op = .load_field,
                    .ty = ty,
                    .a = st_ptr,
                    .slot_index = sl,
                });
                vmap[orig_v] = loaded;
                return loaded;
            }
            return ir.NONE_VAL;
        }
    };

    var cur_emit_seg: u32 = 0;
    var tmp_args: std.ArrayListUnmanaged(ir.ValueId) = .empty;
    defer tmp_args.deinit(allocator);

    for (src.blocks.items, 0..) |blk, bi| {
        if (blk.is_dead) continue;
        var cur_bb = src_block_to_rf[bi] orelse state_blocks[cur_emit_seg];
        // Reset per-block SSA value map at every CFG block boundary so `load_field` values
        // emitted in one branch are never reused in a sibling block it does not dominate!
        @memset(val_map, ir.NONE_VAL);
        if (cur_emit_seg > 0 and cur_bb == state_blocks[cur_emit_seg]) {
            val_map[suspend_insts.items[cur_emit_seg - 1]] = val_p;
        }

        for (blk.insts.items) |iid| {
            const ins = src.insts.items[iid];
            if (ins.dead) continue;
            if (ins.op == .param or ins.op == .alloc_local) continue;

            if (ins.op == .load_local) {
                if (ins.a < n_insts) {
                    if (local_slot_of[ins.a]) |lslot| {
                        const new_id = try rf.emit(cur_bb, .{
                            .id = 0,
                            .op = .load_field,
                            .ty = ins.ty,
                            .a = state_p,
                            .slot_index = lslot,
                        });
                        val_map[iid] = new_id;
                        if (slot_of[iid]) |sl| {
                            _ = try rf.emit(cur_bb, .{
                                .id = 0,
                                .op = .store_field,
                                .ty = .void_t,
                                .a = state_p,
                                .b = new_id,
                                .slot_index = sl,
                            });
                        }
                        continue;
                    }
                }
            }

            if (ins.op == .store_local) {
                if (ins.a < n_insts) {
                    if (local_slot_of[ins.a]) |lslot| {
                        const val_v = try Helper.resolveOp(&rf, src, cur_bb, state_p, slot_of, val_map, ins.b);
                        _ = try rf.emit(cur_bb, .{
                            .id = 0,
                            .op = .store_field,
                            .ty = .void_t,
                            .a = state_p,
                            .b = val_v,
                            .slot_index = lslot,
                        });
                        continue;
                    }
                }
            }

            if (ins.op == .coro_suspend) {
                const awaited = if (ins.a != ir.NONE_VAL)
                    try Helper.resolveOp(&rf, src, cur_bb, state_p, slot_of, val_map, ins.a)
                else
                    val_p;
                const next_id = try rf.emit(cur_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(cur_emit_seg + 1) });
                _ = try rf.emit(cur_bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = next_id, .slot_index = 0 });
                if (ins.imm_i64 == 1 or is_generator) {
                    // Generator `yield`: store yielded value into state slot 1 and suspend back to caller.
                    _ = try rf.emit(cur_bb, .{
                        .id = 0,
                        .op = .store_field,
                        .ty = .void_t,
                        .a = state_p,
                        .b = if (awaited != ir.NONE_VAL) awaited else val_p,
                        .slot_index = 1,
                    });
                } else {
                    const resume_fn_p = try rf.emit(cur_bb, .{ .id = 0, .op = .load_field, .ty = .raw_ptr_t, .a = state_p, .slot_index = 2 });
                    // NaN-box-safe 4-arg C ABI: __home_rt_await_attach_val(rt, awaited_val, resume_fn, state_ptr)
                    const args = try rf.emitCallArgs(&.{ rt_p, if (awaited != ir.NONE_VAL) awaited else val_p, resume_fn_p, state_p });
                    _ = try rf.emit(cur_bb, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .void_t,
                        .symbol = attach_sym,
                        .args_start = args.start,
                        .args_len = args.len,
                    });
                }
                _ = try rf.emit(cur_bb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });

                // Switch to the continuation state block and reset per-segment SSA value cache!
                cur_emit_seg += 1;
                cur_bb = state_blocks[cur_emit_seg];
                @memset(val_map, ir.NONE_VAL);
                val_map[iid] = val_p;
                // If this suspend's result itself is live across a later suspend, spill it immediately.
                if (slot_of[iid]) |sl| {
                    _ = try rf.emit(cur_bb, .{
                        .id = 0,
                        .op = .store_field,
                        .ty = .void_t,
                        .a = state_p,
                        .b = val_p,
                        .slot_index = sl,
                    });
                }
                continue;
            }

            if (ins.op == .ret) {
                const ret_v = if (ins.a != ir.NONE_VAL)
                    try Helper.resolveOp(&rf, src, cur_bb, state_p, slot_of, val_map, ins.a)
                else
                    val_p;
                const term_id = try rf.emit(cur_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
                _ = try rf.emit(cur_bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = term_id, .slot_index = 0 });
                if (is_generator) {
                    _ = try rf.emit(cur_bb, .{
                        .id = 0,
                        .op = .store_field,
                        .ty = .void_t,
                        .a = state_p,
                        .b = if (ret_v != ir.NONE_VAL) ret_v else val_p,
                        .slot_index = 1,
                    });
                } else {
                    const prom = try rf.emit(cur_bb, .{ .id = 0, .op = .load_field, .ty = .raw_ptr_t, .a = state_p, .slot_index = 1 });
                    const rargs = try rf.emitCallArgs(&.{ rt_p, prom, if (ret_v != ir.NONE_VAL) ret_v else val_p });
                    _ = try rf.emit(cur_bb, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .void_t,
                        .symbol = resolve_sym,
                        .args_start = rargs.start,
                        .args_len = rargs.len,
                    });
                }
                _ = try rf.emit(cur_bb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
                continue;
            }

            // Clone real instruction with remapped operands, call arguments, symbols, and branch targets.
            var cloned = ins;
            cloned.id = 0;
            cloned.a = try Helper.resolveOp(&rf, src, cur_bb, state_p, slot_of, val_map, ins.a);
            cloned.b = try Helper.resolveOp(&rf, src, cur_bb, state_p, slot_of, val_map, ins.b);
            cloned.c = try Helper.resolveOp(&rf, src, cur_bb, state_p, slot_of, val_map, ins.c);
            if (ins.symbol) |sym| {
                cloned.symbol = try rf.internSymbol(sym);
            }
            if (ins.args_len > 0) {
                tmp_args.clearRetainingCapacity();
                for (src.argSlice(ins)) |av| {
                    try tmp_args.append(allocator, try Helper.resolveOp(&rf, src, cur_bb, state_p, slot_of, val_map, av));
                }
                const ca = try rf.emitCallArgs(tmp_args.items);
                cloned.args_start = ca.start;
                cloned.args_len = ca.len;
            }
            if (ins.op == .br) {
                cloned.target_block = if (ins.target_block < src_block_to_rf.len)
                    (src_block_to_rf[ins.target_block] orelse done_bb)
                else
                    done_bb;
            } else if (ins.op == .br_if) {
                cloned.target_block = if (ins.target_block < src_block_to_rf.len)
                    (src_block_to_rf[ins.target_block] orelse done_bb)
                else
                    done_bb;
                cloned.else_block = if (ins.else_block < src_block_to_rf.len)
                    (src_block_to_rf[ins.else_block] orelse done_bb)
                else
                    done_bb;
            }
            if (ins.catch_block) |cb| {
                cloned.catch_block = if (cb < src_block_to_rf.len) src_block_to_rf[cb] else null;
            }

            const new_id = try rf.emit(cur_bb, cloned);
            val_map[iid] = new_id;
            if (slot_of[iid]) |sl| {
                _ = try rf.emit(cur_bb, .{
                    .id = 0,
                    .op = .store_field,
                    .ty = .void_t,
                    .a = state_p,
                    .b = new_id,
                    .slot_index = sl,
                });
            }
        }
    }

    // Ensure every live block (state blocks and cloned intra-segment blocks) has a valid terminator.
    for (rf.blocks.items, 0..) |blk, bi| {
        if (blk.is_dead) continue;
        const sb: ir.BlockId = @intCast(bi);
        if (sb == done_bb) continue;
        if (!isBlockTerminated(&rf, sb)) {
            const term_id = try rf.emit(sb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
            _ = try rf.emit(sb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = term_id, .slot_index = 0 });
            if (is_generator) {
                const undef_v = try rf.emit(sb, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                _ = try rf.emit(sb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = undef_v, .slot_index = 1 });
            } else {
                const prom = try rf.emit(sb, .{ .id = 0, .op = .load_field, .ty = .raw_ptr_t, .a = state_p, .slot_index = 1 });
                const rargs = try rf.emitCallArgs(&.{ rt_p, prom, val_p });
                _ = try rf.emit(sb, .{
                    .id = 0,
                    .op = .call_static,
                    .ty = .void_t,
                    .symbol = resolve_sym,
                    .args_start = rargs.start,
                    .args_len = rargs.len,
                });
            }
            _ = try rf.emit(sb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
        }
    }
    _ = try rf.emit(done_bb, .{ .id = 0, .op = .ret, .ty = .void_t });

    try ir.verifyFunction(&rf);
    return .{
        .state_layout = layout,
        .resume_fn = rf,
    };
}

/// Build the async/generator caller entry trampoline that replaces the original `FunctionIr`:
/// allocates the coroutine state frame + result promise, initializes `state_id = 0`, promise,
/// `resume_fn`, and incoming parameters, invokes `<fn>__resume(0, state, undef, false)`, and returns the promise.
fn buildCoroutineEntryTrampoline(
    allocator: std.mem.Allocator,
    orig: *const ir.FunctionIr,
    layout: *const CoroutineStateLayout,
    resume_sym_name: []const u8,
) !ir.FunctionIr {
    var entry_fn = try ir.FunctionIr.init(allocator, orig.name, .raw_ptr_t);
    errdefer entry_fn.deinit();
    entry_fn.is_async = false;
    entry_fn.is_generator = false;
    try entry_fn.param_types.appendSlice(allocator, orig.param_types.items);

    const bb = try entry_fn.addBlock();
    var param_vals = try allocator.alloc(ir.ValueId, orig.param_types.items.len);
    defer allocator.free(param_vals);
    for (orig.param_types.items, 0..) |pt, pi| {
        param_vals[pi] = try entry_fn.emit(bb, .{ .id = 0, .op = .param, .ty = pt, .imm_i64 = @intCast(pi) });
    }

    const state_p = try entry_fn.emit(bb, .{ .id = 0, .op = .alloc_aot_obj, .ty = .raw_ptr_t, .imm_i64 = @intCast(layout.live_slot_types.items.len) });
    const prom_sym = try entry_fn.internSymbol("__home_rt_promise_new_simple");
    const prom_p = try entry_fn.emit(bb, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = prom_sym });
    const zero_v = try entry_fn.emit(bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const resume_sym = try entry_fn.internSymbol(resume_sym_name);
    const resume_fn_clo = try entry_fn.emit(bb, .{ .id = 0, .op = .alloc_closure, .ty = .raw_ptr_t, .symbol = resume_sym });
    const resume_fn_ptr = try entry_fn.emit(bb, .{ .id = 0, .op = .load_closure_fn, .ty = .raw_ptr_t, .a = resume_fn_clo });

    _ = try entry_fn.emit(bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = zero_v, .slot_index = 0 });
    _ = try entry_fn.emit(bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = prom_p, .slot_index = 1 });
    _ = try entry_fn.emit(bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = resume_fn_ptr, .slot_index = 2 });
    for (param_vals, 0..) |pv, pi| {
        _ = try entry_fn.emit(bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = pv, .slot_index = @intCast(3 + pi) });
    }

    var is_generator = orig.is_generator;
    for (orig.insts.items) |ins| {
        if (!ins.dead and ins.op == .coro_suspend and ins.imm_i64 == 1) {
            is_generator = true;
            break;
        }
    }

    if (is_generator) {
        const gen_sym = try entry_fn.internSymbol("__home_rt_gen_new");
        const gen_args = try entry_fn.emitCallArgs(&.{ state_p, resume_fn_ptr });
        const gen_p = try entry_fn.emit(bb, .{
            .id = 0,
            .op = .call_static,
            .ty = .raw_ptr_t,
            .symbol = gen_sym,
            .args_start = gen_args.start,
            .args_len = gen_args.len,
        });
        _ = try entry_fn.emit(bb, .{ .id = 0, .op = .ret, .ty = .void_t, .a = gen_p });
    } else {
        const rt_sym = try entry_fn.internSymbol("__home_rt_default_runtime");
        const rt_p = try entry_fn.emit(bb, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = rt_sym });
        const undef_v = try entry_fn.emit(bb, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
        const false_v = try entry_fn.emit(bb, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
        const call_args = try entry_fn.emitCallArgs(&.{ rt_p, state_p, undef_v, false_v });
        _ = try entry_fn.emit(bb, .{
            .id = 0,
            .op = .call_static,
            .ty = .void_t,
            .symbol = resume_sym,
            .args_start = call_args.start,
            .args_len = call_args.len,
        });
        _ = try entry_fn.emit(bb, .{ .id = 0, .op = .ret, .ty = .void_t, .a = prom_p });
    }
    try ir.verifyFunction(&entry_fn);
    return entry_fn;
}

/// Scan `mod` for functions containing `coro_suspend` points, lower each to a stackless
/// `<fn>__resume` state machine, rewrite the original entry function into a coroutine trampoline
/// (eliminating all raw `.coro_suspend` ops), and append `<fn>__resume` to `mod.functions`.
pub fn lowerModuleCoroutines(allocator: std.mem.Allocator, mod: *ir.ModuleIr) !usize {
    const orig_len = mod.functions.items.len;
    var lowered: usize = 0;
    for (0..orig_len) |fi| {
        const f = &mod.functions.items[fi];
        var has_suspend = false;
        for (f.insts.items) |ins| {
            if (!ins.dead and ins.op == .coro_suspend) {
                has_suspend = true;
                break;
            }
        }
        if (!has_suspend) continue;
        var committed = false;
        var res = try lowerCoroutine(allocator, f);
        defer res.state_layout.deinit(allocator);
        errdefer if (!committed) res.resume_fn.deinit();
        var trampoline = try buildCoroutineEntryTrampoline(allocator, f, &res.state_layout, res.resume_fn.name);
        errdefer if (!committed) trampoline.deinit();
        try mod.functions.ensureUnusedCapacity(allocator, 1);
        f.deinit();
        mod.functions.items[fi] = trampoline;
        mod.functions.appendAssumeCapacity(res.resume_fn);
        committed = true;
        lowered += 1;
    }
    return lowered;
}

test "lowerCoroutine transforms async function with 2 await points into verified stackless state machine (#1085)" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "fetchAndSum", .nanbox_t);
    defer f.deinit();
    f.is_async = true;
    try f.param_types.append(testing.allocator, .nanbox_t);

    const bb0 = try f.addBlock();
    const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .nanbox_t, .imm_i64 = 0 });
    const a1 = try f.emit(bb0, .{ .id = 0, .op = .coro_suspend, .ty = .nanbox_t, .a = p0 });
    const a2 = try f.emit(bb0, .{ .id = 0, .op = .coro_suspend, .ty = .nanbox_t, .a = a1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = a2 });

    var res = try lowerCoroutine(testing.allocator, &f);
    defer res.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 2), res.state_layout.suspend_count);
    try testing.expectEqualStrings("fetchAndSum__resume", res.resume_fn.name);
    // Slot 0 (i64), Slot 1 (raw_ptr promise), Slot 2 (raw_ptr resume_fn) are unboxed -> low 3 bits = 0b111;
    // Slot 3 (nanbox param) = 0 (GC-traced)!
    try testing.expectEqual(@as(u64, 0b111), res.state_layout.unboxedBitmap());

    // Verify rejection path and 4-arg NaN-box-safe __home_rt_await_attach_val ABI are both emitted!
    var saw_reject = false;
    var attach_count: usize = 0;
    for (res.resume_fn.insts.items) |ins| {
        if (ins.dead or ins.op != .call_static) continue;
        if (ins.symbol) |sym| {
            if (std.mem.eql(u8, sym, "__home_rt_promise_reject")) {
                saw_reject = true;
                try testing.expectEqual(@as(u16, 3), ins.args_len);
            } else if (std.mem.eql(u8, sym, "__home_rt_await_attach_val")) {
                attach_count += 1;
                try testing.expectEqual(@as(u16, 4), ins.args_len);
            }
        }
    }
    try testing.expect(saw_reject);
    try testing.expectEqual(@as(usize, 2), attach_count);
    try ir.verifyFunction(&res.resume_fn);
}

test "lowerCoroutine Wave 12B: preserves real body arithmetic and spills/reloads cross-suspend live values" {
    const testing = std.testing;
    // async function compute(x: i64): i64 {
    //   const doubled = x + x;          // defined in seg 0, live across BOTH awaits!
    //   const a = await doubled;        // suspend 0 (result `a` live across suspend 1!)
    //   const mid = a + doubled;        // seg 1 arithmetic
    //   const b = await mid;            // suspend 1
    //   return a + b + doubled;         // seg 2 arithmetic
    // }
    var f = try ir.FunctionIr.init(testing.allocator, "compute", .i64_t);
    defer f.deinit();
    f.is_async = true;
    try f.param_types.append(testing.allocator, .i64_t);

    const bb0 = try f.addBlock();
    const x = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const doubled = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = x });
    const a = try f.emit(bb0, .{ .id = 0, .op = .coro_suspend, .ty = .i64_t, .a = doubled });
    const mid = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a, .b = doubled });
    const b = try f.emit(bb0, .{ .id = 0, .op = .coro_suspend, .ty = .i64_t, .a = mid });
    const ab = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a, .b = b });
    const total = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ab, .b = doubled });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = total });

    var res = try lowerCoroutine(testing.allocator, &f);
    defer res.deinit(testing.allocator);

    // Header (3) + param x (1) + cross-suspend live values (`doubled`, `a`) (2) = 6 slots!
    try testing.expectEqual(@as(usize, 6), res.state_layout.live_slot_types.items.len);
    // All 6 slots are unboxed scalars/raw pointers -> low 6 bits = 0b111111!
    try testing.expectEqual(@as(u64, 0b111111), res.state_layout.unboxedBitmap());

    // All 4 `add_i64` body ops MUST be preserved in the lowered resume function, and cross-suspend
    // slots 4 & 5 MUST be stored before suspend and reloaded after suspend!
    var add_count: usize = 0;
    var saw_spill_slot4 = false;
    var saw_reload_slot4 = false;
    var saw_spill_slot5 = false;
    var saw_reload_slot5 = false;
    for (res.resume_fn.insts.items) |ins| {
        if (ins.dead) continue;
        if (ins.op == .add_i64) add_count += 1;
        if (ins.op == .store_field and ins.slot_index == 4) saw_spill_slot4 = true;
        if (ins.op == .load_field and ins.slot_index == 4) saw_reload_slot4 = true;
        if (ins.op == .store_field and ins.slot_index == 5) saw_spill_slot5 = true;
        if (ins.op == .load_field and ins.slot_index == 5) saw_reload_slot5 = true;
    }
    try testing.expectEqual(@as(usize, 4), add_count);
    try testing.expect(saw_spill_slot4 and saw_reload_slot4);
    try testing.expect(saw_spill_slot5 and saw_reload_slot5);
    try ir.verifyFunction(&res.resume_fn);
}

test "lowerModuleCoroutines Wave 13A: rewrites entry function into trampoline with zero remaining coro_suspend ops" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "fetchVal", .i64_t);
    f.is_async = true;
    try f.param_types.append(testing.allocator, .i64_t);
    const bb0 = try f.addBlock();
    const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const a1 = try f.emit(bb0, .{ .id = 0, .op = .coro_suspend, .ty = .i64_t, .a = p0 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = a1 });
    try mod.functions.append(testing.allocator, f);

    const lowered = try lowerModuleCoroutines(testing.allocator, &mod);
    try testing.expectEqual(@as(usize, 1), lowered);
    try testing.expectEqual(@as(usize, 2), mod.functions.items.len);
    try testing.expectEqualStrings("fetchVal", mod.functions.items[0].name);
    try testing.expectEqualStrings("fetchVal__resume", mod.functions.items[1].name);
    for (mod.functions.items) |*mf| {
        for (mf.insts.items) |ins| {
            try testing.expect(ins.dead or ins.op != .coro_suspend);
        }
    }
    try mod.verify();
}
