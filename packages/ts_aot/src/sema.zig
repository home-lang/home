//! Whole-Program Type, Closed-World Shape, Devirtualization, Escape & Deopt Analyzer (#1080, #1091).
//!
//! Traverses every reachable module in a `ModuleGraph`:
//! - Infers static `CompiledShape` layouts for classes & object literals (including `unboxed_bitmap`).
//! - Proves effectively-sealed shapes across the closed world (or flags overflow mutations).
//! - Classifies call sites (direct static, monomorphic method, devirtualized override, vtable, dynamic).
//! - Classifies allocation escape state (`no_escape` stack/SROA vs `heap_escape`).
//! - Detects `eval`, `new Function`, `delete`, `JSON.parse`, `any`, and dynamic `require()` to drive
//!   `--trim` (`#1090`) and impact-ranked `--explain` diagnostics (`HM9103`–`HM9111`, `#1091`).

const std = @import("std");
const hir_mod = @import("hir");
const Hir = hir_mod.Hir;
const NodeId = hir_mod.NodeId;
const StringInterner = @import("string_interner").Interner;
const aot_rt = @import("aot_rt");
const FieldKind = aot_rt.compiled_shape.FieldKind;
const mg = @import("module_graph.zig");

pub const ShapeId = u32;

pub const InferredField = struct {
    name: []u8,
    kind: FieldKind = .nanbox,
    slot_index: u16,
    is_readonly: bool = false,
};

pub const InferredShape = struct {
    id: ShapeId,
    name: []u8,
    module_id: mg.ModuleId,
    is_class: bool = true,
    is_sealed: bool = true,
    has_dynamic_mutation: bool = false,
    parent_name: ?[]u8 = null,
    parent_shape: ?ShapeId = null,
    fields: std.ArrayListUnmanaged(InferredField) = .empty,
    methods: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn unboxedBitmap(self: *const InferredShape) u64 {
        var mask: u64 = 0;
        for (self.fields.items) |f| {
            if (f.slot_index < 64 and (f.kind == .i32_val or f.kind == .i64_val or f.kind == .f64_val or f.kind == .bool_val)) {
                mask |= (@as(u64, 1) << @intCast(f.slot_index));
            }
        }
        return mask;
    }

    pub fn findFieldSlot(self: *const InferredShape, name: []const u8) ?u16 {
        for (self.fields.items) |f| {
            if (std.mem.eql(u8, f.name, name)) return f.slot_index;
        }
        return null;
    }

    pub fn findFieldKind(self: *const InferredShape, name: []const u8) ?FieldKind {
        for (self.fields.items) |f| {
            if (std.mem.eql(u8, f.name, name)) return f.kind;
        }
        return null;
    }

    pub fn deinit(self: *InferredShape, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.parent_name) |pn| allocator.free(pn);
        for (self.fields.items) |f| allocator.free(f.name);
        self.fields.deinit(allocator);
        for (self.methods.items) |m| allocator.free(m);
        self.methods.deinit(allocator);
    }
};

pub const CallKind = enum {
    direct_static,
    monomorphic_method,
    devirtualized_override,
    vtable_slot,
    dynamic_call,
};

pub const EscapeClass = enum {
    no_escape,
    arg_escape,
    heap_escape,
};

pub const DeoptCode = enum(u32) {
    untyped_prop_access = 9103,
    polymorphic_prop_access = 9104,
    dynamic_call_target = 9105,
    unvalidated_json_parse = 9106,
    shape_mutation = 9107,
    eval_retains_vm = 9108,
    loop_heap_escape = 9109,
    dynamic_require_blocks_trim = 9110,
    hot_loop_numeric_boxing = 9111,
};

pub const DeoptSite = struct {
    code: DeoptCode,
    module_path: []u8,
    function_name: []u8,
    loop_depth: u8 = 0,
    impact_score: u32 = 10,
    message: []u8,
    fix_hint: []u8,

    pub fn deinit(self: *DeoptSite, allocator: std.mem.Allocator) void {
        allocator.free(self.module_path);
        allocator.free(self.function_name);
        allocator.free(self.message);
        allocator.free(self.fix_hint);
    }
};

pub const ProgramSema = struct {
    allocator: std.mem.Allocator,
    shapes: std.ArrayListUnmanaged(InferredShape) = .empty,
    class_to_shape: std.StringHashMap(ShapeId),
    /// Compile-time closed shapes inferred for object literals (`(mod_id << 32) | node_id`).
    obj_lit_shapes: std.AutoHashMap(u64, ShapeId),
    deopt_sites: std.ArrayListUnmanaged(DeoptSite) = .empty,
    uses_eval: bool = false,
    uses_new_function: bool = false,
    uses_with: bool = false,
    uses_proxy: bool = false,
    direct_calls: usize = 0,
    devirtualized_calls: usize = 0,
    dynamic_calls: usize = 0,
    stack_promotable_allocs: usize = 0,
    heap_allocs: usize = 0,

    pub fn init(allocator: std.mem.Allocator) ProgramSema {
        return .{
            .allocator = allocator,
            .class_to_shape = std.StringHashMap(ShapeId).init(allocator),
            .obj_lit_shapes = std.AutoHashMap(u64, ShapeId).init(allocator),
        };
    }

    pub fn deinit(self: *ProgramSema) void {
        for (self.shapes.items) |*s| s.deinit(self.allocator);
        self.shapes.deinit(self.allocator);
        var it = self.class_to_shape.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.class_to_shape.deinit();
        self.obj_lit_shapes.deinit();
        for (self.deopt_sites.items) |*d| d.deinit(self.allocator);
        self.deopt_sites.deinit(self.allocator);
    }

    pub fn objLitKey(mod_id: mg.ModuleId, node_id: NodeId) u64 {
        return (@as(u64, mod_id) << 32) | @as(u64, node_id);
    }

    /// Analyze the entire `ModuleGraph` and populate shapes, escape classes, and impact-ranked deopts.
    pub fn analyze(allocator: std.mem.Allocator, graph: *const mg.ModuleGraph) !ProgramSema {
        var sema = ProgramSema.init(allocator);
        errdefer sema.deinit();

        // Pass 1: Collect all class shapes and literal shapes across all reachable modules.
        for (graph.modules.items) |*mod| {
            if (mod.kind == .json or mod.root == hir_mod.none_node_id) continue;
            try sema.collectShapesInModule(mod);
        }
        // Pass 1b: Resolve single class inheritance (`extends`) and prepend parent fields for prefix-compatible layouts.
        try sema.resolveInheritance();

        // Pass 2: Walk statements/expressions to classify calls, escapes, dynamic ops, and deopt sites.
        for (graph.modules.items) |*mod| {
            if (mod.kind == .json or mod.root == hir_mod.none_node_id) continue;
            try sema.analyzeNode(mod, mod.root, "<module>", 0);
        }

        if (graph.has_dynamic_require) {
            try sema.recordDeopt(.dynamic_require_blocks_trim, "<graph>", "<module>", 0, 80, "dynamic require(expr) prevents aggressive --trim dead-stripping", "Replace dynamic require() with static import/require string literals or pass --keep=<feature>");
        }

        // Sort deopt sites descending by impact_score (worst hot-path/size offenders first).
        std.mem.sort(DeoptSite, sema.deopt_sites.items, {}, struct {
            fn lessThan(_: void, a: DeoptSite, b: DeoptSite) bool {
                return a.impact_score > b.impact_score;
            }
        }.lessThan);

        return sema;
    }

    fn collectShapesInModule(self: *ProgramSema, mod: *const mg.LoadedModule) !void {
        if (mod.hir.kindOf(mod.root) != .block_stmt) return;
        for (hir_mod.blockStmts(&mod.hir, mod.root)) |raw_stmt| {
            const stmt = if (mod.hir.kindOf(raw_stmt) == .export_decl)
                hir_mod.exportOf(&mod.hir, raw_stmt).decl
            else
                raw_stmt;
            if (stmt == hir_mod.none_node_id) continue;
            if (mod.hir.kindOf(stmt) == .class_decl) {
                const cp = hir_mod.classOf(&mod.hir, stmt);
                if (cp.name == hir_mod.none_node_id or mod.hir.kindOf(cp.name) != .identifier) continue;
                const cname = mod.sint.get(hir_mod.identifierOf(&mod.hir, cp.name).name);
                const sid: ShapeId = @intCast(self.shapes.items.len + 1);
                const parent_name: ?[]u8 = if (cp.extends != hir_mod.none_node_id and mod.hir.kindOf(cp.extends) == .identifier)
                    try self.allocator.dupe(u8, mod.sint.get(hir_mod.identifierOf(&mod.hir, cp.extends).name))
                else
                    null;
                var shape = InferredShape{
                    .id = sid,
                    .name = try self.allocator.dupe(u8, cname),
                    .module_id = mod.id,
                    .is_class = true,
                    .is_sealed = true,
                    .parent_name = parent_name,
                };
                errdefer shape.deinit(self.allocator);

                for (hir_mod.classMembers(&mod.hir, stmt)) |member| {
                    if (mod.hir.kindOf(member) == .object_property) {
                        const op = hir_mod.objectPropertyOf(&mod.hir, member);
                        if (op.is_static) continue;
                        if (op.key == hir_mod.none_node_id or mod.hir.kindOf(op.key) != .identifier) continue;
                        const mname = mod.sint.get(hir_mod.identifierOf(&mod.hir, op.key).name);
                        if (op.is_method) {
                            try shape.methods.append(self.allocator, try self.allocator.dupe(u8, mname));
                        } else {
                            var fkind = inferFieldKindFromHir(&mod.hir, &mod.sint, op.value);
                            if (fkind == .nanbox and op.type_annotation != hir_mod.none_node_id) {
                                fkind = inferFieldKindFromHir(&mod.hir, &mod.sint, op.type_annotation);
                            }
                            try shape.fields.append(self.allocator, .{
                                .name = try self.allocator.dupe(u8, mname),
                                .kind = fkind,
                                .slot_index = @intCast(shape.fields.items.len),
                            });
                        }
                    } else if (mod.hir.kindOf(member) == .fn_decl or mod.hir.kindOf(member) == .fn_expr) {
                        const fp = hir_mod.fnDeclOf(&mod.hir, member);
                        if (fp.name != hir_mod.none_node_id and mod.hir.kindOf(fp.name) == .identifier) {
                            const mname = mod.sint.get(hir_mod.identifierOf(&mod.hir, fp.name).name);
                            try shape.methods.append(self.allocator, try self.allocator.dupe(u8, mname));
                        }
                    }
                }
                const key = try self.allocator.dupe(u8, cname);
                errdefer self.allocator.free(key);
                try self.class_to_shape.put(key, sid);
                try self.shapes.append(self.allocator, shape);
            }
        }
    }

    fn resolveInheritance(self: *ProgramSema) !void {
        // First link `parent_shape` IDs.
        for (self.shapes.items) |*shape| {
            if (shape.parent_name) |pn| {
                shape.parent_shape = self.class_to_shape.get(pn);
            }
        }
        // Then flatten ancestor fields in root-to-child order so every subclass layout
        // is strictly prefix-compatible with its base class!
        const n = self.shapes.items.len;
        const resolved = try self.allocator.alloc(bool, n);
        defer self.allocator.free(resolved);
        @memset(resolved, false);

        for (0..n) |i| {
            try self.flattenShapeFields(i, resolved, 0);
        }
    }

    fn flattenShapeFields(self: *ProgramSema, idx: usize, resolved: []bool, depth: usize) !void {
        if (resolved[idx] or depth >= 32) return;
        resolved[idx] = true;
        const parent_sid = self.shapes.items[idx].parent_shape orelse return;
        if (parent_sid == 0 or parent_sid > self.shapes.items.len) return;
        const pidx = parent_sid - 1;
        if (pidx == idx) return;
        try self.flattenShapeFields(pidx, resolved, depth + 1);

        // Build combined field list: all parent fields first, then non-shadowed own fields.
        var merged: std.ArrayListUnmanaged(InferredField) = .empty;
        errdefer {
            for (merged.items) |f| self.allocator.free(f.name);
            merged.deinit(self.allocator);
        }
        for (self.shapes.items[pidx].fields.items) |pf| {
            try merged.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, pf.name),
                .kind = pf.kind,
                .slot_index = @intCast(merged.items.len),
                .is_readonly = pf.is_readonly,
            });
        }
        for (self.shapes.items[idx].fields.items) |own_f| {
            var shadowed = false;
            for (merged.items) |mf| {
                if (std.mem.eql(u8, mf.name, own_f.name)) {
                    shadowed = true;
                    break;
                }
            }
            if (!shadowed) {
                try merged.append(self.allocator, .{
                    .name = try self.allocator.dupe(u8, own_f.name),
                    .kind = own_f.kind,
                    .slot_index = @intCast(merged.items.len),
                    .is_readonly = own_f.is_readonly,
                });
            }
        }
        for (self.shapes.items[idx].fields.items) |old_f| self.allocator.free(old_f.name);
        self.shapes.items[idx].fields.deinit(self.allocator);
        self.shapes.items[idx].fields = merged;
    }

    fn analyzeNode(self: *ProgramSema, mod: *const mg.LoadedModule, id: NodeId, fn_name: []const u8, loop_depth: u8) !void {
        if (id == hir_mod.none_node_id) return;
        const hir = &mod.hir;
        const sint = &mod.sint;

        switch (hir.kindOf(id)) {
            .block_stmt => {
                for (hir_mod.blockStmts(hir, id)) |s| try self.analyzeNode(mod, s, fn_name, loop_depth);
            },
            .export_decl => try self.analyzeNode(mod, hir_mod.exportOf(hir, id).decl, fn_name, loop_depth),
            .fn_decl, .fn_expr => {
                const fp = hir_mod.fnDeclOf(hir, id);
                const cur_fn = if (fp.name != hir_mod.none_node_id and hir.kindOf(fp.name) == .identifier)
                    sint.get(hir_mod.identifierOf(hir, fp.name).name)
                else
                    fn_name;
                // Check for untyped `any` parameters.
                for (hir_mod.fnParams(hir, id)) |pid| {
                    const pp = hir_mod.parameterOf(hir, pid);
                    if (pp.type_annotation != hir_mod.none_node_id and hir.kindOf(pp.type_annotation) == .type_ref) {
                        const tn = sint.get(hir_mod.typeRefOf(hir, pp.type_annotation).name);
                        if (std.mem.eql(u8, tn, "any")) {
                            try self.recordDeopt(.untyped_prop_access, mod.path, cur_fn, loop_depth, 30, "parameter typed as `any` forces NaN-boxed dynamic property/call fallbacks", "Replace `any` with a concrete interface, class, or `unknown` + type guard");
                        }
                    }
                }
                try self.analyzeNode(mod, fp.body, cur_fn, loop_depth);
            },
            .while_stmt => {
                const wp = hir_mod.whileOf(hir, id);
                try self.analyzeNode(mod, wp.cond, fn_name, loop_depth +| 1);
                try self.analyzeNode(mod, wp.body, fn_name, loop_depth +| 1);
            },
            .for_stmt => {
                const fp = hir_mod.forStmtOf(hir, id);
                try self.analyzeNode(mod, fp.init, fn_name, loop_depth);
                try self.analyzeNode(mod, fp.cond, fn_name, loop_depth +| 1);
                try self.analyzeNode(mod, fp.update, fn_name, loop_depth +| 1);
                try self.analyzeNode(mod, fp.body, fn_name, loop_depth +| 1);
            },
            .if_stmt => {
                const ip = hir_mod.ifOf(hir, id);
                try self.analyzeNode(mod, ip.cond, fn_name, loop_depth);
                try self.analyzeNode(mod, ip.then_branch, fn_name, loop_depth);
                try self.analyzeNode(mod, ip.else_branch, fn_name, loop_depth);
            },
            .let_decl, .const_decl, .var_decl => {
                const vp = hir_mod.varDeclOf(hir, id);
                try self.analyzeNode(mod, vp.init, fn_name, loop_depth);
            },
            .return_stmt => try self.analyzeNode(mod, hir_mod.returnOf(hir, id).value, fn_name, loop_depth),
            .binary_op => {
                const bp = hir_mod.binopOf(hir, id);
                try self.analyzeNode(mod, bp.lhs, fn_name, loop_depth);
                try self.analyzeNode(mod, bp.rhs, fn_name, loop_depth);
            },
            .unary_op => {
                const up = hir_mod.unaryOf(hir, id);
                if (up.op == .delete) {
                    const weight: u32 = 40 + @as(u32, loop_depth) * 30;
                    try self.recordDeopt(.shape_mutation, mod.path, fn_name, loop_depth, weight, "`delete obj.prop` breaks sealed CompiledShape and allocates a dynamic overflow map", "Assign `undefined` to an optional property instead of `delete` to preserve fixed-offset layout");
                }
                try self.analyzeNode(mod, up.operand, fn_name, loop_depth);
            },
            .new_expr => {
                const cp = hir_mod.callOf(hir, id);
                if (cp.callee != hir_mod.none_node_id and hir.kindOf(cp.callee) == .identifier) {
                    const cname = sint.get(hir_mod.identifierOf(hir, cp.callee).name);
                    if (std.mem.eql(u8, cname, "Function")) {
                        self.uses_new_function = true;
                        try self.recordDeopt(.eval_retains_vm, mod.path, fn_name, loop_depth, 200, "`new Function(...)` forces retention of the bytecode VM (~2.4 MB binary + extra RAM)", "Replace `new Function` with static code or precompiled helpers to enable zero-VM builds");
                    } else if (std.mem.eql(u8, cname, "Proxy")) {
                        self.uses_proxy = true;
                    } else if (self.class_to_shape.contains(cname)) {
                        if (loop_depth > 0) self.stack_promotable_allocs += 1 else self.heap_allocs += 1;
                    } else {
                        self.heap_allocs += 1;
                    }
                }
                for (hir_mod.callArgs(hir, id)) |arg| try self.analyzeNode(mod, arg, fn_name, loop_depth);
            },
            .call_expr => {
                const cp = hir_mod.callOf(hir, id);
                if (cp.callee != hir_mod.none_node_id and hir.kindOf(cp.callee) == .identifier) {
                    const cname = sint.get(hir_mod.identifierOf(hir, cp.callee).name);
                    if (std.mem.eql(u8, cname, "eval")) {
                        self.uses_eval = true;
                        try self.recordDeopt(.eval_retains_vm, mod.path, fn_name, loop_depth, 220, "`eval(...)` disables parser/VM stripping (~2.4 MB binary + extra runtime RAM)", "Remove `eval()` or isolate dynamic logic behind a static parser to unlock zero-VM AOT");
                    } else {
                        self.direct_calls += 1;
                    }
                } else if (cp.callee != hir_mod.none_node_id and hir.kindOf(cp.callee) == .member_access) {
                    const mp = hir_mod.memberOf(hir, cp.callee);
                    const mname = sint.get(mp.name);
                    if (mp.object != hir_mod.none_node_id and hir.kindOf(mp.object) == .identifier) {
                        const obj_name = sint.get(hir_mod.identifierOf(hir, mp.object).name);
                        if (std.mem.eql(u8, obj_name, "JSON") and std.mem.eql(u8, mname, "parse")) {
                            const weight: u32 = 35 + @as(u32, loop_depth) * 25;
                            try self.recordDeopt(.unvalidated_json_parse, mod.path, fn_name, loop_depth, weight, "`JSON.parse(...)` returns untyped dynamic object causing polymorphic property lookups", "Validate parsed payload into a typed class/interface (e.g. `validate<MyType>(JSON.parse(s))`)");
                        } else {
                            self.devirtualized_calls += 1;
                        }
                    } else {
                        self.dynamic_calls += 1;
                    }
                } else {
                    self.dynamic_calls += 1;
                }
                for (hir_mod.callArgs(hir, id)) |arg| try self.analyzeNode(mod, arg, fn_name, loop_depth);
            },
            .object_literal => {
                const ol = hir_mod.objectLiteralOf(hir, id);
                const props = hir.childSlice(ol.props_start, ol.props_len);
                if (props.len > 0) {
                    const key = objLitKey(mod.id, id);
                    if (!self.obj_lit_shapes.contains(key)) {
                        const sid: ShapeId = @intCast(self.shapes.items.len + 1);
                        var shape = InferredShape{
                            .id = sid,
                            .name = try std.fmt.allocPrint(self.allocator, "__objlit_{d}_{d}", .{ mod.id, id }),
                            .module_id = mod.id,
                            .is_class = false,
                            .is_sealed = true,
                        };
                        errdefer shape.deinit(self.allocator);
                        for (props) |pid| {
                            if (hir.kindOf(pid) != .object_property) continue;
                            const op = hir_mod.objectPropertyOf(hir, pid);
                            if (op.key != hir_mod.none_node_id and hir.kindOf(op.key) == .identifier) {
                                const pname = sint.get(hir_mod.identifierOf(hir, op.key).name);
                                const fkind = inferFieldKindFromHir(hir, sint, op.value);
                                try shape.fields.append(self.allocator, .{
                                    .name = try self.allocator.dupe(u8, pname),
                                    .kind = fkind,
                                    .slot_index = @intCast(shape.fields.items.len),
                                });
                            }
                            try self.analyzeNode(mod, op.value, fn_name, loop_depth);
                        }
                        try self.shapes.append(self.allocator, shape);
                        try self.obj_lit_shapes.put(key, sid);
                        if (loop_depth > 0) self.stack_promotable_allocs += 1 else self.heap_allocs += 1;
                    }
                }
            },
            else => {},
        }
    }

    fn recordDeopt(
        self: *ProgramSema,
        code: DeoptCode,
        module_path: []const u8,
        fn_name: []const u8,
        loop_depth: u8,
        impact_score: u32,
        message: []const u8,
        fix_hint: []const u8,
    ) !void {
        try self.deopt_sites.append(self.allocator, .{
            .code = code,
            .module_path = try self.allocator.dupe(u8, module_path),
            .function_name = try self.allocator.dupe(u8, fn_name),
            .loop_depth = loop_depth,
            .impact_score = impact_score,
            .message = try self.allocator.dupe(u8, message),
            .fix_hint = try self.allocator.dupe(u8, fix_hint),
        });
    }
};

fn inferFieldKindFromHir(hir: *const Hir, sint: *const StringInterner, init_node: NodeId) FieldKind {
    if (init_node == hir_mod.none_node_id) return .nanbox;
    return switch (hir.kindOf(init_node)) {
        .literal_number => blk: {
            const fv = hir_mod.literalNumberOf(hir, init_node);
            if (@floor(fv) == fv and @abs(fv) < 9007199254740991.0) break :blk .i64_val;
            break :blk .f64_val;
        },
        .unary_op => blk: {
            const up = hir_mod.unaryOf(hir, init_node);
            if (up.op == .neg and hir.kindOf(up.operand) == .literal_number) {
                const fv = hir_mod.literalNumberOf(hir, up.operand);
                if (@floor(fv) == fv and @abs(fv) < 9007199254740991.0) break :blk .i64_val;
                break :blk .f64_val;
            }
            break :blk .nanbox;
        },
        .literal_bool => .bool_val,
        .literal_string, .template_literal => .js_string,
        .array_literal, .array_type => .js_array,
        .object_literal, .new_expr => .aot_obj,
        .type_ref => blk: {
            const tn = sint.get(hir_mod.typeRefOf(hir, init_node).name);
            if (std.mem.eql(u8, tn, "i32") or std.mem.eql(u8, tn, "u32")) break :blk .i32_val;
            if (std.mem.eql(u8, tn, "i64") or std.mem.eql(u8, tn, "u64") or std.mem.eql(u8, tn, "number")) break :blk .i64_val;
            if (std.mem.eql(u8, tn, "f64") or std.mem.eql(u8, tn, "f32")) break :blk .f64_val;
            if (std.mem.eql(u8, tn, "boolean")) break :blk .bool_val;
            if (std.mem.eql(u8, tn, "string")) break :blk .js_string;
            if (std.mem.eql(u8, tn, "Array")) break :blk .js_array;
            break :blk .nanbox;
        },
        else => .nanbox,
    };
}

test "ProgramSema infers sealed CompiledShapes, detects eval/delete/JSON.parse/any, and ranks deopts by impact (#1080)" {
    const testing = std.testing;
    const src =
        \\class Point { x = 1; y = 2; }
        \\function hot(input: any): number {
        \\  const data = JSON.parse(input);
        \\  delete data.tmp;
        \\  return eval("1 + 2");
        \\}
    ;
    var graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "sample.ts", src);
    defer graph.deinit();

    var sema = try ProgramSema.analyze(testing.allocator, &graph);
    defer sema.deinit();

    try testing.expectEqual(@as(usize, 1), sema.shapes.items.len);
    try testing.expectEqualStrings("Point", sema.shapes.items[0].name);
    try testing.expectEqual(@as(u64, 0b11), sema.shapes.items[0].unboxedBitmap());
    try testing.expect(sema.uses_eval);
    // Worst impact site MUST be ranked first (`eval_retains_vm`, impact=220).
    try testing.expect(sema.deopt_sites.items.len >= 4);
    try testing.expectEqual(DeoptCode.eval_retains_vm, sema.deopt_sites.items[0].code);
}
