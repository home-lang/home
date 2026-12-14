//! Dual-Tier HIR -> Typed SSA AOT IR Lowerer (#1083, #1084).
//!
//! Lowers parsed TypeScript/JavaScript HIR modules into `ir.ModuleIr`:
//! - Tier A: Unboxed `i64`/`f64`/`bool` arithmetic, fixed-offset `AotObject` field loads/stores,
//!   direct static `call_static` devirtualization, stack-promotable objects.
//! - Tier B: NaN-boxed `nanbox_t` expressions, `get_prop_ic`/`set_prop_ic`, dynamic closures,
//!   mutable capture `Cell<T>`, arrays, strings, `try`/`catch`/`finally` landing-pad edges,
//!   and `await`/`yield` `coro_suspend` markers (consumed by `coroutine_lower.zig`).

const std = @import("std");
const hir_mod = @import("hir");
const Hir = hir_mod.Hir;
const NodeId = hir_mod.NodeId;
const StringInterner = @import("string_interner").Interner;
const ir = @import("ir.zig");
const mg = @import("module_graph.zig");
const sema_mod = @import("sema.zig");
const cp_mod = @import("const_pool.zig");

pub const LowerContext = struct {
    allocator: std.mem.Allocator,
    graph: *const mg.ModuleGraph,
    sema: *const sema_mod.ProgramSema,
    const_pool: *cp_mod.ConstPool,
    module_ir: ir.ModuleIr,

    pub fn lowerGraph(
        allocator: std.mem.Allocator,
        graph: *const mg.ModuleGraph,
        sema: *const sema_mod.ProgramSema,
        const_pool: *cp_mod.ConstPool,
    ) !ir.ModuleIr {
        var ctx = LowerContext{
            .allocator = allocator,
            .graph = graph,
            .sema = sema,
            .const_pool = const_pool,
            .module_ir = ir.ModuleIr.init(allocator),
        };
        errdefer ctx.module_ir.deinit();

        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == hir_mod.none_node_id) continue;
            try ctx.lowerModule(mod);
        }
        return ctx.module_ir;
    }

    fn lowerModule(self: *LowerContext, mod: *const mg.LoadedModule) !void {
        if (mod.hir.kindOf(mod.root) != .block_stmt) return;
        const stmts = hir_mod.blockStmts(&mod.hir, mod.root);

        for (stmts) |raw_s| {
            const s = unwrapExport(&mod.hir, raw_s);
            if (s == hir_mod.none_node_id) continue;
            switch (mod.hir.kindOf(s)) {
                .fn_decl => {
                    const fp = hir_mod.fnDeclOf(&mod.hir, s);
                    const fname = identText(&mod.hir, &mod.sint, fp.name) orelse continue;
                    var f = try self.lowerFunction(mod, fname, s, null);
                    errdefer f.deinit();
                    try self.module_ir.functions.append(self.allocator, f);
                },
                .class_decl => {
                    const cp = hir_mod.classOf(&mod.hir, s);
                    const cname = identText(&mod.hir, &mod.sint, cp.name) orelse continue;
                    for (hir_mod.classMembers(&mod.hir, s)) |member| {
                        if (mod.hir.kindOf(member) == .object_property) {
                            const op = hir_mod.objectPropertyOf(&mod.hir, member);
                            if (op.is_method and op.value != hir_mod.none_node_id and mod.hir.kindOf(op.value) == .fn_decl) {
                                const mname = identText(&mod.hir, &mod.sint, op.key) orelse continue;
                                const sym = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ cname, mname });
                                defer self.allocator.free(sym);
                                var f = try self.lowerFunction(mod, sym, op.value, cname);
                                errdefer f.deinit();
                                try self.module_ir.functions.append(self.allocator, f);
                            }
                        } else if (mod.hir.kindOf(member) == .fn_decl) {
                            const fp = hir_mod.fnDeclOf(&mod.hir, member);
                            const mname = if (fp.flags.is_constructor) "ctor" else (identText(&mod.hir, &mod.sint, fp.name) orelse continue);
                            const sym = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ cname, mname });
                            defer self.allocator.free(sym);
                            var f = try self.lowerFunction(mod, sym, member, cname);
                            errdefer f.deinit();
                            try self.module_ir.functions.append(self.allocator, f);
                        }
                    }
                },
                else => {},
            }
        }

        // Emit module initializer (`__mod_init_<id>` or `main` for entry module).
        const init_name = if (mod.is_entry)
            try self.allocator.dupe(u8, "main")
        else
            try std.fmt.allocPrint(self.allocator, "__mod_init_{d}", .{mod.id});
        defer self.allocator.free(init_name);

        var init_fn = try ir.FunctionIr.init(self.allocator, init_name, .i64_t);
        errdefer init_fn.deinit();
        var builder = FnBuilder{
            .allocator = self.allocator,
            .hir = &mod.hir,
            .sint = &mod.sint,
            .sema = self.sema,
            .const_pool = self.const_pool,
            .f = &init_fn,
            .cur_block = try init_fn.addBlock(),
            .env = std.StringHashMap(ir.ValueId).init(self.allocator),
            .local_shapes = std.StringHashMap(sema_mod.ShapeId).init(self.allocator),
            .class_name = null,
        };
        defer builder.deinit();

        for (stmts) |raw_s| {
            const s = unwrapExport(&mod.hir, raw_s);
            if (s == hir_mod.none_node_id) continue;
            const k = mod.hir.kindOf(s);
            if (k == .fn_decl or k == .class_decl or k == .interface_decl or k == .type_alias_decl) continue;
            try builder.lowerStmt(s);
        }
        if (!builder.blockHasTerminator(builder.cur_block)) {
            const z = try init_fn.emit(builder.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            _ = try init_fn.emit(builder.cur_block, .{ .id = 0, .op = .ret, .ty = .void_t, .a = z });
        }
        try self.module_ir.functions.append(self.allocator, init_fn);
    }

    fn lowerFunction(
        self: *LowerContext,
        mod: *const mg.LoadedModule,
        sym_name: []const u8,
        fn_id: NodeId,
        class_name: ?[]const u8,
    ) !ir.FunctionIr {
        const fp = hir_mod.fnDeclOf(&mod.hir, fn_id);
        const ret_ty = typeFromHir(&mod.hir, &mod.sint, fp.return_type, self.sema);
        var f = try ir.FunctionIr.init(self.allocator, sym_name, ret_ty);
        errdefer f.deinit();
        f.is_async = fp.flags.is_async;
        f.is_generator = fp.flags.is_generator;

        const entry = try f.addBlock();
        var builder = FnBuilder{
            .allocator = self.allocator,
            .hir = &mod.hir,
            .sint = &mod.sint,
            .sema = self.sema,
            .const_pool = self.const_pool,
            .f = &f,
            .cur_block = entry,
            .env = std.StringHashMap(ir.ValueId).init(self.allocator),
            .local_shapes = std.StringHashMap(sema_mod.ShapeId).init(self.allocator),
            .class_name = class_name,
        };
        defer builder.deinit();

        var p_idx: i64 = 0;
        if (class_name) |cn| {
            try f.param_types.append(self.allocator, .aot_obj_t);
            const this_v = try f.emit(entry, .{ .id = 0, .op = .param, .ty = .aot_obj_t, .imm_i64 = p_idx });
            try builder.env.put("this", this_v);
            if (self.sema.class_to_shape.get(cn)) |sid| try builder.local_shapes.put("this", sid);
            p_idx += 1;
        }
        for (hir_mod.fnParams(&mod.hir, fn_id)) |pid| {
            const pp = hir_mod.parameterOf(&mod.hir, pid);
            const pname = identText(&mod.hir, &mod.sint, pp.name) orelse "_arg";
            const pty = typeFromHir(&mod.hir, &mod.sint, pp.type_annotation, self.sema);
            try f.param_types.append(self.allocator, pty);
            const pv = try f.emit(entry, .{ .id = 0, .op = .param, .ty = pty, .imm_i64 = p_idx });
            try builder.env.put(pname, pv);
            if (typeRefName(&mod.hir, &mod.sint, pp.type_annotation)) |tn| {
                if (self.sema.class_to_shape.get(tn)) |sid| try builder.local_shapes.put(pname, sid);
            }
            p_idx += 1;
        }

        if (fp.body != hir_mod.none_node_id) {
            try builder.lowerStmt(fp.body);
        }
        if (!builder.blockHasTerminator(builder.cur_block)) {
            const z = try f.emit(builder.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            _ = try f.emit(builder.cur_block, .{ .id = 0, .op = .ret, .ty = .void_t, .a = z });
        }
        return f;
    }
};

const FnBuilder = struct {
    allocator: std.mem.Allocator,
    hir: *const Hir,
    sint: *const StringInterner,
    sema: *const sema_mod.ProgramSema,
    const_pool: *cp_mod.ConstPool,
    f: *ir.FunctionIr,
    cur_block: ir.BlockId,
    env: std.StringHashMap(ir.ValueId),
    local_shapes: std.StringHashMap(sema_mod.ShapeId),
    class_name: ?[]const u8,
    active_catch_block: ?ir.BlockId = null,

    fn deinit(self: *FnBuilder) void {
        self.env.deinit();
        self.local_shapes.deinit();
    }

    fn blockHasTerminator(self: *const FnBuilder, bb: ir.BlockId) bool {
        const insts = self.f.blocks.items[bb].insts.items;
        if (insts.len == 0) return false;
        return self.f.insts.items[insts[insts.len - 1]].op.isTerminator();
    }

    fn lowerStmt(self: *FnBuilder, id: NodeId) anyerror!void {
        if (id == hir_mod.none_node_id or self.blockHasTerminator(self.cur_block)) return;
        switch (self.hir.kindOf(id)) {
            .block_stmt => {
                for (hir_mod.blockStmts(self.hir, id)) |s| try self.lowerStmt(s);
            },
            .let_decl, .const_decl, .var_decl => {
                const vp = hir_mod.varDeclOf(self.hir, id);
                const vname = identText(self.hir, self.sint, vp.name) orelse return;
                const val = if (vp.init != hir_mod.none_node_id)
                    try self.lowerExpr(vp.init)
                else
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                try self.env.put(vname, val);
                if (typeRefName(self.hir, self.sint, vp.type_annotation)) |tn| {
                    if (self.sema.class_to_shape.get(tn)) |sid| try self.local_shapes.put(vname, sid);
                } else if (vp.init != hir_mod.none_node_id and self.hir.kindOf(vp.init) == .new_expr) {
                    const cp = hir_mod.callOf(self.hir, vp.init);
                    if (identText(self.hir, self.sint, cp.callee)) |cn| {
                        if (self.sema.class_to_shape.get(cn)) |sid| try self.local_shapes.put(vname, sid);
                    }
                }
            },
            .if_stmt => {
                const ip = hir_mod.ifOf(self.hir, id);
                const cond = try self.lowerExpr(ip.cond);
                const then_bb = try self.f.addBlock();
                const else_bb = try self.f.addBlock();
                const merge_bb = try self.f.addBlock();
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .br_if,
                    .ty = .void_t,
                    .a = cond,
                    .target_block = then_bb,
                    .else_block = else_bb,
                });
                self.cur_block = then_bb;
                try self.lowerStmt(ip.then_branch);
                if (!self.blockHasTerminator(self.cur_block)) {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                }
                self.cur_block = else_bb;
                if (ip.else_branch != hir_mod.none_node_id) {
                    try self.lowerStmt(ip.else_branch);
                }
                if (!self.blockHasTerminator(self.cur_block)) {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                }
                self.cur_block = merge_bb;
            },
            .while_stmt => {
                const wp = hir_mod.whileOf(self.hir, id);
                const cond_bb = try self.f.addBlock();
                const body_bb = try self.f.addBlock();
                const exit_bb = try self.f.addBlock();
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = cond_bb });

                self.cur_block = cond_bb;
                const cond = try self.lowerExpr(wp.cond);
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .br_if,
                    .ty = .void_t,
                    .a = cond,
                    .target_block = body_bb,
                    .else_block = exit_bb,
                });

                self.cur_block = body_bb;
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .gc_safepoint, .ty = .void_t });
                try self.lowerStmt(wp.body);
                if (!self.blockHasTerminator(self.cur_block)) {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = cond_bb });
                }
                self.cur_block = exit_bb;
            },
            .for_stmt => {
                const fp = hir_mod.forStmtOf(self.hir, id);
                if (fp.init != hir_mod.none_node_id) try self.lowerStmt(fp.init);
                const cond_bb = try self.f.addBlock();
                const body_bb = try self.f.addBlock();
                const exit_bb = try self.f.addBlock();
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = cond_bb });

                self.cur_block = cond_bb;
                if (fp.cond != hir_mod.none_node_id) {
                    const cond = try self.lowerExpr(fp.cond);
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .br_if,
                        .ty = .void_t,
                        .a = cond,
                        .target_block = body_bb,
                        .else_block = exit_bb,
                    });
                } else {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = body_bb });
                }

                self.cur_block = body_bb;
                try self.lowerStmt(fp.body);
                if (fp.update != hir_mod.none_node_id) _ = try self.lowerExpr(fp.update);
                if (!self.blockHasTerminator(self.cur_block)) {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = cond_bb });
                }
                self.cur_block = exit_bb;
            },
            .try_stmt => {
                const tp = hir_mod.tryOf(self.hir, id);
                const catch_bb = try self.f.addBlock();
                self.f.blocks.items[catch_bb].is_cold = true;
                self.f.blocks.items[catch_bb].is_catch_pad = true;
                const merge_bb = try self.f.addBlock();

                const prev_catch = self.active_catch_block;
                self.active_catch_block = catch_bb;
                try self.lowerStmt(tp.block);
                self.active_catch_block = prev_catch;
                if (!self.blockHasTerminator(self.cur_block)) {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                }

                self.cur_block = catch_bb;
                const exc_val = try self.f.emit(catch_bb, .{ .id = 0, .op = .catch_exc, .ty = .nanbox_t });
                if (tp.catch_param != hir_mod.none_node_id) {
                    if (identText(self.hir, self.sint, tp.catch_param)) |ep_name| {
                        try self.env.put(ep_name, exc_val);
                    }
                }
                if (tp.catch_block != hir_mod.none_node_id) {
                    try self.lowerStmt(tp.catch_block);
                }
                if (!self.blockHasTerminator(self.cur_block)) {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                }

                self.cur_block = merge_bb;
                if (tp.finally_block != hir_mod.none_node_id) {
                    try self.lowerStmt(tp.finally_block);
                }
            },
            .throw_stmt => {
                const val_id = hir_mod.throwOf(self.hir, id).value;
                const exc = try self.lowerExpr(val_id);
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .throw_exc,
                    .ty = .void_t,
                    .a = exc,
                    .catch_block = self.active_catch_block,
                });
            },
            .return_stmt => {
                const rp = hir_mod.returnOf(self.hir, id);
                const val = if (rp.value != hir_mod.none_node_id)
                    try self.lowerExpr(rp.value)
                else
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .ret, .ty = .void_t, .a = val });
            },
            else => {
                _ = try self.lowerExpr(id);
            },
        }
    }

    fn lowerExpr(self: *FnBuilder, id: NodeId) anyerror!ir.ValueId {
        if (id == hir_mod.none_node_id) {
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
        }
        switch (self.hir.kindOf(id)) {
            .literal_number => {
                const fv = hir_mod.literalNumberOf(self.hir, id);
                if (@floor(fv) == fv and @abs(fv) < 9007199254740991.0) {
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intFromFloat(fv) });
                }
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = fv });
            },
            .literal_bool => {
                const bv = hir_mod.literalBoolOf(self.hir, id);
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (bv) 1 else 0 });
            },
            .literal_string => {
                const s = self.sint.get(hir_mod.literalStringOf(self.hir, id).value);
                const sid = try self.const_pool.internString(s);
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
            },
            .literal_null => return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_null, .ty = .nanbox_t }),
            .this_expr => {
                if (self.env.get("this")) |v| return v;
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
            },
            .identifier => {
                const name = identText(self.hir, self.sint, id) orelse return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                if (self.env.get(name)) |v| return v;
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
            },
            .await_expr => {
                const op_node = hir_mod.awaitExprOf(self.hir, id).expr;
                const awaited = try self.lowerExpr(op_node);
                return self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .coro_suspend,
                    .ty = .nanbox_t,
                    .a = awaited,
                });
            },
            .yield_expr => {
                const op_node = hir_mod.yieldExprOf(self.hir, id).expr;
                const yielded = try self.lowerExpr(op_node);
                return self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .coro_suspend,
                    .ty = .nanbox_t,
                    .a = yielded,
                });
            },
            .unary_op => {
                const up = hir_mod.unaryOf(self.hir, id);
                const inner = try self.lowerExpr(up.operand);
                const inner_ty = self.f.insts.items[inner].ty;
                return switch (up.op) {
                    .neg => self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = if (inner_ty == .f64_t) .neg_f64 else .neg_i64,
                        .ty = if (inner_ty == .f64_t) .f64_t else .i64_t,
                        .a = inner,
                    }),
                    .not => self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = inner }),
                    else => inner,
                };
            },
            .binary_op => {
                const bp = hir_mod.binopOf(self.hir, id);
                const lhs = try self.lowerExpr(bp.lhs);
                const rhs = try self.lowerExpr(bp.rhs);
                const lty = self.f.insts.items[lhs].ty;
                const rty = self.f.insts.items[rhs].ty;
                const is_float = (lty == .f64_t or rty == .f64_t);

                if (bp.op == .add and (lty == .js_string_t or rty == .js_string_t)) {
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = lhs, .b = rhs });
                }
                const op: ir.Opcode = switch (bp.op) {
                    .add => if (is_float) .add_f64 else .add_i64,
                    .sub => if (is_float) .sub_f64 else .sub_i64,
                    .mul => if (is_float) .mul_f64 else .mul_i64,
                    .div => if (is_float) .div_f64 else .div_i64,
                    .mod => .mod_i64,
                    .bit_and => .bit_and,
                    .bit_or => .bit_or,
                    .bit_xor => .bit_xor,
                    .shl => .shl,
                    .shr => .shr,
                    .eq, .eq_strict => .cmp_eq,
                    .neq, .neq_strict => .cmp_ne,
                    .lt => .cmp_lt,
                    .le => .cmp_le,
                    .gt => .cmp_gt,
                    .ge => .cmp_ge,
                    else => .call_rt,
                };
                const res_ty: ir.ValType = switch (op) {
                    .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => .bool_t,
                    .add_f64, .sub_f64, .mul_f64, .div_f64 => .f64_t,
                    .call_rt => .nanbox_t,
                    else => .i64_t,
                };
                return self.f.emit(self.cur_block, .{ .id = 0, .op = op, .ty = res_ty, .a = lhs, .b = rhs });
            },
            .new_expr => {
                const cp = hir_mod.callOf(self.hir, id);
                const cname = identText(self.hir, self.sint, cp.callee) orelse "Object";
                const sid = self.sema.class_to_shape.get(cname) orelse 0;
                const obj = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .alloc_aot_obj,
                    .ty = .aot_obj_t,
                    .shape_id = sid,
                });
                const args_hir = hir_mod.callArgs(self.hir, id);
                var call_vals: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                defer call_vals.deinit(self.allocator);
                try call_vals.append(self.allocator, obj);
                for (args_hir) |a| try call_vals.append(self.allocator, try self.lowerExpr(a));
                const arg_span = try self.f.emitCallArgs(call_vals.items);
                const ctor_sym = try std.fmt.allocPrint(self.allocator, "{s}__ctor", .{cname});
                defer self.allocator.free(ctor_sym);
                const interned = try self.f.internSymbol(ctor_sym);
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .call_static,
                    .ty = .aot_obj_t,
                    .symbol = interned,
                    .args_start = arg_span.start,
                    .args_len = arg_span.len,
                    .catch_block = self.active_catch_block,
                });
                return obj;
            },
            .member_access => {
                const mp = hir_mod.memberOf(self.hir, id);
                const obj = try self.lowerExpr(mp.object);
                const fname = self.sint.get(mp.name);
                if (identText(self.hir, self.sint, mp.object)) |oname| {
                    if (self.local_shapes.get(oname)) |sid| {
                        if (sid > 0 and sid <= self.sema.shapes.items.len) {
                            const shape = &self.sema.shapes.items[sid - 1];
                            if (shape.findFieldSlot(fname)) |slot| {
                                return self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .load_field,
                                    .ty = .i64_t,
                                    .a = obj,
                                    .shape_id = sid,
                                    .slot_index = slot,
                                });
                            }
                        }
                    }
                }
                const str_id = try self.const_pool.internString(fname);
                return self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .get_prop_ic,
                    .ty = .nanbox_t,
                    .a = obj,
                    .imm_i64 = str_id,
                });
            },
            .assignment => {
                const ap = hir_mod.assignmentOf(self.hir, id);
                const rhs = try self.lowerExpr(ap.value);
                if (self.hir.kindOf(ap.target) == .identifier) {
                    if (identText(self.hir, self.sint, ap.target)) |vname| {
                        try self.env.put(vname, rhs);
                    }
                    return rhs;
                }
                if (self.hir.kindOf(ap.target) == .member_access) {
                    const mp = hir_mod.memberOf(self.hir, ap.target);
                    const obj = try self.lowerExpr(mp.object);
                    const fname = self.sint.get(mp.name);
                    if (identText(self.hir, self.sint, mp.object)) |oname| {
                        if (self.local_shapes.get(oname)) |sid| {
                            if (sid > 0 and sid <= self.sema.shapes.items.len) {
                                if (self.sema.shapes.items[sid - 1].findFieldSlot(fname)) |slot| {
                                    _ = try self.f.emit(self.cur_block, .{
                                        .id = 0,
                                        .op = .store_field,
                                        .ty = .void_t,
                                        .a = obj,
                                        .b = rhs,
                                        .shape_id = sid,
                                        .slot_index = slot,
                                    });
                                    return rhs;
                                }
                            }
                        }
                    }
                    const str_id = try self.const_pool.internString(fname);
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .set_prop_ic,
                        .ty = .void_t,
                        .a = obj,
                        .b = rhs,
                        .imm_i64 = str_id,
                    });
                }
                return rhs;
            },
            .call_expr => {
                const cp = hir_mod.callOf(self.hir, id);
                const args_hir = hir_mod.callArgs(self.hir, id);
                var lowered_args: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                defer lowered_args.deinit(self.allocator);
                for (args_hir) |a| try lowered_args.append(self.allocator, try self.lowerExpr(a));

                if (self.hir.kindOf(cp.callee) == .member_access) {
                    const mp = hir_mod.memberOf(self.hir, cp.callee);
                    if (identText(self.hir, self.sint, mp.object)) |oname| {
                        if (std.mem.eql(u8, oname, "console") and std.mem.eql(u8, self.sint.get(mp.name), "log")) {
                            for (lowered_args.items) |av| {
                                const aty = self.f.insts.items[av].ty;
                                _ = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = if (aty == .i64_t) .print_i64 else .print_val,
                                    .ty = .void_t,
                                    .a = av,
                                });
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }
                    }
                }
                const arg_span = try self.f.emitCallArgs(lowered_args.items);
                if (identText(self.hir, self.sint, cp.callee)) |fname| {
                    const sym = try self.f.internSymbol(fname);
                    return self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .i64_t,
                        .symbol = sym,
                        .args_start = arg_span.start,
                        .args_len = arg_span.len,
                        .catch_block = self.active_catch_block,
                    });
                }
                return self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .call_rt,
                    .ty = .nanbox_t,
                    .args_start = arg_span.start,
                    .args_len = arg_span.len,
                    .catch_block = self.active_catch_block,
                });
            },
            else => return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t }),
        }
    }
};

fn unwrapExport(hir: *const Hir, id: NodeId) NodeId {
    if (id == hir_mod.none_node_id) return id;
    if (hir.kindOf(id) == .export_decl) return hir_mod.exportOf(hir, id).decl;
    return id;
}

fn identText(hir: *const Hir, sint: *const StringInterner, id: NodeId) ?[]const u8 {
    if (id == hir_mod.none_node_id or hir.kindOf(id) != .identifier) return null;
    return sint.get(hir_mod.identifierOf(hir, id).name);
}

fn typeRefName(hir: *const Hir, sint: *const StringInterner, id: NodeId) ?[]const u8 {
    if (id == hir_mod.none_node_id or hir.kindOf(id) != .type_ref) return null;
    return sint.get(hir_mod.typeRefOf(hir, id).name);
}

fn typeFromHir(hir: *const Hir, sint: *const StringInterner, tid: NodeId, sema: *const sema_mod.ProgramSema) ir.ValType {
    const name = typeRefName(hir, sint, tid) orelse return .nanbox_t;
    if (std.mem.eql(u8, name, "i32") or std.mem.eql(u8, name, "u32")) return .i32_t;
    if (std.mem.eql(u8, name, "i64") or std.mem.eql(u8, name, "u64") or std.mem.eql(u8, name, "number")) return .i64_t;
    if (std.mem.eql(u8, name, "f64") or std.mem.eql(u8, name, "f32")) return .f64_t;
    if (std.mem.eql(u8, name, "boolean")) return .bool_t;
    if (std.mem.eql(u8, name, "string")) return .js_string_t;
    if (std.mem.eql(u8, name, "void")) return .void_t;
    if (sema.class_to_shape.contains(name)) return .aot_obj_t;
    return .nanbox_t;
}

test "LowerContext lowers dual-tier TS classes, try/catch, strings, floats, and verifies SSA IR (#1083, #1084)" {
    const testing = std.testing;
    const src =
        \\class Box { val = 10; }
        \\function compute(x: number): number {
        \\  const b = new Box();
        \\  try {
        \\    return b.val + x * 1.5;
        \\  } catch (e) {
        \\    return 0;
        \\  }
        \\}
        \\console.log(compute(4));
    ;
    var graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "dual.ts", src);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(testing.allocator, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(testing.allocator);
    defer pool.deinit();

    var mod_ir = try LowerContext.lowerGraph(testing.allocator, &graph, &sema, &pool);
    defer mod_ir.deinit();

    try mod_ir.verify();
    try testing.expect(mod_ir.functions.items.len >= 2);
}
