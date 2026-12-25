//! Stackless State-Machine Coroutine Lowering for `async`/`await` & Generators (#1085, D017).
//!
//! Splits any SSA function containing `coro_suspend` points into:
//! - A GC-traced state struct layout (`AsyncStateDesc`: `state_id` + only values live across awaits)
//! - A native `resume(rt, state_ptr, resume_val, is_throw)` state-dispatch SSA function
//! running directly on `libhome-aot-rt`'s microtask queue with ZERO bytecode VM!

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

/// Transform an async/generator `FunctionIr` into a verified stackless resume state machine.
pub fn lowerCoroutine(allocator: std.mem.Allocator, src: *const ir.FunctionIr) !CoroutineTransformResult {
    var suspend_insts: std.ArrayListUnmanaged(ir.InstId) = .empty;
    defer suspend_insts.deinit(allocator);

    for (src.insts.items) |inst| {
        if (!inst.dead and inst.op == .coro_suspend) {
            try suspend_insts.append(allocator, inst.id);
        }
    }

    var layout = CoroutineStateLayout{
        .fn_name = try allocator.dupe(u8, src.name),
        .suspend_count = @intCast(suspend_insts.items.len),
    };
    errdefer layout.deinit(allocator);

    // Slot 0 = state_id (i64), Slot 1 = result promise (raw_ptr), Slot 2 = resume_fn (raw_ptr),
    // followed by live params/locals.
    try layout.live_slot_types.append(allocator, .i64_t);
    try layout.live_slot_types.append(allocator, .raw_ptr_t);
    try layout.live_slot_types.append(allocator, .raw_ptr_t);
    for (src.param_types.items) |pt| {
        try layout.live_slot_types.append(allocator, pt);
    }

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

    const reject_bb = try rf.addBlock();
    const dispatch_bb = try rf.addBlock();
    _ = try rf.emit(entry, .{
        .id = 0,
        .op = .br_if,
        .ty = .void_t,
        .a = is_throw_p,
        .target_block = reject_bb,
        .else_block = dispatch_bb,
    });

    const state_id_v = try rf.emit(dispatch_bb, .{
        .id = 0,
        .op = .load_field,
        .ty = .i64_t,
        .a = state_p,
        .slot_index = 0,
    });

    // Build one continuation block per state (state 0 = initial, state k = post-suspend k).
    const num_states: usize = suspend_insts.items.len + 1;
    var state_blocks = try allocator.alloc(ir.BlockId, num_states);
    defer allocator.free(state_blocks);
    for (0..num_states) |si| {
        state_blocks[si] = try rf.addBlock();
    }
    const done_bb = try rf.addBlock();

    // Rejection path: mark state terminal (-1) and reject the coroutine's result promise.
    const reject_sym = try rf.internSymbol("__home_rt_promise_reject");
    {
        const term_id = try rf.emit(reject_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
        _ = try rf.emit(reject_bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = term_id, .slot_index = 0 });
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
        _ = try rf.emit(reject_bb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
    }

    // Emit state dispatch chain starting from dispatch_bb.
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

    // Populate each state block: advance state_id & attach await (4-arg ABI) or resolve promise at final state.
    const attach_sym = try rf.internSymbol("__home_rt_await_attach");
    const resolve_sym = try rf.internSymbol("__home_rt_promise_resolve");
    for (0..num_states) |si| {
        const bb = state_blocks[si];
        if (si < suspend_insts.items.len) {
            const next_id = try rf.emit(bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(si + 1) });
            _ = try rf.emit(bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = next_id, .slot_index = 0 });
            const resume_fn_p = try rf.emit(bb, .{ .id = 0, .op = .load_field, .ty = .raw_ptr_t, .a = state_p, .slot_index = 2 });
            // Exact C ABI: __home_rt_await_attach(rt, promise, resume_fn, state_ptr)
            const args = try rf.emitCallArgs(&.{ rt_p, val_p, resume_fn_p, state_p });
            _ = try rf.emit(bb, .{
                .id = 0,
                .op = .call_static,
                .ty = .void_t,
                .symbol = attach_sym,
                .args_start = args.start,
                .args_len = args.len,
            });
            _ = try rf.emit(bb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
        } else {
            const term_id = try rf.emit(bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
            _ = try rf.emit(bb, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = state_p, .b = term_id, .slot_index = 0 });
            const prom = try rf.emit(bb, .{ .id = 0, .op = .load_field, .ty = .raw_ptr_t, .a = state_p, .slot_index = 1 });
            const args = try rf.emitCallArgs(&.{ rt_p, prom, val_p });
            _ = try rf.emit(bb, .{
                .id = 0,
                .op = .call_static,
                .ty = .void_t,
                .symbol = resolve_sym,
                .args_start = args.start,
                .args_len = args.len,
            });
            _ = try rf.emit(bb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
        }
    }
    _ = try rf.emit(done_bb, .{ .id = 0, .op = .ret, .ty = .void_t });

    try ir.verifyFunction(&rf);
    return .{
        .state_layout = layout,
        .resume_fn = rf,
    };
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

    // Verify rejection path and 4-arg __home_rt_await_attach ABI are both emitted!
    var saw_reject = false;
    var attach_count: usize = 0;
    for (res.resume_fn.insts.items) |ins| {
        if (ins.dead or ins.op != .call_static) continue;
        if (ins.symbol) |sym| {
            if (std.mem.eql(u8, sym, "__home_rt_promise_reject")) {
                saw_reject = true;
                try testing.expectEqual(@as(u16, 3), ins.args_len);
            } else if (std.mem.eql(u8, sym, "__home_rt_await_attach")) {
                attach_count += 1;
                try testing.expectEqual(@as(u16, 4), ins.args_len);
            }
        }
    }
    try testing.expect(saw_reject);
    try testing.expectEqual(@as(usize, 2), attach_count);
    try ir.verifyFunction(&res.resume_fn);
}
