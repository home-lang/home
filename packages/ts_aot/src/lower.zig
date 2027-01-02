//! Dual-Tier HIR -> Typed SSA AOT IR Lowerer (#1083, #1084).
//!
//! Lowers parsed TypeScript/JavaScript HIR modules into `ir.ModuleIr`:
//! - Tier A: Unboxed `i64`/`f64`/`bool` arithmetic, hardware `Math.*` intrinsics,
//!   fixed-offset `AotObject` field loads/stores (classes + object literals),
//!   packed unboxed arrays (`number[]`), zero-copy `.rodata` strings,
//!   bottom-tested inverted loops (`for`/`while`/`do..while`), `break`/`continue`/`switch`,
//!   short-circuit `&&`/`||`/`??`, branchless ternary `select`, direct `call_static`,
//!   chained method devirtualization, and monomorphic untyped-JS type inference.
//! - Tier B: NaN-boxed `nanbox_t`, `get_prop_ic`/`set_prop_ic`, closures, `try`/`catch`/`throw`,
//!   and `await`/`yield` `coro_suspend` markers.

const std = @import("std");
const hir_mod = @import("hir");
const Hir = hir_mod.Hir;
const FloatFlow = @import("float_flow.zig").FloatFlow;
const static_types = @import("static_types.zig");
const StaticTypes = static_types.StaticTypes;
const StaticType = static_types.Type;
const NodeId = hir_mod.NodeId;
const StringInterner = @import("string_interner").Interner;
const ts_lexer = @import("ts_lexer");
const aot_rt = @import("aot_rt");
const ElementKind = aot_rt.compiled_array.ElementKind;
const TypedKind = aot_rt.compiled_array.TypedKind;
const ir = @import("ir.zig");
const mg = @import("module_graph.zig");
const sema_mod = @import("sema.zig");
const cp_mod = @import("const_pool.zig");
const TargetTriple = @import("linker_driver.zig").TargetTriple;

const LoopTarget = struct {
    break_bb: ir.BlockId,
    continue_bb: ?ir.BlockId,
    label: ?[]const u8 = null,
    finally_depth: usize = 0,
};

/// The name functions written inside an expression share.
pub const anonymous_function = "anon";

/// What is known about a value beyond its type, to carry over to where the value is kept.
const ValueNotes = struct {
    const type_maps = .{ "array_elem_types", "nested_array_elem_types", "map_val_types", "map_key_types", "entry_pair_val_types", "pair_val_types" };
    const flag_maps = .{
        "set_vals",  "date_vals",    "text_encoder_vals", "text_decoder_vals", "url_vals",
        "usp_vals",  "ab_vals",      "dv_vals",           "buf_vals",          "stat_vals",
        "aead_vals", "ed25519_vals", "x25519_vals",       "hash_vals",         "bigint_vals",
        "regex_array_vals", "dyn_regex_vals", "http_server_vals", "http_res_vals",
    };

    types: [type_maps.len]?ir.ValType = @splat(null),
    flags: [flag_maps.len]bool = @splat(false),
    regex: ?cp_mod.RegexId = null,
    array_elem_shape: ?sema_mod.ShapeId = null,
    array_type: ?StaticType = null,
    map_type: ?StaticType = null,
};

const ParamHint = struct {
    ty: ?ir.ValType = null,
    arr_elem_ty: ?ir.ValType = null,
    arr_elem_source_fn: ?[]const u8 = null,
    obj_source_fn: ?[]const u8 = null,
};

const CaptureSpec = struct {
    name: []const u8,
    ty: ir.ValType,
    shape_id: ?sema_mod.ShapeId = null,
    notes: ValueNotes = .{},
    /// When true, the captured slot holds a 1-slot mutable cell (`alloc_aot_obj(1)`)
    /// shared between the enclosing scope and closure(s), with value type `cell_ty`.
    is_cell: bool = false,
    cell_ty: ir.ValType = .i64_t,
};

const EnumConstVal = union(enum) {
    int: i64,
    float: f64,
    str: []const u8,
};

fn enumValFromF64(v: f64) EnumConstVal {
    if (std.math.isFinite(v) and @floor(v) == v and v >= -9223372036854775808.0 and v < 9223372036854775808.0) {
        return .{ .int = @intFromFloat(v) };
    }
    return .{ .float = v };
}

const ClassDeclRef = struct {
    mod: *const mg.LoadedModule,
    node: NodeId,
};

const ModuleGlobalInfo = struct {
    slot: i64,
    ty: ir.ValType,
    shape_id: ?sema_mod.ShapeId = null,
    array_elem_type: ?ir.ValType = null,
    map_val_type: ?ir.ValType = null,
    map_key_type: ?ir.ValType = null,
    map_type: ?StaticType = null,
    is_set: bool = false,
    is_date: bool = false,
    is_http_server: bool = false,
    regex_id: ?cp_mod.RegexId = null,
    /// The module of a variable that starts as a function and holds other ones later.
    function_module: ?mg.ModuleId = null,
};

const CookedStr = struct {
    text: []const u8,
    owned: bool,
    fn deinit(self: CookedStr, allocator: std.mem.Allocator) void {
        if (self.owned) allocator.free(self.text);
    }
};

/// Cook raw ECMAScript string literal escapes (`\n`, `\"`, `\\`, `\xHH`, `\uHHHH`, etc.).
/// Zero-allocation fast path when no backslash is present.
fn cookStringLiteral(allocator: std.mem.Allocator, raw: []const u8) !CookedStr {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return .{ .text = raw, .owned = false };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try ts_lexer.appendCookedStringText(allocator, raw, &out);
    return .{ .text = try out.toOwnedSlice(allocator), .owned = true };
}

/// Parse an ECMAScript BigInt literal/string (optional sign, `_` separators, `0x`/`0b`/`0o` prefixes)
/// into an unboxed 64-bit signed integer.
fn parseBigIntI64(raw_in: []const u8) ?i64 {
    var s = std.mem.trim(u8, raw_in, " \t\r\n");
    if (s.len == 0) return 0;
    if (s[s.len - 1] == 'n' or s[s.len - 1] == 'N') s = s[0 .. s.len - 1];
    var neg = false;
    if (s.len > 0 and s[0] == '-') {
        neg = true;
        s = s[1..];
    } else if (s.len > 0 and s[0] == '+') {
        s = s[1..];
    }
    var base: u8 = 10;
    if (s.len >= 2 and s[0] == '0') {
        if (s[1] == 'x' or s[1] == 'X') {
            base = 16;
            s = s[2..];
        } else if (s[1] == 'b' or s[1] == 'B') {
            base = 2;
            s = s[2..];
        } else if (s[1] == 'o' or s[1] == 'O') {
            base = 8;
            s = s[2..];
        }
    }
    if (s.len == 0) return null;
    var buf: [128]u8 = undefined;
    var w: usize = 0;
    for (s) |ch| {
        if (ch == '_') continue;
        if (w >= buf.len) return null;
        buf[w] = ch;
        w += 1;
    }
    if (w == 0) return null;
    const clean = buf[0..w];
    const uval = std.fmt.parseInt(u64, clean, base) catch return null;
    const ival: i64 = @bitCast(uval);
    return if (neg) -%ival else ival;
}

pub const LowerContext = struct {
    allocator: std.mem.Allocator,
    graph: *const mg.ModuleGraph,
    sema: *const sema_mod.ProgramSema,
    const_pool: *cp_mod.ConstPool,
    /// What the program runs on, which need not be what the compiler runs on.
    target: TargetTriple,
    module_ir: ir.ModuleIr,
    class_has_ctor: std.StringHashMap(bool),
    class_decls: std.StringHashMap(ClassDeclRef),
    fn_decls: std.StringHashMap(ClassDeclRef),
    fn_return_types: std.StringHashMap(ir.ValType),
    fn_return_shapes: std.StringHashMap(sema_mod.ShapeId),
    fn_return_shape_conflict: std.StringHashMap(void),
    fn_return_arr_types: std.StringHashMap(ir.ValType),
    fn_return_arr_shapes: std.StringHashMap(sema_mod.ShapeId),
    fn_param_types: std.StringHashMap([]const ir.ValType),
    fn_param_hints: std.StringHashMap([]ParamHint),
    fn_float_param_masks: std.StringHashMap(u64),
    /// Signature a top-level function has when called through a closure. `call_closure` sites cannot see
    /// that a function was promoted to f64, so they rely on this one and reach it through an adapter.
    callback_sigs: std.StringHashMap(CallbackSig),
    flow: ?*const FloatFlow = null,
    types: ?*StaticTypes = null,
    /// Declarations of the functions, methods, constructors and closures, by symbol.
    fn_nodes: std.StringHashMap(ClassDeclRef),
    /// The call in `main` to the function that registers object fields by name.
    shape_table_call: ?struct { function: usize, inst: ir.ValueId } = null,
    /// How many arguments a call passes at least when it does not know its function: enough to tell
    /// any function with optional parameters which ones are left out.
    optional_arity: usize = 0,
    callback_adapters: std.StringHashMap([]const u8),
    owned_param_slices: std.ArrayListUnmanaged([]ir.ValType) = .empty,
    enum_members: std.StringHashMap(EnumConstVal),
    module_globals: std.StringHashMap(ModuleGlobalInfo),
    class_static_fields: std.StringHashMap(ModuleGlobalInfo),
    class_static_methods: std.StringHashMap([]const u8),
    class_getters: std.StringHashMap([]const u8),
    class_setters: std.StringHashMap([]const u8),
    next_global_slot: i64 = 0,
    dyn_shapes: std.ArrayListUnmanaged(sema_mod.InferredShape) = .empty,
    field_shapes: std.AutoHashMap(u64, sema_mod.ShapeId),
    field_arr_types: std.AutoHashMap(u64, ir.ValType),
    /// The elements of the arrays in the fields of object literals.
    field_elements: std.AutoHashMap(u64, ElementKind),
    non_empty_mod_inits: std.ArrayListUnmanaged(mg.ModuleId) = .empty,
    owned_keys: std.ArrayListUnmanaged([]u8) = .empty,
    anon_fn_counter: u32 = 0,

    /// Lowers a program for the system the compiler runs on.
    pub fn lowerGraph(
        allocator: std.mem.Allocator,
        graph: *const mg.ModuleGraph,
        sema: *const sema_mod.ProgramSema,
        const_pool: *cp_mod.ConstPool,
    ) !ir.ModuleIr {
        return lowerGraphForTarget(allocator, graph, sema, const_pool, TargetTriple.host());
    }

    pub fn lowerGraphForTarget(
        allocator: std.mem.Allocator,
        graph: *const mg.ModuleGraph,
        sema: *const sema_mod.ProgramSema,
        const_pool: *cp_mod.ConstPool,
        target: TargetTriple,
    ) !ir.ModuleIr {
        var ctx = LowerContext{
            .allocator = allocator,
            .graph = graph,
            .sema = sema,
            .const_pool = const_pool,
            .target = target,
            .module_ir = ir.ModuleIr.init(allocator),
            .class_has_ctor = std.StringHashMap(bool).init(allocator),
            .class_decls = std.StringHashMap(ClassDeclRef).init(allocator),
            .fn_decls = std.StringHashMap(ClassDeclRef).init(allocator),
            .fn_return_types = std.StringHashMap(ir.ValType).init(allocator),
            .fn_return_shapes = std.StringHashMap(sema_mod.ShapeId).init(allocator),
            .fn_return_shape_conflict = std.StringHashMap(void).init(allocator),
            .fn_return_arr_types = std.StringHashMap(ir.ValType).init(allocator),
            .fn_return_arr_shapes = std.StringHashMap(sema_mod.ShapeId).init(allocator),
            .fn_param_types = std.StringHashMap([]const ir.ValType).init(allocator),
            .fn_param_hints = std.StringHashMap([]ParamHint).init(allocator),
            .fn_float_param_masks = std.StringHashMap(u64).init(allocator),
            .callback_sigs = std.StringHashMap(CallbackSig).init(allocator),
            .callback_adapters = std.StringHashMap([]const u8).init(allocator),
            .fn_nodes = std.StringHashMap(ClassDeclRef).init(allocator),
            .enum_members = std.StringHashMap(EnumConstVal).init(allocator),
            .module_globals = std.StringHashMap(ModuleGlobalInfo).init(allocator),
            .class_static_fields = std.StringHashMap(ModuleGlobalInfo).init(allocator),
            .class_static_methods = std.StringHashMap([]const u8).init(allocator),
            .class_getters = std.StringHashMap([]const u8).init(allocator),
            .class_setters = std.StringHashMap([]const u8).init(allocator),
            .field_shapes = std.AutoHashMap(u64, sema_mod.ShapeId).init(allocator),
            .field_arr_types = std.AutoHashMap(u64, ir.ValType).init(allocator),
            .field_elements = std.AutoHashMap(u64, ElementKind).init(allocator),
        };
        defer {
            ctx.class_has_ctor.deinit();
            ctx.class_decls.deinit();
            ctx.fn_decls.deinit();
            ctx.fn_return_types.deinit();
            ctx.fn_return_shapes.deinit();
            ctx.fn_return_shape_conflict.deinit();
            ctx.fn_return_arr_types.deinit();
            ctx.fn_return_arr_shapes.deinit();
            ctx.fn_param_types.deinit();
            {
                var hit = ctx.fn_param_hints.valueIterator();
                while (hit.next()) |sl| allocator.free(sl.*);
                ctx.fn_param_hints.deinit();
            }
            ctx.fn_float_param_masks.deinit();
            ctx.callback_sigs.deinit();
            ctx.callback_adapters.deinit();
            ctx.fn_nodes.deinit();
            for (ctx.owned_param_slices.items) |sl| allocator.free(sl);
            ctx.owned_param_slices.deinit(allocator);
            ctx.enum_members.deinit();
            ctx.module_globals.deinit();
            ctx.class_static_fields.deinit();
            ctx.class_static_methods.deinit();
            ctx.class_getters.deinit();
            ctx.class_setters.deinit();
            for (ctx.dyn_shapes.items) |*ds| ds.deinit(allocator);
            ctx.dyn_shapes.deinit(allocator);
            ctx.field_shapes.deinit();
            ctx.field_arr_types.deinit();
            ctx.field_elements.deinit();
            ctx.non_empty_mod_inits.deinit(allocator);
            for (ctx.owned_keys.items) |k| allocator.free(k);
            ctx.owned_keys.deinit(allocator);
        }
        errdefer ctx.module_ir.deinit();

        // Pass 0a: scan call sites across all modules to detect float arguments passed to `: number` params,
        // and infer untyped JS parameter kinds (arrays, objects, TypedArrays) from body usage & call sites.
        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == hir_mod.none_node_id) continue;
            try collectFloatCallArgMasks(&mod.hir, &mod.sint, mod.root, &ctx.fn_float_param_masks);
        }
        try collectUntypedParamHints(allocator, graph, &ctx.fn_param_hints);

        // `number` parameters and results that a fraction can reach.
        var types = try StaticTypes.init(allocator, graph, sema);
        defer types.deinit();
        ctx.types = &types;
        defer ctx.types = null;
        var flow = try FloatFlow.analyze(allocator, graph, sema, &types);
        defer flow.deinit();
        ctx.flow = &flow;
        defer ctx.flow = null;

        // Pass 0: collect constructors, function/method return types, param types, and return shapes across all modules.
        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == hir_mod.none_node_id or mod.hir.kindOf(mod.root) != .block_stmt) continue;
            for (hir_mod.blockStmts(&mod.hir, mod.root)) |raw_s| {
                const s = unwrapExport(&mod.hir, raw_s);
                if (s == hir_mod.none_node_id) continue;
                switch (mod.hir.kindOf(s)) {
                    .fn_decl => {
                        const fp = hir_mod.fnDeclOf(&mod.hir, s);
                        const fname = identText(&mod.hir, &mod.sint, fp.name) orelse continue;
                        try ctx.fn_decls.put(fname, .{ .mod = mod, .node = s });
                        const base_mask = ctx.fn_float_param_masks.get(fname) orelse 0;
                        const result = try ctx.fnResult(mod, s, null, 0);
                        var rty = result.ty;
                        try ctx.callback_sigs.put(fname, try ctx.callbackSig(mod, s, null, rty));
                        const hints = ctx.fn_param_hints.get(fname);
                        if (rty == .i64_t and (fp.return_type == hir_mod.none_node_id or isNumberTypeAnnotation(&mod.hir, &mod.sint, fp.return_type))) {
                            const base_ptys = try computeFnParamTypes(allocator, &types, mod, s, false, base_mask, hints);
                            defer allocator.free(base_ptys);
                            for (base_ptys) |pt| {
                                if (pt == .f64_t) {
                                    rty = .f64_t;
                                    break;
                                }
                            }
                        }
                        const fmask = base_mask | try flow.paramMask(mod, s, fname, false);
                        try ctx.fn_float_param_masks.put(fname, fmask);
                        const ptys = try computeFnParamTypes(allocator, &types, mod, s, false, fmask, hints);
                        try ctx.owned_param_slices.append(allocator, ptys);
                        try ctx.fn_param_types.put(fname, ptys);
                        try ctx.fn_nodes.put(fname, .{ .mod = mod, .node = s });
                        if (rty == .i64_t and flow.returnsFloat(mod, s)) rty = .f64_t;
                        try ctx.putFnSig(fname, rty, result.shape);
                    },
                    .enum_decl => {
                        const ep = hir_mod.enumOf(&mod.hir, s);
                        const ename = identText(&mod.hir, &mod.sint, ep.name) orelse continue;
                        var next_num: f64 = 0.0;
                        for (hir_mod.enumMembers(&mod.hir, s)) |mid| {
                            if (mod.hir.kindOf(mid) != .object_property) continue;
                            const op = hir_mod.objectPropertyOf(&mod.hir, mid);
                            const mname = identText(&mod.hir, &mod.sint, op.key) orelse continue;
                            const full_key = blk_key: {
                                const k = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ ename, mname });
                                errdefer allocator.free(k);
                                try ctx.owned_keys.append(allocator, k);
                                break :blk_key k;
                            };
                            if (op.value == hir_mod.none_node_id) {
                                try ctx.enum_members.put(full_key, enumValFromF64(next_num));
                                next_num += 1.0;
                            } else if (mod.hir.kindOf(op.value) == .literal_number) {
                                const v = hir_mod.literalNumberOf(&mod.hir, op.value);
                                try ctx.enum_members.put(full_key, enumValFromF64(v));
                                next_num = v + 1.0;
                            } else if (mod.hir.kindOf(op.value) == .unary_op) {
                                const up = hir_mod.unaryOf(&mod.hir, op.value);
                                if (up.op == .neg and mod.hir.kindOf(up.operand) == .literal_number) {
                                    const v = -hir_mod.literalNumberOf(&mod.hir, up.operand);
                                    try ctx.enum_members.put(full_key, enumValFromF64(v));
                                    next_num = v + 1.0;
                                }
                            } else if (mod.hir.kindOf(op.value) == .literal_string) {
                                const raw_sv = mod.sint.get(hir_mod.literalStringOf(&mod.hir, op.value).value);
                                const cooked = try cookStringLiteral(allocator, raw_sv);
                                if (cooked.owned) {
                                    errdefer allocator.free(cooked.text);
                                    try ctx.owned_keys.append(allocator, @constCast(cooked.text));
                                }
                                try ctx.enum_members.put(full_key, .{ .str = cooked.text });
                            }
                        }
                    },
                    .class_decl => {
                        const cp = hir_mod.classOf(&mod.hir, s);
                        const cname = identText(&mod.hir, &mod.sint, cp.name) orelse continue;
                        try ctx.class_decls.put(cname, .{ .mod = mod, .node = s });
                        for (hir_mod.classMembers(&mod.hir, s)) |member| {
                            const mk = mod.hir.kindOf(member);
                            if (mk == .fn_decl or mk == .fn_expr) {
                                const fp = hir_mod.fnDeclOf(&mod.hir, member);
                                if (fp.flags.is_constructor) {
                                    try ctx.class_has_ctor.put(cname, true);
                                    const ctor_sym = try std.fmt.allocPrint(allocator, "{s}__ctor", .{cname});
                                    try ctx.owned_keys.append(allocator, ctor_sym);
                                    const fmask = try numberParamMask(&types, mod, member) | (ctx.fn_float_param_masks.get(cname) orelse 0);
                                    try ctx.fn_float_param_masks.put(ctor_sym, fmask);
                                    const ptys = try computeFnParamTypes(allocator, &types, mod, member, true, fmask, null);
                                    try ctx.owned_param_slices.append(allocator, ptys);
                                    try ctx.fn_param_types.put(ctor_sym, ptys);
                                    try ctx.fn_nodes.put(ctor_sym, .{ .mod = mod, .node = member });
                                } else if (identText(&mod.hir, &mod.sint, fp.name)) |mname| {
                                    const sym = if (fp.flags.is_getter)
                                        try std.fmt.allocPrint(allocator, "{s}__get_{s}", .{ cname, mname })
                                    else if (fp.flags.is_setter)
                                        try std.fmt.allocPrint(allocator, "{s}__set_{s}", .{ cname, mname })
                                    else if (fp.flags.is_static)
                                        try std.fmt.allocPrint(allocator, "{s}__static_{s}", .{ cname, mname })
                                    else
                                        try std.fmt.allocPrint(allocator, "{s}__{s}", .{ cname, mname });
                                    try ctx.owned_keys.append(allocator, sym);
                                    const fmask = if (fp.flags.is_setter) try numberParamMask(&types, mod, member) else try flow.paramMask(mod, member, mname, true);
                                    try ctx.fn_float_param_masks.put(sym, fmask);
                                    const ptys = try computeFnParamTypes(allocator, &types, mod, member, !fp.flags.is_static, fmask, null);
                                    try ctx.owned_param_slices.append(allocator, ptys);
                                    try ctx.fn_param_types.put(sym, ptys);
                                    try ctx.fn_nodes.put(sym, .{ .mod = mod, .node = member });
                                    const result = try ctx.fnResult(mod, member, null, if (fp.flags.is_static) 0 else sema.class_to_shape.get(cname) orelse 0);
                                    var rty: ir.ValType = if (fp.flags.is_setter) .void_t else result.ty;
                                    if (rty == .i64_t and flow.returnsFloat(mod, member)) rty = .f64_t;
                                    try ctx.fn_return_types.put(sym, rty);
                                    if (!fp.flags.is_setter) {
                                        if (result.shape) |rs| {
                                            try ctx.fn_return_shapes.put(sym, rs);
                                        }
                                    }
                                    const prop_key = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ cname, mname });
                                    try ctx.owned_keys.append(allocator, prop_key);
                                    if (fp.flags.is_getter) {
                                        try ctx.class_getters.put(prop_key, sym);
                                    } else if (fp.flags.is_setter) {
                                        try ctx.class_setters.put(prop_key, sym);
                                    } else if (fp.flags.is_static) {
                                        try ctx.class_static_methods.put(prop_key, sym);
                                    }
                                }
                            } else if (mk == .object_property) {
                                const op = hir_mod.objectPropertyOf(&mod.hir, member);
                                if (op.is_static and !op.is_method) {
                                    if (identText(&mod.hir, &mod.sint, op.key)) |kname| {
                                        const prop_key = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ cname, kname });
                                        try ctx.owned_keys.append(allocator, prop_key);
                                        const fake_vp = hir_mod.VarDeclPayload{
                                            .name = op.key,
                                            .type_annotation = op.type_annotation,
                                            .init = op.value,
                                        };
                                        var ginfo = inferModuleGlobalInfo(mod, fake_vp, sema, &ctx.fn_return_types, &ctx.fn_return_shapes, ctx.next_global_slot);
                                        var no_names = static_types.Names.init(allocator);
                                        defer no_names.deinit();
                                        if (try types.fromNode(mod, op.type_annotation) != .unknown) {
                                            try ctx.noteGlobalNumbers(&ginfo, mod, fake_vp, try types.fromNode(mod, op.type_annotation));
                                        } else {
                                            try ctx.noteGlobalNumbers(&ginfo, mod, fake_vp, try types.expression(&.{ .mod = mod, .names = &no_names }, op.value));
                                        }
                                        ctx.next_global_slot += 1;
                                        try ctx.class_static_fields.put(prop_key, ginfo);
                                    }
                                } else if (op.is_method) {
                                    if (identText(&mod.hir, &mod.sint, op.key)) |kname| {
                                        if (std.mem.eql(u8, kname, "constructor")) {
                                            try ctx.class_has_ctor.put(cname, true);
                                            if (op.value != hir_mod.none_node_id and (mod.hir.kindOf(op.value) == .fn_decl or mod.hir.kindOf(op.value) == .fn_expr)) {
                                                const ctor_sym = try std.fmt.allocPrint(allocator, "{s}__ctor", .{cname});
                                                try ctx.owned_keys.append(allocator, ctor_sym);
                                                const fmask = try numberParamMask(&types, mod, op.value) | (ctx.fn_float_param_masks.get(cname) orelse 0);
                                                try ctx.fn_float_param_masks.put(ctor_sym, fmask);
                                                const ptys = try computeFnParamTypes(allocator, &types, mod, op.value, true, fmask, null);
                                                try ctx.owned_param_slices.append(allocator, ptys);
                                                try ctx.fn_param_types.put(ctor_sym, ptys);
                                                try ctx.fn_nodes.put(ctor_sym, .{ .mod = mod, .node = op.value });
                                            }
                                        } else if (op.value != hir_mod.none_node_id and (mod.hir.kindOf(op.value) == .fn_decl or mod.hir.kindOf(op.value) == .fn_expr)) {
                                            const fp = hir_mod.fnDeclOf(&mod.hir, op.value);
                                            const is_st = op.is_static or fp.flags.is_static;
                                            const sym = if (fp.flags.is_getter)
                                                try std.fmt.allocPrint(allocator, "{s}__get_{s}", .{ cname, kname })
                                            else if (fp.flags.is_setter)
                                                try std.fmt.allocPrint(allocator, "{s}__set_{s}", .{ cname, kname })
                                            else if (is_st)
                                                try std.fmt.allocPrint(allocator, "{s}__static_{s}", .{ cname, kname })
                                            else
                                                try std.fmt.allocPrint(allocator, "{s}__{s}", .{ cname, kname });
                                            try ctx.owned_keys.append(allocator, sym);
                                            const fmask = if (fp.flags.is_setter) try numberParamMask(&types, mod, op.value) else try flow.paramMask(mod, op.value, kname, true);
                                            try ctx.fn_float_param_masks.put(sym, fmask);
                                            const ptys = try computeFnParamTypes(allocator, &types, mod, op.value, !is_st, fmask, null);
                                            try ctx.owned_param_slices.append(allocator, ptys);
                                            try ctx.fn_param_types.put(sym, ptys);
                                            try ctx.fn_nodes.put(sym, .{ .mod = mod, .node = op.value });
                                            const result = try ctx.fnResult(mod, op.value, null, if (is_st) 0 else sema.class_to_shape.get(cname) orelse 0);
                                            var rty: ir.ValType = if (fp.flags.is_setter) .void_t else result.ty;
                                            if (rty == .i64_t and flow.returnsFloat(mod, op.value)) rty = .f64_t;
                                            try ctx.fn_return_types.put(sym, rty);
                                            if (!fp.flags.is_setter) {
                                                if (result.shape) |rs| {
                                                    try ctx.fn_return_shapes.put(sym, rs);
                                                }
                                            }
                                            const prop_key = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ cname, kname });
                                            try ctx.owned_keys.append(allocator, prop_key);
                                            if (fp.flags.is_getter) {
                                                try ctx.class_getters.put(prop_key, sym);
                                            } else if (fp.flags.is_setter) {
                                                try ctx.class_setters.put(prop_key, sym);
                                            } else if (is_st) {
                                                try ctx.class_static_methods.put(prop_key, sym);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    },
                    else => {},
                }
            }
        }

        // Pass 0b: register module-level globals referenced by any function/class or exported across modules.
        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind != .json) ctx.optional_arity = @max(ctx.optional_arity, optionalArity(&mod.hir));
        }
        var fn_ident_refs = std.StringHashMap(void).init(allocator);
        defer fn_ident_refs.deinit();
        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == hir_mod.none_node_id or mod.hir.kindOf(mod.root) != .block_stmt) continue;
            for (hir_mod.blockStmts(&mod.hir, mod.root)) |raw_s| {
                const s = unwrapExport(&mod.hir, raw_s);
                if (s == hir_mod.none_node_id) continue;
                const k = mod.hir.kindOf(s);
                if (k == .fn_decl or k == .class_decl) {
                    const sp = mod.hir.spanOf(s);
                    if (sp.end <= mod.source.len and sp.start < sp.end) {
                        try scanSourceIdentifiers(mod.source[sp.start..sp.end], &fn_ident_refs);
                    }
                }
            }
        }
        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == hir_mod.none_node_id or mod.hir.kindOf(mod.root) != .block_stmt) continue;
            for (hir_mod.blockStmts(&mod.hir, mod.root)) |raw_s| {
                const is_exported = (mod.hir.kindOf(raw_s) == .export_decl);
                const s = unwrapExport(&mod.hir, raw_s);
                if (s == hir_mod.none_node_id) continue;
                const k = mod.hir.kindOf(s);
                if (k != .let_decl and k != .var_decl and k != .const_decl) continue;
                const vp = hir_mod.varDeclOf(&mod.hir, s);
                const vname = identText(&mod.hir, &mod.sint, vp.name) orelse continue;
                // The handler of a server can use the variable that holds the server, for example to close it.
                if (!is_exported and !fn_ident_refs.contains(vname) and !isHttpServer(&mod.hir, &mod.sint, vp.init)) continue;
                if (ctx.module_globals.contains(vname)) continue;
                var init_regex_id: ?cp_mod.RegexId = null;
                var function_module: ?mg.ModuleId = null;
                if (vp.init != hir_mod.none_node_id) {
                    const ik = mod.hir.kindOf(vp.init);
                    if (ik == .arrow_fn or ik == .fn_expr) {
                        if (k == .const_decl or !canChangeFunction(&mod.hir, vp.init) or !try isAssignedIn(allocator, mod, vname)) continue;
                        function_module = mod.id;
                    }
                    if (ik == .literal_regex) {
                        const sp = mod.hir.spanOf(vp.init);
                        if (sp.end <= mod.source.len and sp.end > sp.start + 1 and mod.source[sp.start] == '/') {
                            const raw = mod.source[sp.start..sp.end];
                            if (std.mem.lastIndexOfScalar(u8, raw, '/')) |close_idx| {
                                if (close_idx > 0) {
                                    init_regex_id = try ctx.const_pool.compileRegex(raw[1..close_idx], raw[close_idx + 1 ..]);
                                }
                            }
                        }
                        if (init_regex_id == null) continue;
                    }
                }
                var info = inferModuleGlobalInfo(mod, vp, sema, &ctx.fn_return_types, &ctx.fn_return_shapes, ctx.next_global_slot);
                if (init_regex_id) |rx_id| {
                    info.ty = .js_string_t;
                    info.regex_id = rx_id;
                }
                const t = try types.moduleVariable(.{ .mod = mod, .node = s });
                try ctx.noteGlobalNumbers(&info, mod, vp, t);
                if (info.ty == .i64_t) {
                    if (pointerType(t)) |ty| {
                        info.ty = ty;
                        if (t == .class) info.shape_id = t.class;
                    } else if (t == .boolean) {
                        info.ty = .bool_t;
                    } else if (t == .number and flow.float_vars.contains(vname)) {
                        info.ty = .f64_t;
                    } else if (t == .unknown and startsEmpty(&mod.hir, vp)) {
                        info.ty = .nanbox_t;
                    }
                }
                if (t == .maybe and holdsBoxed(t.maybe.*)) info.ty = .nanbox_t;
                if (t.present() == .function) info.ty = .nanbox_t;
                info.function_module = function_module;
                ctx.next_global_slot += 1;
                const owned_name = try allocator.dupe(u8, vname);
                try ctx.owned_keys.append(allocator, owned_name);
                try ctx.module_globals.put(owned_name, info);
            }
        }

        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == hir_mod.none_node_id) continue;
            try ctx.lowerModule(mod);
        }
        try ctx.finishShapeTable();
        return ctx.module_ir;
    }

    const FnResult = struct { ty: ir.ValType, shape: ?sema_mod.ShapeId };

    /// The representation of what `node` returns, from its annotation or else from its body.
    fn fnResult(self: *LowerContext, mod: *const mg.LoadedModule, node: NodeId, outer: ?*const static_types.Scope, this: sema_mod.ShapeId) !FnResult {
        var result: FnResult = .{
            .ty = inferFnReturnType(&mod.hir, &mod.sint, node, self.sema),
            .shape = inferFnReturnShape(&mod.hir, &mod.sint, node, self.sema),
        };
        if (hir_mod.fnDeclOf(&mod.hir, node).return_type != hir_mod.none_node_id) return result;
        const t = try self.types.?.resultOf(mod, node, outer, this);
        if (pointerType(t)) |ty| {
            result.ty = ty;
            if (t == .class) result.shape = t.class;
        } else if (t == .boolean) {
            result.ty = .bool_t;
        } else if (t == .maybe or t == .mixed) {
            result.ty = .nanbox_t;
        } else if (t == .number and result.ty == .i64_t and self.flow.?.mayReturnFraction(mod, node)) {
            // A closure returns what the variables around it hold, whose types are only known here.
            result.ty = .f64_t;
        }
        return result;
    }

    const shape_table_symbol = "__home_shape_table";

    /// Property reads by name need the field names of compiled objects at run time. Define the
    /// function that registers them, or drop the call to it when nothing reads by name.
    fn finishShapeTable(self: *LowerContext) !void {
        const call = self.shape_table_call orelse return;
        var used = std.AutoHashMap(sema_mod.ShapeId, void).init(self.allocator);
        defer used.deinit();
        var by_name = false;
        for (self.module_ir.functions.items) |*f| {
            for (f.insts.items) |inst| switch (inst.op) {
                .get_prop_ic, .set_prop_ic, .print_val, .print_val_raw => by_name = true,
                .call_static => {
                    if (inst.symbol) |s| {
                        if (std.mem.eql(u8, s, "__home_rt_has_prop_str") or
                            std.mem.eql(u8, s, "__home_rt_json_stringify_boxed") or
                            std.mem.eql(u8, s, "__home_rt_json_stringify_arr") or
                            std.mem.eql(u8, s, "__home_rt_console_print_packed_arr") or
                            std.mem.eql(u8, s, "__home_rt_inspect") or
                            std.mem.eql(u8, s, "__home_rt_http_res_write_head")) by_name = true;
                    }
                },
                .alloc_aot_obj => if (inst.shape_id > 0) try used.put(inst.shape_id, {}),
                else => {},
            };
        }
        if (!by_name or used.count() == 0) {
            const main = &self.module_ir.functions.items[call.function];
            const insts = &main.blocks.items[0].insts;
            const at = std.mem.indexOfScalar(ir.InstId, insts.items, call.inst).?;
            _ = insts.orderedRemove(at);
            main.insts.items[call.inst].dead = true;
            return;
        }
        var f = try ir.FunctionIr.init(self.allocator, shape_table_symbol, .void_t);
        errdefer f.deinit();
        const entry = try f.addBlock();
        const add = try f.internSymbol("__home_rt_shape_field");
        // In id order, so the same program always compiles to the same code.
        for (1..self.sema.shapes.items.len + self.dyn_shapes.items.len + 1) |id| {
            const sid: sema_mod.ShapeId = @intCast(id);
            if (!used.contains(sid)) continue;
            const shape = self.getShape(sid) orelse continue;
            const sid_v = try f.emit(entry, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = sid });
            if (shape.is_class) {
                const name = try f.emit(entry, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try self.module_ir.addString(shape.name) });
                const args = try f.emitCallArgs(&.{ sid_v, name });
                _ = try f.emit(entry, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try f.internSymbol("__home_rt_shape_name"), .args_start = args.start, .args_len = args.len });
            }
            for (shape.fields.items) |field| {
                const slot = try f.emit(entry, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = field.slot_index });
                var kind_packed: i64 = @backingInt(field.kind);
                if (field.kind == .js_array) {
                    const elements = try self.fieldElements(sid, field.name, field.slot_index) orelse ElementKind{ .leaf = .boxed };
                    kind_packed |= elements.code() << 8;
                }
                const kind = try f.emit(entry, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = kind_packed });
                const name = try f.emit(entry, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try self.module_ir.addString(field.name) });
                const args = try f.emitCallArgs(&.{ sid_v, slot, kind, name });
                _ = try f.emit(entry, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = add, .args_start = args.start, .args_len = args.len });
            }
        }
        const zero = try f.emit(entry, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        _ = try f.emit(entry, .{ .id = 0, .op = .ret, .ty = .void_t, .a = zero });
        try self.module_ir.functions.append(self.allocator, f);
    }

    fn putFnSig(self: *LowerContext, name: []const u8, rty: ir.ValType, rshape: ?sema_mod.ShapeId) !void {
        const key = try self.allocator.dupe(u8, name);
        try self.owned_keys.append(self.allocator, key);
        try self.fn_return_types.put(key, rty);
        if (rshape) |sid| try self.fn_return_shapes.put(key, sid);
    }

    fn getShape(self: *const LowerContext, sid: sema_mod.ShapeId) ?*const sema_mod.InferredShape {
        if (sid == 0) return null;
        if (sid <= self.sema.shapes.items.len) return &self.sema.shapes.items[sid - 1];
        const dyn_idx = sid - self.sema.shapes.items.len - 1;
        if (dyn_idx < self.dyn_shapes.items.len) return &self.dyn_shapes.items[dyn_idx];
        return null;
    }

    fn fieldMetaKey(sid: sema_mod.ShapeId, slot: u16) u64 {
        return (@as(u64, sid) << 32) | @as(u64, slot);
    }

    /// What the runtime has to know about the elements of the array in a field, if that is known.
    fn fieldElements(self: *LowerContext, sid: sema_mod.ShapeId, name: []const u8, slot: u16) !?ElementKind {
        const key = fieldMetaKey(sid, slot);
        if (self.field_elements.get(key)) |kind| return kind;
        const t = try self.types.?.member(.{ .class = sid }, name);
        const held = self.field_arr_types.get(key);
        if (held == null and t.element() == .unknown) return null;
        return self.elementKind(t, held orelse .i64_t, null);
    }

    /// Describe the elements of an array of static type `t`. `held` is how the array holds them,
    /// and `nested` how the arrays in it hold theirs.
    fn elementKind(self: *const LowerContext, t: StaticType, held: ir.ValType, nested: ?ir.ValType) ElementKind {
        var kind: ElementKind = .{};
        var array = t.present();
        while (true) {
            if (array == .typed) {
                kind.typed = array.typed;
                kind.leaf = if (array.typed.isFloat()) .float else .int;
                return kind;
            }
            const elem = array.element().present();
            const ty: ir.ValType = switch (kind.depth) {
                0 => held,
                1 => nested orelse .i64_t,
                else => .i64_t,
            };
            if ((elem == .array or elem == .typed or elem == .tuple or ty == .js_array_t) and kind.depth < std.math.maxInt(u4)) {
                kind.depth += 1;
                array = elem;
                continue;
            }
            kind.leaf = switch (ty) {
                .f64_t => .float,
                .js_string_t => .string,
                .bool_t => .boolean,
                .aot_obj_t => .object,
                .nanbox_t => .boxed,
                else => switch (elem) {
                    .number => if (self.flow.?.float_arrays) .float else .int,
                    .string => .string,
                    .boolean => .boolean,
                    .class, .declared, .literal => .object,
                    .mixed => .boxed,
                    else => .int,
                },
            };
            return kind;
        }
    }

    fn lowerModule(self: *LowerContext, mod: *const mg.LoadedModule) !void {
        if (mod.hir.kindOf(mod.root) != .block_stmt) return;
        const stmts = hir_mod.blockStmts(&mod.hir, mod.root);

        for (stmts) |raw_s| {
            const is_exp = (mod.hir.kindOf(raw_s) == .export_decl);
            const s = unwrapExport(&mod.hir, raw_s);
            if (s == hir_mod.none_node_id) continue;
            // Wire ModuleGraph tree-shaking: skip unreachable exported functions/classes in non-entry modules!
            if (is_exp and !mod.is_entry and self.graph.modules.items.len > 1) {
                var is_dead_export = false;
                for (mod.exports.items) |ex| {
                    if (ex.node_id == s and !ex.is_reachable) {
                        is_dead_export = true;
                        break;
                    }
                }
                if (is_dead_export) continue;
            }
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
                        const mk = mod.hir.kindOf(member);
                        if (mk == .object_property) {
                            const op = hir_mod.objectPropertyOf(&mod.hir, member);
                            if (op.is_method and op.value != hir_mod.none_node_id and (mod.hir.kindOf(op.value) == .fn_decl or mod.hir.kindOf(op.value) == .fn_expr)) {
                                const fp = hir_mod.fnDeclOf(&mod.hir, op.value);
                                const raw_mname = identText(&mod.hir, &mod.sint, op.key) orelse continue;
                                const is_st = op.is_static or fp.flags.is_static;
                                const sym = if (std.mem.eql(u8, raw_mname, "constructor"))
                                    try std.fmt.allocPrint(self.allocator, "{s}__ctor", .{cname})
                                else if (fp.flags.is_getter)
                                    try std.fmt.allocPrint(self.allocator, "{s}__get_{s}", .{ cname, raw_mname })
                                else if (fp.flags.is_setter)
                                    try std.fmt.allocPrint(self.allocator, "{s}__set_{s}", .{ cname, raw_mname })
                                else if (is_st)
                                    try std.fmt.allocPrint(self.allocator, "{s}__static_{s}", .{ cname, raw_mname })
                                else
                                    try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ cname, raw_mname });
                                defer self.allocator.free(sym);
                                var f = try self.lowerFunction(mod, sym, op.value, if (is_st) null else cname);
                                errdefer f.deinit();
                                try self.module_ir.functions.append(self.allocator, f);
                            }
                        } else if (mk == .fn_decl or mk == .fn_expr) {
                            const fp = hir_mod.fnDeclOf(&mod.hir, member);
                            const raw_mname = if (fp.flags.is_constructor) "ctor" else (identText(&mod.hir, &mod.sint, fp.name) orelse continue);
                            const sym = if (fp.flags.is_constructor)
                                try std.fmt.allocPrint(self.allocator, "{s}__ctor", .{cname})
                            else if (fp.flags.is_getter)
                                try std.fmt.allocPrint(self.allocator, "{s}__get_{s}", .{ cname, raw_mname })
                            else if (fp.flags.is_setter)
                                try std.fmt.allocPrint(self.allocator, "{s}__set_{s}", .{ cname, raw_mname })
                            else if (fp.flags.is_static)
                                try std.fmt.allocPrint(self.allocator, "{s}__static_{s}", .{ cname, raw_mname })
                            else
                                try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ cname, raw_mname });
                            defer self.allocator.free(sym);
                            var f = try self.lowerFunction(mod, sym, member, if (fp.flags.is_static) null else cname);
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
        var builder = FnBuilder.init(self, mod, &init_fn, try init_fn.addBlock(), null);
        builder.is_module_init = true;
        defer builder.deinit();
        try builder.scanVariables(mod.root);

        // Entry `main(argc, argv)` initializes `process.argv` and runs every non-entry
        // module initializer in topological `init_order` first.
        if (mod.is_entry) {
            try init_fn.param_types.appendSlice(self.allocator, &.{ .i64_t, .raw_ptr_t });
            const p_argc = try init_fn.emit(builder.cur_block, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
            const p_argv = try init_fn.emit(builder.cur_block, .{ .id = 0, .op = .param, .ty = .raw_ptr_t, .imm_i64 = 1 });
            const init_sym = try init_fn.internSymbol("__home_rt_process_init");
            const init_args = try init_fn.emitCallArgs(&.{ p_argc, p_argv });
            _ = try init_fn.emit(builder.cur_block, .{
                .id = 0,
                .op = .call_rt,
                .ty = .void_t,
                .symbol = init_sym,
                .args_start = init_args.start,
                .args_len = init_args.len,
            });
            self.shape_table_call = .{
                .function = self.module_ir.functions.items.len,
                .inst = try init_fn.emit(builder.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try init_fn.internSymbol(shape_table_symbol) }),
            };
            for (self.non_empty_mod_inits.items) |dep_id| {
                const dep_sym_owned = try std.fmt.allocPrint(self.allocator, "__mod_init_{d}", .{dep_id});
                defer self.allocator.free(dep_sym_owned);
                const dep_sym = try init_fn.internSymbol(dep_sym_owned);
                _ = try init_fn.emit(builder.cur_block, .{
                    .id = 0,
                    .op = .call_static,
                    .ty = .void_t,
                    .symbol = dep_sym,
                });
            }
        }

        var had_top_stmt = false;
        // Initialize static class fields in declaration order before top-level statements run.
        for (stmts) |raw_s| {
            const s = unwrapExport(&mod.hir, raw_s);
            if (s == hir_mod.none_node_id or mod.hir.kindOf(s) != .class_decl) continue;
            const cp = hir_mod.classOf(&mod.hir, s);
            const cname = identText(&mod.hir, &mod.sint, cp.name) orelse continue;
            for (hir_mod.classMembers(&mod.hir, s)) |member| {
                if (mod.hir.kindOf(member) != .object_property) continue;
                const op = hir_mod.objectPropertyOf(&mod.hir, member);
                if (!op.is_static or op.is_method or op.value == hir_mod.none_node_id) continue;
                const kname = identText(&mod.hir, &mod.sint, op.key) orelse continue;
                const pkey = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ cname, kname });
                defer self.allocator.free(pkey);
                if (self.class_static_fields.get(pkey)) |ginfo| {
                    had_top_stmt = true;
                    const iv = try builder.lowerExpr(op.value);
                    try builder.emitGlobalStore(ginfo, iv);
                }
            }
        }
        for (stmts) |raw_s| {
            const s = unwrapExport(&mod.hir, raw_s);
            if (s == hir_mod.none_node_id) continue;
            const k = mod.hir.kindOf(s);
            if (k == .fn_decl or k == .class_decl or k == .interface_decl or k == .type_alias_decl or k == .import_decl) continue;
            had_top_stmt = true;
            try builder.lowerStmt(s);
        }
        if (!builder.blockHasTerminator(builder.cur_block)) {
            // Drain pending async microtasks & timers before exiting `main`.
            if (mod.is_entry) {
                const drain_sym = try init_fn.internSymbol("__home_rt_drain_event_loop");
                _ = try init_fn.emit(builder.cur_block, .{
                    .id = 0,
                    .op = .call_rt,
                    .ty = .void_t,
                    .symbol = drain_sym,
                });
            }
            const z = try init_fn.emit(builder.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            _ = try init_fn.emit(builder.cur_block, .{ .id = 0, .op = .ret, .ty = .void_t, .a = z });
        }
        if (!mod.is_entry and had_top_stmt) {
            try self.non_empty_mod_inits.append(self.allocator, mod.id);
        }
        if (self.shape_table_call) |*call| call.function = self.module_ir.functions.items.len;
        try self.module_ir.functions.append(self.allocator, init_fn);
    }

    fn lowerFunction(
        self: *LowerContext,
        mod: *const mg.LoadedModule,
        sym_name: []const u8,
        fn_id: NodeId,
        class_name: ?[]const u8,
    ) !ir.FunctionIr {
        return self.lowerFunctionWithCaptures(mod, sym_name, fn_id, class_name, &.{}, null);
    }

    /// Record the signatures of a function lowered from a closure expression named `tag`.
    fn declareClosure(self: *LowerContext, mod: *const mg.LoadedModule, sym: []const u8, tag: []const u8, node: NodeId, outer: *const static_types.Scope) !void {
        const ret = (try self.fnResult(mod, node, outer, 0)).ty;
        try self.fn_nodes.put(sym, .{ .mod = mod, .node = node });
        try self.callback_sigs.put(sym, try self.callbackSig(mod, node, outer, ret));
        const flow = self.flow.?;
        const mask = try flow.paramMask(mod, node, tag, false);
        try self.fn_float_param_masks.put(sym, mask);
        const params = try computeFnParamTypes(self.allocator, self.types.?, mod, node, false, mask, null);
        {
            errdefer self.allocator.free(params);
            try self.owned_param_slices.append(self.allocator, params);
        }
        try self.fn_param_types.put(sym, params);
        try self.fn_return_types.put(sym, if (ret == .i64_t and flow.returnsFloat(mod, node)) .f64_t else ret);
    }

    /// The signature callers use that do not know which function they call. They pass numbers as i64,
    /// or as boxed doubles when one may be a fraction.
    fn callbackSig(self: *LowerContext, mod: *const mg.LoadedModule, node: NodeId, outer: ?*const static_types.Scope, ret: ir.ValType) !CallbackSig {
        const types = self.types.?;
        const params = try computeFnParamTypes(self.allocator, types, mod, node, false, 0, null);
        {
            errdefer self.allocator.free(params);
            try self.owned_param_slices.append(self.allocator, params);
        }
        if (!self.flow.?.float_callbacks) return .{ .params = params, .ret = ret };
        const hir = &mod.hir;
        const fp = hir_mod.fnDeclOf(hir, node);
        for (params, hir_mod.fnParams(hir, node), 0..) |*ty, pid, i| {
            if (!isNumeric(ty.*) or types.http_params.get(mod.id, node, i) != null) continue;
            const pp = hir_mod.parameterOf(hir, pid);
            const is_annotated = pp.type_annotation != hir_mod.none_node_id;
            const t = if (is_annotated) try types.fromNode(mod, pp.type_annotation) else try types.defaultType(mod, node, i);
            const is_pointer = if (identText(hir, &mod.sint, pp.name)) |name| try isUsedAsObject(self.allocator, hir, &mod.sint, fp.body, name) else false;
            if (t == .number or (t == .unknown and !is_annotated and !is_pointer)) ty.* = .nanbox_t;
        }
        var boxed_ret = ret;
        if (isNumeric(ret)) {
            const t = if (fp.return_type != hir_mod.none_node_id) try types.fromNode(mod, fp.return_type) else try types.resultOf(mod, node, outer, 0);
            if (t == .number or (t == .unknown and fp.return_type == hir_mod.none_node_id and !self.flow.?.returnsOpaque(mod, node))) boxed_ret = .nanbox_t;
        }
        return .{ .params = params, .ret = boxed_ret };
    }

    /// Number arrays and maps in a global hold f64 when fractions can get into arrays.
    fn noteGlobalNumbers(self: *LowerContext, info: *ModuleGlobalInfo, mod: *const mg.LoadedModule, vp: hir_mod.VarDeclPayload, t: StaticType) !void {
        if (t.holdsMixed()) {
            info.ty = .js_array_t;
            info.array_elem_type = .nanbox_t;
        }
        if (t == .map) {
            info.ty = .raw_ptr_t;
            info.map_type = t;
            info.map_key_type = self.mapPartType(t.map[0]);
            info.map_val_type = self.mapPartType(t.map[1]);
        }
        if (!self.flow.?.float_arrays) return;
        if (t.holdsNumbers()) info.array_elem_type = if (t.array.* == .number) .f64_t else .js_array_t;
        if (info.map_key_type == null) return;
        const numbers = try self.mapNumbers(mod, vp.type_annotation, vp.init);
        if (numbers.key) info.map_key_type = .f64_t;
        if (numbers.value) info.map_val_type = .f64_t;
    }

    /// How a map holds its keys or values of type `t`.
    fn mapPartType(self: *const LowerContext, t: StaticType) ir.ValType {
        return pointerType(t.present()) orelse if (t == .number and self.flow.?.float_arrays) .f64_t else .i64_t;
    }

    const MapNumbers = struct { key: bool = false, value: bool = false };

    /// Which of the keys and values of a `Map` or `Set` are numbers, going by the type arguments of
    /// its annotation or of the `new` expression.
    fn mapNumbers(self: *LowerContext, mod: *const mg.LoadedModule, annotation: NodeId, init_node: NodeId) !MapNumbers {
        const hir = &mod.hir;
        var args: []const NodeId = &.{};
        if (annotation != hir_mod.none_node_id and hir.kindOf(annotation) == .type_ref) args = hir_mod.typeRefArgs(hir, annotation);
        if (args.len == 0 and init_node != hir_mod.none_node_id and hir.kindOf(init_node) == .new_expr) args = hir_mod.callTypeArgs(hir, init_node);
        return .{
            .key = args.len > 0 and try self.types.?.fromNode(mod, args[0]) == .number,
            .value = args.len > 1 and try self.types.?.fromNode(mod, args[1]) == .number,
        };
    }

    /// Symbol to store in a closure for function `name`: the function itself, or an adapter with its
    /// callback signature when the direct one differs. The adapter passes a captured environment on.
    fn callbackSymbol(self: *LowerContext, name: []const u8, has_env: bool) ![]const u8 {
        if (self.callback_adapters.get(name)) |sym| return sym;
        const sig = self.callback_sigs.get(name) orelse return name;
        const params = self.fn_param_types.get(name) orelse return name;
        const ret = self.fn_return_types.get(name) orelse return name;
        const decl = self.fn_nodes.get(name);
        const has_optional = if (decl) |d| hasOptionalParams(&d.mod.hir, d.node) else false;
        if (!has_optional and ret == sig.ret and std.mem.eql(ir.ValType, params, sig.params)) return name;

        const sym = try std.fmt.allocPrint(self.allocator, "__cb_{s}", .{name});
        {
            errdefer self.allocator.free(sym);
            try self.owned_keys.append(self.allocator, sym);
        }
        try self.callback_adapters.put(name, sym);
        var f = try ir.FunctionIr.init(self.allocator, sym, sig.ret);
        errdefer f.deinit();
        const entry = try f.addBlock();
        // The environment register must be read before anything can overwrite it.
        const env = if (has_env) try f.emit(entry, .{ .id = 0, .op = .load_closure_env, .ty = .aot_obj_t }) else ir.NONE_VAL;
        const args = try self.allocator.alloc(ir.ValueId, sig.params.len);
        defer self.allocator.free(args);
        for (sig.params, 0..) |ty, i| {
            try f.param_types.append(self.allocator, ty);
            args[i] = try f.emit(entry, .{ .id = 0, .op = .param, .ty = ty, .imm_i64 = @intCast(i) });
        }
        var block = entry;
        if (has_optional) {
            var builder = FnBuilder.init(self, decl.?.mod, &f, entry, null);
            defer builder.deinit();
            for (args, params, 0..) |*arg, want, i| arg.* = try builder.givenOrDefault(decl.?, i, arg.*, args, want);
            block = builder.cur_block;
        } else {
            for (args, params) |*arg, want| arg.* = try emitCallbackAs(&f, entry, arg.*, want);
        }
        const direct = if (has_env)
            try f.emit(block, .{ .id = 0, .op = .alloc_closure, .ty = .js_closure_t, .a = env, .symbol = try f.internSymbol(name) })
        else
            ir.NONE_VAL;
        const span = try f.emitCallArgs(args);
        const result = try f.emit(block, .{
            .id = 0,
            .op = if (has_env) .call_closure else .call_static,
            .ty = ret,
            .a = direct,
            .symbol = if (has_env) null else try f.internSymbol(name),
            .args_start = span.start,
            .args_len = span.len,
        });
        _ = try f.emit(block, .{ .id = 0, .op = .ret, .ty = .void_t, .a = try emitCallbackAs(&f, block, result, sig.ret) });
        try self.module_ir.functions.append(self.allocator, f);
        return sym;
    }

    fn lowerFunctionWithCaptures(
        self: *LowerContext,
        mod: *const mg.LoadedModule,
        sym_name: []const u8,
        fn_id: NodeId,
        class_name: ?[]const u8,
        captures: []const CaptureSpec,
        outer_types: ?*const static_types.Names,
    ) !ir.FunctionIr {
        const fp = hir_mod.fnDeclOf(&mod.hir, fn_id);
        const ret_ty = self.fn_return_types.get(sym_name) orelse inferFnReturnType(&mod.hir, &mod.sint, fn_id, self.sema);
        var f = try ir.FunctionIr.init(self.allocator, sym_name, ret_ty);
        errdefer f.deinit();
        f.is_async = fp.flags.is_async;
        f.is_generator = fp.flags.is_generator;

        const entry = try f.addBlock();
        var builder = FnBuilder.init(self, mod, &f, entry, class_name);
        defer builder.deinit();
        try builder.scanVariables(fp.body);
        if (ret_ty == .aot_obj_t) {
            try builder.scanNullableObjReturnKeys(fp.body);
        }
        if (fp.return_type != hir_mod.none_node_id) builder.result_type = try self.types.?.fromNode(mod, fp.return_type);

        if (outer_types) |names| {
            builder.local_types.deinit();
            builder.local_types = try names.clone();
        }

        // Emit `load_closure_env` FIRST in `entry` so the hidden env register (`x15`/`r11`) is captured before any other op!
        const closure_env_v: ?ir.ValueId = if (captures.len > 0)
            try f.emit(entry, .{ .id = 0, .op = .load_closure_env, .ty = .aot_obj_t })
        else
            null;

        const body_uses_floats = subtreeHasFloat(&mod.hir, &mod.sint, fp.body);
        const float_arg_mask = self.fn_float_param_masks.get(sym_name) orelse 0;
        const param_hints = self.fn_param_hints.get(sym_name);

        const AssignedParam = struct { name: []const u8, value: ir.ValueId, to_f64: bool };
        var assigned_params: std.ArrayListUnmanaged(AssignedParam) = .empty;
        defer assigned_params.deinit(self.allocator);
        const PatternParam = struct { pattern: NodeId, value: ir.ValueId, shape: ?sema_mod.ShapeId, type: StaticType };
        var pattern_params: std.ArrayListUnmanaged(PatternParam) = .empty;
        defer pattern_params.deinit(self.allocator);

        var p_idx: i64 = 0;
        if (class_name) |cn| {
            try f.param_types.append(self.allocator, .aot_obj_t);
            const this_v = try f.emit(entry, .{ .id = 0, .op = .param, .ty = .aot_obj_t, .imm_i64 = p_idx });
            try builder.env.put("this", this_v);
            if (self.sema.class_to_shape.get(cn)) |sid| {
                try builder.local_shapes.put("this", sid);
                try builder.val_shapes.put(this_v, sid);
            }
            p_idx += 1;
        }
        for (hir_mod.fnParams(&mod.hir, fn_id), 0..) |pid, user_pi| {
            const pp = hir_mod.parameterOf(&mod.hir, pid);
            const pnk = if (pp.name != hir_mod.none_node_id) mod.hir.kindOf(pp.name) else .identifier;
            const is_pat_param = (pnk == .array_pattern or pnk == .object_pattern);
            const pname = identText(&mod.hir, &mod.sint, pp.name) orelse "_arg";
            var pty = if (pp.flags.is_rest or pnk == .array_pattern)
                ir.ValType.js_array_t
            else if (pnk == .object_pattern)
                ir.ValType.aot_obj_t
            else
                typeFromHir(&mod.hir, &mod.sint, pp.type_annotation, self.sema);
            const has_float_call_arg = user_pi < 64 and ((float_arg_mask >> @intCast(user_pi)) & 1) != 0;
            const hint: ?ParamHint = if (param_hints) |hs| (if (user_pi < hs.len) hs[user_pi] else null) else null;
            // Monomorphic untyped-JS & `: number` float parameter specialization!
            if (!pp.flags.is_rest and !is_pat_param and pp.type_annotation == hir_mod.none_node_id and pty == .nanbox_t) {
                if (hint) |h| {
                    if (h.ty) |hty| {
                        pty = hty;
                    } else {
                        pty = untypedParamType(&mod.hir, &mod.sint, pp, try self.types.?.defaultType(mod, fn_id, user_pi), body_uses_floats or has_float_call_arg);
                    }
                } else {
                    pty = untypedParamType(&mod.hir, &mod.sint, pp, try self.types.?.defaultType(mod, fn_id, user_pi), body_uses_floats or has_float_call_arg);
                }
            } else if (!pp.flags.is_rest and !is_pat_param and pty == .i64_t and has_float_call_arg and isNumberTypeAnnotation(&mod.hir, &mod.sint, pp.type_annotation)) {
                pty = .f64_t;
            }
            const http_param = self.types.?.http_params.get(mod.id, fn_id, user_pi);
            if (http_param != null and !is_pat_param) pty = http_param.?.valType();
            try f.param_types.append(self.allocator, pty);
            const pv = try f.emit(entry, .{ .id = 0, .op = .param, .ty = pty, .imm_i64 = p_idx });
            if (http_param == .response) {
                try builder.http_res_vals.put(pv, {});
            }
            var param_sid: ?sema_mod.ShapeId = null;
            if (typeRefName(&mod.hir, &mod.sint, pp.type_annotation)) |tn| {
                if (self.sema.class_to_shape.get(tn)) |sid| {
                    param_sid = sid;
                    try builder.val_shapes.put(pv, sid);
                }
            }
            if (param_sid == null and pty == .aot_obj_t) {
                if (hint) |h| {
                    if (h.obj_source_fn) |osfn| {
                        if (self.fn_return_shapes.get(osfn)) |rsid| {
                            param_sid = rsid;
                            try builder.val_shapes.put(pv, rsid);
                        }
                    }
                }
            }
            if (pp.type_annotation != hir_mod.none_node_id and mod.hir.kindOf(pp.type_annotation) == .array_type) {
                const at = hir_mod.arrayTypeOf(&mod.hir, pp.type_annotation);
                const ety = typeFromHir(&mod.hir, &mod.sint, at.element, self.sema);
                try builder.array_elem_types.put(pv, if (ety == .f64_t) .f64_t else if (ety == .js_string_t) .js_string_t else .i64_t);
            } else if (pp.flags.is_rest) {
                try builder.array_elem_types.put(pv, .i64_t);
            } else if (pty == .js_array_t) {
                if (hint) |h| {
                    if (h.arr_elem_source_fn) |sfn| {
                        if (self.fn_return_arr_types.get(sfn)) |aet| {
                            try builder.array_elem_types.put(pv, aet);
                        } else if (h.arr_elem_ty) |aet| {
                            try builder.array_elem_types.put(pv, aet);
                        }
                        if (self.fn_return_arr_shapes.get(sfn)) |asid| {
                            try builder.array_elem_shapes.put(pv, asid);
                        }
                    } else if (h.arr_elem_ty) |aet| {
                        try builder.array_elem_types.put(pv, aet);
                    }
                }
            }
            const ptype = try builder.paramType(pp, try self.types.?.defaultType(mod, fn_id, user_pi));
            if (param_sid == null and ptype == .maybe and ptype.maybe.* == .class) {
                param_sid = ptype.maybe.class;
                try builder.val_shapes.put(pv, param_sid.?);
            }
            _ = try builder.toNumberArray(pv, ptype, false);
            try builder.noteArray(pv, ptype);
            if (pty == .js_array_t and ptype.holdsMixed()) try builder.array_elem_types.put(pv, .nanbox_t);
            if (is_pat_param) {
                // Taking a value apart can call the runtime, which overwrites the parameters not read yet.
                try pattern_params.append(self.allocator, .{ .pattern = pp.name, .value = pv, .shape = param_sid, .type = ptype });
            } else {
                try builder.env.put(pname, pv);
                if (param_sid) |sid| try builder.local_shapes.put(pname, sid);
                try builder.local_types.put(pname, ptype);
                if (builder.assigned.contains(pname)) {
                    // Wait until all parameters are read: storing one may overwrite the others.
                    const holds_fraction = pty == .i64_t and self.flow.?.float_params.contains(.{ .module = mod.id, .node = pid });
                    try assigned_params.append(self.allocator, .{ .name = pname, .value = pv, .to_f64 = holds_fraction });
                }
            }
            p_idx += 1;
        }

        // Unpack captured outer bindings from closure environment slots (0..captures.len-1).
        if (closure_env_v) |env_ptr| {
            for (captures, 0..) |cap, ci| {
                const loaded = try f.emit(entry, .{
                    .id = 0,
                    .op = .load_field,
                    .ty = cap.ty,
                    .a = env_ptr,
                    .slot_index = @intCast(ci),
                });
                try builder.putNotes(loaded, cap.notes);
                if (cap.is_cell) {
                    try builder.boxed_cells.put(cap.name, loaded);
                    try builder.boxed_cell_types.put(cap.name, cap.cell_ty);
                    if (cap.shape_id) |sid| try builder.local_shapes.put(cap.name, sid);
                } else {
                    try builder.env.put(cap.name, loaded);
                    if (cap.shape_id) |sid| {
                        try builder.local_shapes.put(cap.name, sid);
                        try builder.val_shapes.put(loaded, sid);
                    }
                }
            }
        }

        // A parameter that is assigned to is a variable like any other.
        for (assigned_params.items) |p| {
            try builder.bindLocalValue(p.name, if (p.to_f64) try builder.toF64(p.value) else p.value, true);
        }
        for (pattern_params.items) |p| try builder.bindDestructurePattern(p.pattern, p.value, p.shape, p.type, true);

        if (fp.body != hir_mod.none_node_id) {
            if (mod.hir.kindOf(fp.body) == .block_stmt) {
                try builder.lowerStmt(fp.body);
            } else {
                // Arrow expression body: `(x) => x * 2`
                const raw = try builder.toNumberArray(try builder.lowerExpr(fp.body), builder.result_type, false);
                const rv = try builder.coerceReturn(raw, f.return_type);
                _ = try f.emit(builder.cur_block, .{ .id = 0, .op = .ret, .ty = .void_t, .a = rv });
            }
        }
        if (!builder.blockHasTerminator(builder.cur_block)) {
            const z = try f.emit(builder.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            _ = try f.emit(builder.cur_block, .{ .id = 0, .op = .ret, .ty = .void_t, .a = z });
        }
        return f;
    }
};

const KnownClosure = struct {
    symbol: []const u8,
    /// Closure value that has the function's direct signature, without the adapter.
    direct: ir.ValueId,
};

/// Whether the call `id` is `http.createServer(...)`.
pub fn isCreateHttpServer(hir: *const Hir, sint: *const StringInterner, id: NodeId) bool {
    const callee = hir_mod.callOf(hir, id).callee;
    if (hir.kindOf(callee) != .member_access) return false;
    const mp = hir_mod.memberOf(hir, callee);
    return std.mem.eql(u8, sint.get(mp.name), "createServer") and std.mem.eql(u8, objBindingName(hir, sint, mp.object) orelse "", "http");
}

/// Whether `id` is `http.createServer(...)`, or that with `.listen(...)` after it.
fn isHttpServer(hir: *const Hir, sint: *const StringInterner, id: NodeId) bool {
    if (id == hir_mod.none_node_id or hir.kindOf(id) != .call_expr) return false;
    if (isCreateHttpServer(hir, sint, id)) return true;
    const callee = hir_mod.callOf(hir, id).callee;
    if (hir.kindOf(callee) != .member_access) return false;
    const mp = hir_mod.memberOf(hir, callee);
    return std.mem.eql(u8, sint.get(mp.name), "listen") and isHttpServer(hir, sint, mp.object);
}

const CallbackSig = struct {
    params: []const ir.ValType,
    ret: ir.ValType,
};

/// Convert between the two representations of a JavaScript number; other types pass through.
fn emitNumberAs(f: *ir.FunctionIr, block: ir.BlockId, v: ir.ValueId, want: ir.ValType) !ir.ValueId {
    const have = f.insts.items[v].ty;
    if (want == .f64_t and (have == .i64_t or have == .i32_t or have == .bool_t)) {
        return f.emit(block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = v });
    }
    if ((want == .i64_t or want == .i32_t) and have == .f64_t) {
        return f.emit(block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = v });
    }
    return v;
}

/// Convert between a function's own types and those of its callback signature.
fn emitCallbackAs(f: *ir.FunctionIr, block: ir.BlockId, v: ir.ValueId, want: ir.ValType) !ir.ValueId {
    const have = f.insts.items[v].ty;
    if (have == .nanbox_t and isNumeric(want)) {
        const n = try f.emit(block, .{ .id = 0, .op = .unbox_f64, .ty = .f64_t, .a = v });
        return emitNumberAs(f, block, n, want);
    }
    if (want == .nanbox_t) switch (have) {
        .f64_t => return f.emit(block, .{ .id = 0, .op = .box_f64, .ty = .nanbox_t, .a = v }),
        .i64_t, .i32_t => return f.emit(block, .{ .id = 0, .op = .box_i64, .ty = .nanbox_t, .a = v }),
        else => return v,
    };
    return emitNumberAs(f, block, v, want);
}

/// Array methods that run a callback written in place without calling it.
const inline_array_methods = std.StaticStringMap(void).initComptime(.{
    .{"forEach"}, .{"map"},  .{"flatMap"}, .{"filter"},    .{"reduce"},   .{"reduceRight"},
    .{"every"},   .{"some"}, .{"find"},    .{"findIndex"}, .{"findLast"}, .{"findLastIndex"},
});

/// Built-in objects whose functions take arrays of integers, such as bytes.
const integer_array_users = std.StaticStringMap(void).initComptime(.{
    .{"Buffer"},     .{"Uint8Array"}, .{"Int8Array"},   .{"Uint8ClampedArray"}, .{"Uint16Array"},
    .{"Int16Array"}, .{"Int32Array"}, .{"Uint32Array"}, .{"String"},            .{"crypto"},
});

pub fn runsCallbackInline(method: []const u8) bool {
    return inline_array_methods.has(method) or std.mem.eql(u8, method, "from") or
        std.mem.eql(u8, method, "groupBy") or std.mem.eql(u8, method, "getOrInsertComputed");
}

/// Append the statements and expressions directly inside `id`. Names being declared, property names
/// and types are left out.
pub fn appendChildren(allocator: std.mem.Allocator, hir: *const Hir, id: NodeId, out: *std.ArrayListUnmanaged(NodeId)) !void {
    if (id == hir_mod.none_node_id) return;
    switch (hir.kindOf(id)) {
        .export_decl => try out.append(allocator, hir_mod.exportOf(hir, id).decl),
        .block_stmt => try out.appendSlice(allocator, hir_mod.blockStmts(hir, id)),
        .let_decl, .const_decl, .var_decl => {
            const p = hir_mod.varDeclOf(hir, id);
            if (p.name != hir_mod.none_node_id and hir.kindOf(p.name) != .identifier) try out.append(allocator, p.name);
            try out.append(allocator, p.init);
        },
        .fn_decl, .fn_expr, .arrow_fn => {
            for (hir_mod.fnParams(hir, id)) |pid| {
                const p = hir_mod.parameterOf(hir, pid);
                if (p.name != hir_mod.none_node_id and hir.kindOf(p.name) != .identifier) try out.append(allocator, p.name);
                try out.append(allocator, p.default_value);
            }
            try out.append(allocator, hir_mod.fnDeclOf(hir, id).body);
        },
        .return_stmt => try out.append(allocator, hir_mod.returnOf(hir, id).value),
        .throw_stmt => try out.append(allocator, hir_mod.throwOf(hir, id).value),
        .labeled_stmt => try out.append(allocator, hir_mod.labeledStmtOf(hir, id).body),
        .if_stmt => {
            const p = hir_mod.ifOf(hir, id);
            try out.appendSlice(allocator, &.{ p.cond, p.then_branch, p.else_branch });
        },
        .while_stmt, .do_while_stmt => {
            const p = hir_mod.whileOf(hir, id);
            try out.appendSlice(allocator, &.{ p.cond, p.body });
        },
        .for_stmt => {
            const p = hir_mod.forStmtOf(hir, id);
            try out.appendSlice(allocator, &.{ p.init, p.cond, p.update, p.body });
        },
        .for_of_stmt, .for_in_stmt => {
            const p = hir_mod.forInOf(hir, id);
            try out.appendSlice(allocator, &.{ p.target, p.source, p.body });
        },
        .try_stmt => {
            const p = hir_mod.tryOf(hir, id);
            try out.appendSlice(allocator, &.{ p.block, p.catch_block, p.finally_block });
        },
        .switch_stmt => {
            const p = hir_mod.switchOf(hir, id);
            try out.append(allocator, p.discriminant);
            for (hir.childSlice(p.cases_start, p.cases_len)) |cid| {
                const c = hir_mod.switchCaseOf(hir, cid);
                try out.append(allocator, c.value);
                try out.appendSlice(allocator, hir.childSlice(c.stmts_start, c.stmts_len));
            }
        },
        .binary_op => {
            const p = hir_mod.binopOf(hir, id);
            try out.appendSlice(allocator, &.{ p.lhs, p.rhs });
        },
        .logical_op => {
            const p = hir_mod.logicalOf(hir, id);
            try out.appendSlice(allocator, &.{ p.lhs, p.rhs });
        },
        .unary_op => try out.append(allocator, hir_mod.unaryOf(hir, id).operand),
        .update_op => try out.append(allocator, hir.update_payloads.items[hir.payloads.items[id]].operand),
        .assignment => {
            const p = hir_mod.assignmentOf(hir, id);
            try out.appendSlice(allocator, &.{ p.target, p.value });
        },
        .conditional => {
            const p = hir_mod.conditionalOf(hir, id);
            try out.appendSlice(allocator, &.{ p.cond, p.then_branch, p.else_branch });
        },
        .call_expr, .new_expr => {
            try out.append(allocator, hir_mod.callOf(hir, id).callee);
            try out.appendSlice(allocator, hir_mod.callArgs(hir, id));
        },
        .member_access => try out.append(allocator, hir_mod.memberOf(hir, id).object),
        .element_access => {
            const p = hir_mod.elementOf(hir, id);
            try out.appendSlice(allocator, &.{ p.object, p.index });
        },
        .template_literal => try out.appendSlice(allocator, hir_mod.templateLiteralExprs(hir, id)),
        .array_literal => {
            const p = hir_mod.arrayLiteralOf(hir, id);
            try out.appendSlice(allocator, hir.childSlice(p.elements_start, p.elements_len));
        },
        .array_pattern, .object_pattern => try out.appendSlice(allocator, hir_mod.patternElements(hir, id)),
        .object_literal => {
            const p = hir_mod.objectLiteralOf(hir, id);
            try out.appendSlice(allocator, hir.childSlice(p.props_start, p.props_len));
        },
        .object_property => {
            const p = hir_mod.objectPropertyOf(hir, id);
            if (p.is_computed or p.value == hir_mod.none_node_id) try out.append(allocator, p.key);
            try out.append(allocator, p.value);
        },
        .as_expr, .satisfies_expr, .type_assertion, .non_null_expr => try out.append(allocator, hir_mod.asExpressionOf(hir, id).expr),
        .spread => try out.append(allocator, hir_mod.spreadOf(hir, id).expression),
        .await_expr => try out.append(allocator, hir_mod.awaitExprOf(hir, id).expr),
        .yield_expr => try out.append(allocator, hir_mod.yieldExprOf(hir, id).expr),
        else => {},
    }
}

/// Whether `node` reads a member of the variable `name`, which is then not a number.
fn isUsedAsObject(allocator: std.mem.Allocator, hir: *const Hir, sint: *const StringInterner, node: NodeId, name: []const u8) anyerror!bool {
    if (node == hir_mod.none_node_id) return false;
    const object: NodeId = switch (hir.kindOf(node)) {
        .member_access => if (number_methods.has(sint.get(hir_mod.memberOf(hir, node).name))) hir_mod.none_node_id else hir_mod.memberOf(hir, node).object,
        .element_access => hir_mod.elementOf(hir, node).object,
        else => hir_mod.none_node_id,
    };
    if (identText(hir, sint, object)) |used| if (std.mem.eql(u8, used, name)) return true;
    var children: std.ArrayListUnmanaged(NodeId) = .empty;
    defer children.deinit(allocator);
    try appendChildren(allocator, hir, node, &children);
    for (children.items) |child| if (try isUsedAsObject(allocator, hir, sint, child, name)) return true;
    return false;
}

const number_methods = std.StaticStringMap(void).initComptime(.{ .{"toFixed"}, .{"toString"}, .{"toPrecision"}, .{"toExponential"}, .{"valueOf"} });

/// Whether a variable that may also be empty keeps values of type `t` boxed. Pointers to other
/// things are kept as they are.
fn holdsBoxed(t: StaticType) bool {
    return t == .string or t == .number or t == .boolean;
}

/// Whether a variable that starts as the function `node` can be given other functions. Only a call
/// that knows its function can collect the arguments of a rest parameter.
fn canChangeFunction(hir: *const Hir, node: NodeId) bool {
    for (hir_mod.fnParams(hir, node)) |id| if (hir_mod.parameterOf(hir, id).flags.is_rest) return false;
    return true;
}

fn hasOptionalParams(hir: *const Hir, node: NodeId) bool {
    for (hir_mod.fnParams(hir, node)) |id| {
        const param = hir_mod.parameterOf(hir, id);
        if (param.default_value != hir_mod.none_node_id or param.flags.is_optional) return true;
    }
    return false;
}

/// The most parameters that a function with optional ones has.
fn optionalArity(hir: *const Hir) usize {
    var most: usize = 0;
    for (0..hir.nodeCount()) |index| {
        const id: NodeId = @intCast(index);
        if (id == hir_mod.none_node_id) continue;
        switch (hir.kindOf(id)) {
            .fn_decl, .fn_expr, .arrow_fn => if (hasOptionalParams(hir, id)) {
                most = @max(most, hir_mod.fnParams(hir, id).len);
            },
            else => {},
        }
    }
    return most;
}

/// Whether anything in `mod` assigns to a variable called `name`.
fn isAssignedIn(allocator: std.mem.Allocator, mod: *const mg.LoadedModule, name: []const u8) !bool {
    var assigned = std.StringHashMap(void).init(allocator);
    defer assigned.deinit();
    for (0..mod.hir.nodeCount()) |index| {
        const id: NodeId = @intCast(index);
        if (id == hir_mod.none_node_id) continue;
        switch (mod.hir.kindOf(id)) {
            .assignment => try collectAssigned(allocator, &mod.hir, &mod.sint, hir_mod.assignmentOf(&mod.hir, id).target, &assigned),
            .for_of_stmt, .for_in_stmt => try collectAssigned(allocator, &mod.hir, &mod.sint, hir_mod.forInOf(&mod.hir, id).target, &assigned),
            else => {},
        }
    }
    return assigned.contains(name);
}

/// Add the variables that an assignment to `target` changes to `names`.
fn collectAssigned(allocator: std.mem.Allocator, hir: *const Hir, sint: *const StringInterner, target: NodeId, names: *std.StringHashMap(void)) anyerror!void {
    if (target == hir_mod.none_node_id) return;
    switch (hir.kindOf(target)) {
        .identifier => if (identText(hir, sint, target)) |name| try names.put(name, {}),
        .member_access, .element_access, .let_decl, .const_decl, .var_decl => {},
        else => {
            var children: std.ArrayListUnmanaged(NodeId) = .empty;
            defer children.deinit(allocator);
            try appendChildren(allocator, hir, target, &children);
            for (children.items) |child| try collectAssigned(allocator, hir, sint, child, names);
        },
    }
}

/// Whether a variable starts as `null` or `undefined`, without a type that says what it holds later.
fn startsEmpty(hir: *const Hir, vp: hir_mod.VarDeclPayload) bool {
    if (vp.type_annotation != hir_mod.none_node_id and hir.kindOf(vp.type_annotation) != .union_type) return false;
    if (vp.init == hir_mod.none_node_id) return true;
    return hir.kindOf(vp.init) == .literal_null or hir.kindOf(vp.init) == .literal_undefined;
}

fn isNumeric(ty: ir.ValType) bool {
    return ty == .i64_t or ty == .i32_t or ty == .f64_t;
}

const FinallyEntry = struct {
    block: NodeId,
    prev_catch: ?ir.BlockId,
};

const FnBuilder = struct {
    ctx: *LowerContext,
    mod: *const mg.LoadedModule,
    allocator: std.mem.Allocator,
    hir: *const Hir,
    sint: *const StringInterner,
    sema: *const sema_mod.ProgramSema,
    const_pool: *cp_mod.ConstPool,
    f: *ir.FunctionIr,
    cur_block: ir.BlockId,
    env: std.StringHashMap(ir.ValueId),
    mutable_locals: std.StringHashMap(ir.ValueId),
    boxed_cells: std.StringHashMap(ir.ValueId),
    boxed_cell_types: std.StringHashMap(ir.ValType),
    local_shapes: std.StringHashMap(sema_mod.ShapeId),
    /// Static types of the names in scope. A name that is bound but missing here is `unknown`.
    local_types: static_types.Names,
    val_shapes: std.AutoHashMap(ir.ValueId, sema_mod.ShapeId),
    array_elem_types: std.AutoHashMap(ir.ValueId, ir.ValType),
    array_elem_shapes: std.AutoHashMap(ir.ValueId, sema_mod.ShapeId),
    nested_array_elem_types: std.AutoHashMap(ir.ValueId, ir.ValType),
    /// Static types of arrays and typed arrays.
    array_types: std.AutoHashMap(ir.ValueId, StaticType),
    /// Static types of maps.
    map_types: std.AutoHashMap(ir.ValueId, StaticType),
    map_val_types: std.AutoHashMap(ir.ValueId, ir.ValType),
    map_key_types: std.AutoHashMap(ir.ValueId, ir.ValType),
    set_vals: std.AutoHashMap(ir.ValueId, void),
    date_vals: std.AutoHashMap(ir.ValueId, void),
    text_encoder_vals: std.AutoHashMap(ir.ValueId, void),
    text_decoder_vals: std.AutoHashMap(ir.ValueId, void),
    url_vals: std.AutoHashMap(ir.ValueId, void),
    usp_vals: std.AutoHashMap(ir.ValueId, void),
    ab_vals: std.AutoHashMap(ir.ValueId, void),
    dv_vals: std.AutoHashMap(ir.ValueId, void),
    buf_vals: std.AutoHashMap(ir.ValueId, void),
    stat_vals: std.AutoHashMap(ir.ValueId, void),
    aead_vals: std.AutoHashMap(ir.ValueId, void),
    ed25519_vals: std.AutoHashMap(ir.ValueId, void),
    x25519_vals: std.AutoHashMap(ir.ValueId, void),
    hash_vals: std.AutoHashMap(ir.ValueId, void),
    frozen_vals: std.AutoHashMap(ir.ValueId, void),
    sealed_vals: std.AutoHashMap(ir.ValueId, void),
    bigint_vals: std.AutoHashMap(ir.ValueId, void),
    entry_pair_val_types: std.AutoHashMap(ir.ValueId, ir.ValType),
    pair_val_types: std.AutoHashMap(ir.ValueId, ir.ValType),
    regex_ids: std.AutoHashMap(ir.ValueId, cp_mod.RegexId),
    regex_array_vals: std.AutoHashMap(ir.ValueId, void),
    dyn_regex_vals: std.AutoHashMap(ir.ValueId, void),
    http_server_vals: std.AutoHashMap(ir.ValueId, void),
    http_res_vals: std.AutoHashMap(ir.ValueId, void),
    null_as_aot_obj_keys: std.StringHashMap(void),
    local_fn_aliases: std.StringHashMap([]const u8),
    /// Capturing closures created in this function, so calls by name can use their direct signature.
    known_closures: std.AutoHashMap(ir.ValueId, KnownClosure),
    /// Values whose static type is `number`.
    number_vals: std.AutoHashMap(ir.ValueId, void),
    /// Values that may be empty, and that hold their number, string or boolean boxed otherwise.
    boxed_vals: std.AutoHashMap(ir.ValueId, void),
    /// The slot a variable had before a closure made it move to a cell.
    cell_slots: std.AutoHashMap(ir.ValueId, ir.ValueId),
    /// Names this function assigns to after declaring them, and names its closures refer to.
    assigned: std.StringHashMap(void),
    closed_over: std.StringHashMap(void),
    /// The declared result type, when the function returns a number array.
    result_type: StaticType = .unknown,
    /// Every iteration of a `for` loop has its own copy of the loop variable, so closures copy it.
    in_for_init: bool = false,
    loop_stack: std.ArrayListUnmanaged(LoopTarget) = .empty,
    finally_stack: std.ArrayListUnmanaged(FinallyEntry) = .empty,
    pending_label: ?[]const u8 = null,
    class_name: ?[]const u8,
    is_module_init: bool = false,
    scope_depth: u32 = 0,
    active_catch_block: ?ir.BlockId = null,
    active_thrown_shape: ?sema_mod.ShapeId = null,
    inline_return_slot: ?ir.ValueId = null,
    inline_return_bb: ?ir.BlockId = null,
    inline_finally_depth: usize = 0,

    fn init(ctx: *LowerContext, mod: *const mg.LoadedModule, f: *ir.FunctionIr, entry: ir.BlockId, class_name: ?[]const u8) FnBuilder {
        return .{
            .ctx = ctx,
            .mod = mod,
            .allocator = ctx.allocator,
            .hir = &mod.hir,
            .sint = &mod.sint,
            .sema = ctx.sema,
            .const_pool = ctx.const_pool,
            .f = f,
            .cur_block = entry,
            .env = std.StringHashMap(ir.ValueId).init(ctx.allocator),
            .mutable_locals = std.StringHashMap(ir.ValueId).init(ctx.allocator),
            .boxed_cells = std.StringHashMap(ir.ValueId).init(ctx.allocator),
            .boxed_cell_types = std.StringHashMap(ir.ValType).init(ctx.allocator),
            .local_shapes = std.StringHashMap(sema_mod.ShapeId).init(ctx.allocator),
            .local_types = static_types.Names.init(ctx.allocator),
            .val_shapes = std.AutoHashMap(ir.ValueId, sema_mod.ShapeId).init(ctx.allocator),
            .array_elem_types = std.AutoHashMap(ir.ValueId, ir.ValType).init(ctx.allocator),
            .array_elem_shapes = std.AutoHashMap(ir.ValueId, sema_mod.ShapeId).init(ctx.allocator),
            .nested_array_elem_types = std.AutoHashMap(ir.ValueId, ir.ValType).init(ctx.allocator),
            .array_types = std.AutoHashMap(ir.ValueId, StaticType).init(ctx.allocator),
            .map_types = std.AutoHashMap(ir.ValueId, StaticType).init(ctx.allocator),
            .map_val_types = std.AutoHashMap(ir.ValueId, ir.ValType).init(ctx.allocator),
            .map_key_types = std.AutoHashMap(ir.ValueId, ir.ValType).init(ctx.allocator),
            .set_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .date_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .text_encoder_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .text_decoder_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .url_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .usp_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .ab_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .dv_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .buf_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .stat_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .aead_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .ed25519_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .x25519_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .hash_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .frozen_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .sealed_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .bigint_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .entry_pair_val_types = std.AutoHashMap(ir.ValueId, ir.ValType).init(ctx.allocator),
            .pair_val_types = std.AutoHashMap(ir.ValueId, ir.ValType).init(ctx.allocator),
            .regex_ids = std.AutoHashMap(ir.ValueId, cp_mod.RegexId).init(ctx.allocator),
            .regex_array_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .dyn_regex_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .http_server_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .http_res_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .null_as_aot_obj_keys = std.StringHashMap(void).init(ctx.allocator),
            .local_fn_aliases = std.StringHashMap([]const u8).init(ctx.allocator),
            .known_closures = std.AutoHashMap(ir.ValueId, KnownClosure).init(ctx.allocator),
            .number_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .boxed_vals = std.AutoHashMap(ir.ValueId, void).init(ctx.allocator),
            .cell_slots = std.AutoHashMap(ir.ValueId, ir.ValueId).init(ctx.allocator),
            .assigned = std.StringHashMap(void).init(ctx.allocator),
            .closed_over = std.StringHashMap(void).init(ctx.allocator),
            .class_name = class_name,
        };
    }

    fn deinit(self: *FnBuilder) void {
        self.env.deinit();
        self.mutable_locals.deinit();
        self.boxed_cells.deinit();
        self.boxed_cell_types.deinit();
        self.local_shapes.deinit();
        self.local_types.deinit();
        self.val_shapes.deinit();
        self.array_elem_types.deinit();
        self.array_elem_shapes.deinit();
        self.nested_array_elem_types.deinit();
        self.array_types.deinit();
        self.map_types.deinit();
        self.map_val_types.deinit();
        self.map_key_types.deinit();
        self.set_vals.deinit();
        self.date_vals.deinit();
        self.text_encoder_vals.deinit();
        self.text_decoder_vals.deinit();
        self.url_vals.deinit();
        self.usp_vals.deinit();
        self.ab_vals.deinit();
        self.dv_vals.deinit();
        self.buf_vals.deinit();
        self.stat_vals.deinit();
        self.aead_vals.deinit();
        self.ed25519_vals.deinit();
        self.x25519_vals.deinit();
        self.hash_vals.deinit();
        self.frozen_vals.deinit();
        self.sealed_vals.deinit();
        self.bigint_vals.deinit();
        self.entry_pair_val_types.deinit();
        self.pair_val_types.deinit();
        self.regex_ids.deinit();
        self.regex_array_vals.deinit();
        self.dyn_regex_vals.deinit();
        self.http_server_vals.deinit();
        self.http_res_vals.deinit();
        self.null_as_aot_obj_keys.deinit();
        self.known_closures.deinit();
        self.number_vals.deinit();
        self.boxed_vals.deinit();
        self.cell_slots.deinit();
        self.assigned.deinit();
        self.closed_over.deinit();
        self.local_fn_aliases.deinit();
        self.loop_stack.deinit(self.allocator);
        self.finally_stack.deinit(self.allocator);
    }

    fn blockHasTerminator(self: *const FnBuilder, bb: ir.BlockId) bool {
        const insts = self.f.blocks.items[bb].insts.items;
        if (insts.len == 0) return false;
        return self.f.insts.items[insts[insts.len - 1]].op.isTerminator();
    }

    fn shapeOfValue(self: *const FnBuilder, node: NodeId, val: ir.ValueId) ?sema_mod.ShapeId {
        if (self.val_shapes.get(val)) |sid| return sid;
        var cur = node;
        while (cur != hir_mod.none_node_id) {
            const k = self.hir.kindOf(cur);
            if (k == .as_expr or k == .satisfies_expr or k == .type_assertion or k == .non_null_expr) {
                cur = hir_mod.asExpressionOf(self.hir, cur).expr;
            } else break;
        }
        if (objBindingName(self.hir, self.sint, cur)) |oname| {
            if (self.local_shapes.get(oname)) |sid| return sid;
        }
        return null;
    }

    const ScopeSnapshot = struct {
        env: std.StringHashMap(ir.ValueId),
        mutable_locals: std.StringHashMap(ir.ValueId),
        boxed_cells: std.StringHashMap(ir.ValueId),
        boxed_cell_types: std.StringHashMap(ir.ValType),
        local_shapes: std.StringHashMap(sema_mod.ShapeId),
        local_types: static_types.Names,
        local_fn_aliases: std.StringHashMap([]const u8),
        prev_depth: u32,

        fn deinit(self: *ScopeSnapshot) void {
            self.env.deinit();
            self.mutable_locals.deinit();
            self.boxed_cells.deinit();
            self.boxed_cell_types.deinit();
            self.local_shapes.deinit();
            self.local_types.deinit();
            self.local_fn_aliases.deinit();
        }
    };

    fn saveScope(self: *FnBuilder) !ScopeSnapshot {
        var snap = ScopeSnapshot{
            .env = try self.env.clone(),
            .mutable_locals = try self.mutable_locals.clone(),
            .boxed_cells = try self.boxed_cells.clone(),
            .boxed_cell_types = try self.boxed_cell_types.clone(),
            .local_shapes = try self.local_shapes.clone(),
            .local_types = try self.local_types.clone(),
            .local_fn_aliases = try self.local_fn_aliases.clone(),
            .prev_depth = self.scope_depth,
        };
        errdefer snap.deinit();
        self.scope_depth += 1;
        return snap;
    }

    fn restoreScope(self: *FnBuilder, snap: *ScopeSnapshot) void {
        // Propagate any outer-variable cell promotions back into the restored outer scope
        // so outer mutations after an inner block's closure capture still hit the shared cell!
        var cell_it = self.boxed_cells.iterator();
        while (cell_it.next()) |e| {
            // An inner variable of the same name has a cell of its own.
            const slot = self.cell_slots.get(e.value_ptr.*) orelse continue;
            if (snap.mutable_locals.get(e.key_ptr.*) == slot and !snap.boxed_cells.contains(e.key_ptr.*)) {
                snap.boxed_cells.put(e.key_ptr.*, e.value_ptr.*) catch {};
                if (self.boxed_cell_types.get(e.key_ptr.*)) |cty| {
                    snap.boxed_cell_types.put(e.key_ptr.*, cty) catch {};
                }
                _ = snap.mutable_locals.remove(e.key_ptr.*);
            }
        }
        self.env.deinit();
        self.mutable_locals.deinit();
        self.boxed_cells.deinit();
        self.boxed_cell_types.deinit();
        self.local_shapes.deinit();
        self.local_types.deinit();
        self.local_fn_aliases.deinit();
        self.env = snap.env;
        self.mutable_locals = snap.mutable_locals;
        self.boxed_cells = snap.boxed_cells;
        self.boxed_cell_types = snap.boxed_cell_types;
        self.local_shapes = snap.local_shapes;
        self.local_types = snap.local_types;
        self.local_fn_aliases = snap.local_fn_aliases;
        self.scope_depth = snap.prev_depth;
    }

    fn emitGlobalLoad(self: *FnBuilder, ginfo: ModuleGlobalInfo) !ir.ValueId {
        if (ginfo.regex_id) |rx_id| {
            const bc = self.const_pool.regexes.items[rx_id].bytecode;
            const bc_sid = try self.ctx.module_ir.addString(bc);
            const v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = bc_sid });
            try self.regex_ids.put(v, rx_id);
            return v;
        }
        const slot_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = ginfo.slot });
        const sp = try self.f.emitCallArgs(&.{slot_v});
        const sym = if (ginfo.ty == .f64_t) "__home_rt_global_get_f64" else "__home_rt_global_get";
        const v = try self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .call_static,
            .ty = ginfo.ty,
            .symbol = try self.f.internSymbol(sym),
            .args_start = sp.start,
            .args_len = sp.len,
        });
        if (ginfo.shape_id) |sid| try self.val_shapes.put(v, sid);
        if (ginfo.array_elem_type) |ety| try self.array_elem_types.put(v, ety);
        if (ginfo.map_val_type) |mty| try self.map_val_types.put(v, mty);
        if (ginfo.map_key_type) |kty| try self.map_key_types.put(v, kty);
        if (ginfo.map_type) |t| try self.map_types.put(v, t);
        if (ginfo.is_set) try self.set_vals.put(v, {});
        if (ginfo.is_date) try self.date_vals.put(v, {});
        if (ginfo.is_http_server) try self.http_server_vals.put(v, {});
        return v;
    }

    fn emitGlobalStore(self: *FnBuilder, ginfo: ModuleGlobalInfo, raw_val: ir.ValueId) !void {
        const val = try self.coerceStore(raw_val, ginfo.ty);
        const slot_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = ginfo.slot });
        const sp = try self.f.emitCallArgs(&.{ slot_v, val });
        const sym = if (ginfo.ty == .f64_t) "__home_rt_global_set_f64" else "__home_rt_global_set";
        _ = try self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .call_static,
            .ty = .void_t,
            .symbol = try self.f.internSymbol(sym),
            .args_start = sp.start,
            .args_len = sp.len,
        });
    }

    /// Run active `finally` blocks in LIFO order down to `target_depth` (for `return`/`break`/`continue`),
    /// restoring each `finally`'s enclosing catch handler so throws inside `finally` never loop into their own `catch`.
    fn emitActiveFinallyBlocks(self: *FnBuilder, target_depth: usize) anyerror!void {
        if (self.finally_stack.items.len <= target_depth) return;
        const saved_len = self.finally_stack.items.len;
        const saved_catch = self.active_catch_block;
        defer self.active_catch_block = saved_catch;
        var idx = saved_len;
        while (idx > target_depth) {
            idx -= 1;
            const entry = self.finally_stack.items[idx];
            // Temporarily hide this and inner finally blocks and restore enclosing catch while running `entry.block`.
            self.finally_stack.items.len = idx;
            self.active_catch_block = entry.prev_catch;
            try self.lowerStmt(entry.block);
            if (self.blockHasTerminator(self.cur_block)) break;
        }
        self.finally_stack.items.len = saved_len;
    }

    /// Truncate an `i64_t` to signed 32-bit JS `ToInt32` (`(v << 32) >> 32`).
    fn emitToInt32(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        const c32 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 32 });
        const shl_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = v, .b = c32 });
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = shl_v, .b = c32 });
    }

    /// Truncate an `i64_t` to unsigned 32-bit JS `ToUint32` (`v & 0xFFFFFFFF`).
    fn emitToUint32(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        const mask = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFFFF_FFFF });
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = v, .b = mask });
    }

    /// Mask a JS shift count to 5 bits (`rhs & 31`).
    fn emitMaskShift32(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        const c31 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 31 });
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = v, .b = c31 });
    }

    /// Convert an arbitrary SSA value to an exact ECMAScript truthy `bool_t` branch condition.
    /// For `f64_t`, `Math.abs(v) > 0.0` is false for +0.0, -0.0, and NaN, and true for all other values!
    /// For `js_string_t`, `v.length > 0` matches JS truthiness (`Boolean("") === false`).
    fn toBranchCond(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        if (self.mayBeMissing(v)) return self.isPresent(v);
        const inst = self.f.insts.items[v];
        if (inst.op == .const_null or inst.op == .const_undef) {
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
        }
        const ty = inst.ty;
        if (ty == .nanbox_t) {
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_bool, .ty = .bool_t, .a = v });
        }
        if (ty == .aot_obj_t or ty == .js_array_t or ty == .js_closure_t or ty == .raw_ptr_t) {
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
        }
        if (ty == .f64_t) {
            const av = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = v });
            const zf = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 });
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = av, .b = zf });
        }
        if (ty == .js_string_t) {
            const slen = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = v });
            const zi = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = slen, .b = zi });
        }
        return v;
    }

    fn bindLocalValue(self: *FnBuilder, vname: []const u8, val: ir.ValueId, is_mutable: bool) !void {
        const val_shape = self.val_shapes.get(val);
        if (is_mutable) {
            try self.declareVariable(vname, val);
        } else {
            try self.env.put(vname, val);
            _ = self.boxed_cells.remove(vname);
            _ = self.mutable_locals.remove(vname);
            _ = self.local_fn_aliases.remove(vname);
        }
        if (val_shape) |sid| try self.local_shapes.put(vname, sid) else _ = self.local_shapes.remove(vname);
        try self.local_types.put(vname, .unknown);
    }

    fn lowerStmt(self: *FnBuilder, id: NodeId) anyerror!void {
        if (id == hir_mod.none_node_id or self.blockHasTerminator(self.cur_block)) return;
        switch (self.hir.kindOf(id)) {
            .block_stmt => {
                var snap = try self.saveScope();
                defer self.restoreScope(&snap);
                for (hir_mod.blockStmts(self.hir, id)) |s| try self.lowerStmt(s);
            },
            .fn_decl => {
                // Nested function declaration inside a block/function body!
                const fp = hir_mod.fnDeclOf(self.hir, id);
                if (identText(self.hir, self.sint, fp.name)) |fname| {
                    const clo_res = try self.lowerClosureFunction(id, fname);
                    _ = self.mutable_locals.remove(fname);
                    _ = self.boxed_cells.remove(fname);
                    if (clo_res.has_captures) {
                        _ = self.local_fn_aliases.remove(fname);
                    } else {
                        try self.local_fn_aliases.put(fname, clo_res.sym_name);
                    }
                    try self.env.put(fname, clo_res.closure_val);
                    try self.local_types.put(fname, try self.typeOf(id));
                }
            },
            .let_decl, .const_decl, .var_decl => {
                const vp = hir_mod.varDeclOf(self.hir, id);
                const is_mut = (self.hir.kindOf(id) == .let_decl or self.hir.kindOf(id) == .var_decl);

                // Array or Object destructuring (recursive, supporting renamed `{ a: x }`, defaults, nested patterns, and `...rest`!)
                if (vp.name != hir_mod.none_node_id and (self.hir.kindOf(vp.name) == .array_pattern or self.hir.kindOf(vp.name) == .object_pattern)) {
                    const rhs_type = try self.ctx.types.?.variableType(&self.scope(), vp);
                    const rhs = try self.lowerExpr(vp.init);
                    const rhs_sid = self.shapeOfValue(vp.init, rhs);
                    try self.bindDestructurePattern(vp.name, rhs, rhs_sid, rhs_type, is_mut);
                    return;
                }

                const vname = identText(self.hir, self.sint, vp.name) orelse return;
                const var_type = try self.ctx.types.?.variableType(&self.scope(), vp);

                // Arrow function / function expression binding (`const f = (x) => ...`), supporting lexical captures!
                if (vp.init != hir_mod.none_node_id and (self.hir.kindOf(vp.init) == .arrow_fn or self.hir.kindOf(vp.init) == .fn_expr)) {
                    const clo_res = try self.lowerClosureFunction(vp.init, vname);
                    if (self.is_module_init and self.scope_depth == 0) {
                        if (self.ctx.module_globals.get(vname)) |ginfo| if (ginfo.function_module == self.mod.id) {
                            try self.emitGlobalStore(ginfo, clo_res.closure_val);
                            _ = self.mutable_locals.remove(vname);
                            _ = self.env.remove(vname);
                            _ = self.local_fn_aliases.remove(vname);
                            try self.local_types.put(vname, var_type);
                            return;
                        };
                    }
                    // A call cannot know which function a variable holds once it may have changed.
                    if (is_mut and self.assigned.contains(vname) and canChangeFunction(self.hir, vp.init)) {
                        try self.declareVariable(vname, try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t }));
                        try self.storeVariable(vname, clo_res.closure_val);
                        try self.local_types.put(vname, var_type);
                        return;
                    }
                    _ = self.mutable_locals.remove(vname);
                    if (clo_res.has_captures) {
                        _ = self.local_fn_aliases.remove(vname);
                    } else {
                        try self.local_fn_aliases.put(vname, clo_res.sym_name);
                    }
                    try self.env.put(vname, clo_res.closure_val);
                    try self.local_types.put(vname, var_type);
                    return;
                }

                var val = if (vp.init != hir_mod.none_node_id)
                    (try self.tryLowerTypedJsonParse(vp.init, vp.type_annotation)) orelse try self.lowerExpr(vp.init)
                else
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });

                // If variable has explicit `f64`/`f32` type annotation and init is `i64`, promote to `f64`!
                const ann_ty = typeFromHir(self.hir, self.sint, vp.type_annotation, self.sema);
                if (ann_ty == .f64_t and self.f.insts.items[val].ty == .i64_t) {
                    val = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = val });
                }

                // The slot of a variable that later holds a fraction has to be f64 from the start.
                if (var_type == .number and self.f.insts.items[val].ty == .i64_t and self.ctx.flow.?.mayHoldFraction(self.mod, id)) {
                    val = try self.toF64(val);
                }

                if (is_mut and var_type == .maybe and holdsBoxed(var_type.maybe.*)) val = try self.coerceStore(val, .nanbox_t);
                if (vp.init != hir_mod.none_node_id and self.hir.kindOf(vp.init) == .identifier) val = try self.toNumberArray(val, var_type, false);
                val = try self.toBoxedArray(val, var_type);
                val = try self.noteType(val, var_type);
                try self.local_types.put(vname, var_type);
                if (self.map_val_types.contains(val)) try self.noteMapNumbers(val, vp.type_annotation, vp.init);
                const val_shape = self.val_shapes.get(val);
                // Top-level module global initialization (shared with all functions/methods & importing modules)
                if (self.is_module_init and self.scope_depth == 0) {
                    if (self.ctx.module_globals.get(vname)) |ginfo| {
                        try self.emitGlobalStore(ginfo, val);
                        _ = self.mutable_locals.remove(vname);
                        _ = self.env.remove(vname);
                        _ = self.local_fn_aliases.remove(vname);
                        if (val_shape) |sid| try self.local_shapes.put(vname, sid);
                        return;
                    }
                }

                if (self.hir.kindOf(id) == .let_decl or self.hir.kindOf(id) == .var_decl) {
                    try self.declareVariable(vname, val);
                } else {
                    try self.env.put(vname, val);
                    _ = self.boxed_cells.remove(vname);
                    _ = self.mutable_locals.remove(vname);
                    _ = self.local_fn_aliases.remove(vname);
                }

                if (val_shape) |sid| {
                    try self.local_shapes.put(vname, sid);
                } else if (typeRefName(self.hir, self.sint, vp.type_annotation)) |tn| {
                    if (self.sema.class_to_shape.get(tn)) |sid| try self.local_shapes.put(vname, sid);
                } else if (vp.init != hir_mod.none_node_id and self.hir.kindOf(vp.init) == .new_expr) {
                    const cp = hir_mod.callOf(self.hir, vp.init);
                    if (identText(self.hir, self.sint, cp.callee)) |cn| {
                        if (self.sema.class_to_shape.get(cn)) |sid| try self.local_shapes.put(vname, sid);
                    }
                } else {
                    // An outer variable of the same name may have had a shape.
                    _ = self.local_shapes.remove(vname);
                }
            },
            .if_stmt => {
                const ip = hir_mod.ifOf(self.hir, id);
                const cond = try self.toBranchCond(try self.lowerExpr(ip.cond));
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
                // Bottom-tested inverted loop: 1 branch per iteration!
                const my_label = self.pending_label;
                self.pending_label = null;
                const wp = hir_mod.whileOf(self.hir, id);
                const body_bb = try self.f.addBlock();
                const latch_bb = try self.f.addBlock();
                const exit_bb = try self.f.addBlock();

                const init_cond = try self.toBranchCond(try self.lowerExpr(wp.cond));
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .br_if,
                    .ty = .void_t,
                    .a = init_cond,
                    .target_block = body_bb,
                    .else_block = exit_bb,
                });

                try self.loop_stack.append(self.allocator, .{ .break_bb = exit_bb, .continue_bb = latch_bb, .label = my_label, .finally_depth = self.finally_stack.items.len });
                self.cur_block = body_bb;
                try self.lowerStmt(wp.body);
                if (!self.blockHasTerminator(self.cur_block)) {
                    // If no `continue` targeted `latch_bb`, keep latch inline in `cur_block` so LICM sees a 1-block self-loop!
                    const back_cond = try self.toBranchCond(try self.lowerExpr(wp.cond));
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .br_if,
                        .ty = .void_t,
                        .a = back_cond,
                        .target_block = body_bb,
                        .else_block = exit_bb,
                    });
                }
                _ = self.loop_stack.pop();

                // Latch block for `continue` statements (pruned by simplifyCfg if unused!).
                self.cur_block = latch_bb;
                const latch_cond = try self.toBranchCond(try self.lowerExpr(wp.cond));
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .br_if,
                    .ty = .void_t,
                    .a = latch_cond,
                    .target_block = body_bb,
                    .else_block = exit_bb,
                });

                self.cur_block = exit_bb;
            },
            .do_while_stmt => {
                const my_label = self.pending_label;
                self.pending_label = null;
                const dp = hir_mod.doWhileOf(self.hir, id);
                const body_bb = try self.f.addBlock();
                const latch_bb = try self.f.addBlock();
                const exit_bb = try self.f.addBlock();
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = body_bb });

                try self.loop_stack.append(self.allocator, .{ .break_bb = exit_bb, .continue_bb = latch_bb, .label = my_label, .finally_depth = self.finally_stack.items.len });
                self.cur_block = body_bb;
                try self.lowerStmt(dp.body);
                if (!self.blockHasTerminator(self.cur_block)) {
                    const back_cond = try self.toBranchCond(try self.lowerExpr(dp.cond));
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .br_if,
                        .ty = .void_t,
                        .a = back_cond,
                        .target_block = body_bb,
                        .else_block = exit_bb,
                    });
                }
                _ = self.loop_stack.pop();

                self.cur_block = latch_bb;
                const latch_cond = try self.toBranchCond(try self.lowerExpr(dp.cond));
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .br_if,
                    .ty = .void_t,
                    .a = latch_cond,
                    .target_block = body_bb,
                    .else_block = exit_bb,
                });

                self.cur_block = exit_bb;
            },
            .for_stmt => {
                // Bottom-tested inverted `for` loop with lexical init scope!
                const my_label = self.pending_label;
                self.pending_label = null;
                var for_snap = try self.saveScope();
                defer self.restoreScope(&for_snap);
                const fp = hir_mod.forStmtOf(self.hir, id);
                if (fp.init != hir_mod.none_node_id) {
                    self.in_for_init = self.hir.kindOf(fp.init) == .let_decl;
                    defer self.in_for_init = false;
                    try self.lowerStmt(fp.init);
                }

                const body_bb = try self.f.addBlock();
                const cont_bb = try self.f.addBlock();
                const exit_bb = try self.f.addBlock();

                if (fp.cond != hir_mod.none_node_id) {
                    const guard = try self.toBranchCond(try self.lowerExpr(fp.cond));
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .br_if,
                        .ty = .void_t,
                        .a = guard,
                        .target_block = body_bb,
                        .else_block = exit_bb,
                    });
                } else {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = body_bb });
                }

                try self.loop_stack.append(self.allocator, .{ .break_bb = exit_bb, .continue_bb = cont_bb, .label = my_label, .finally_depth = self.finally_stack.items.len });
                self.cur_block = body_bb;
                try self.lowerStmt(fp.body);
                if (!self.blockHasTerminator(self.cur_block)) {
                    if (fp.update != hir_mod.none_node_id) _ = try self.lowerExpr(fp.update);
                    if (fp.cond != hir_mod.none_node_id) {
                        const back_cond = try self.toBranchCond(try self.lowerExpr(fp.cond));
                        _ = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .br_if,
                            .ty = .void_t,
                            .a = back_cond,
                            .target_block = body_bb,
                            .else_block = exit_bb,
                        });
                    } else {
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = body_bb });
                    }
                }
                _ = self.loop_stack.pop();

                // Continue trampoline (pruned automatically by simplifyCfg if no `continue` exists!).
                self.cur_block = cont_bb;
                if (fp.update != hir_mod.none_node_id) _ = try self.lowerExpr(fp.update);
                if (fp.cond != hir_mod.none_node_id) {
                    const c_cond = try self.toBranchCond(try self.lowerExpr(fp.cond));
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .br_if,
                        .ty = .void_t,
                        .a = c_cond,
                        .target_block = body_bb,
                        .else_block = exit_bb,
                    });
                } else {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = body_bb });
                }

                self.cur_block = exit_bb;
            },
            .for_in_stmt => {
                // Lower `for (const/let k in obj)` over compile-time known AotObject shapes (and arrays).
                const my_label = self.pending_label;
                self.pending_label = null;
                var for_snap = try self.saveScope();
                defer self.restoreScope(&for_snap);
                const fop = hir_mod.forInOf(self.hir, id);
                const src_v = try self.lowerExpr(fop.source);
                const keys_arr = try self.emitObjectKeys(fop.source, src_v);
                const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = keys_arr });
                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                const idx_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx_slot, .b = z0 });

                const body_bb = try self.f.addBlock();
                const cont_bb = try self.f.addBlock();
                const exit_bb = try self.f.addBlock();
                const init_lt = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = init_lt, .target_block = body_bb, .else_block = exit_bb });

                const target_kind = self.hir.kindOf(fop.target);
                const is_mutable_target = (target_kind == .let_decl or target_kind == .var_decl);
                const elem_name: ?[]const u8 = switch (target_kind) {
                    .let_decl, .const_decl, .var_decl => identText(self.hir, self.sint, hir_mod.varDeclOf(self.hir, fop.target).name),
                    .identifier => identText(self.hir, self.sint, fop.target),
                    else => null,
                };

                try self.loop_stack.append(self.allocator, .{ .break_bb = exit_bb, .continue_bb = cont_bb, .label = my_label, .finally_depth = self.finally_stack.items.len });
                self.cur_block = body_bb;
                const cur_i = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = idx_slot });
                const key_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = .js_string_t, .a = keys_arr, .b = cur_i });
                if (elem_name) |ename| {
                    if (is_mutable_target) {
                        const eslot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .js_string_t });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = eslot, .b = key_v });
                        try self.mutable_locals.put(ename, eslot);
                        _ = self.env.remove(ename);
                    } else {
                        try self.env.put(ename, key_v);
                        _ = self.mutable_locals.remove(ename);
                    }
                }
                try self.lowerStmt(fop.body);
                if (!self.blockHasTerminator(self.cur_block)) {
                    const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                    const next_i = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = cur_i, .b = c1 });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx_slot, .b = next_i });
                    const back_lt = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = next_i, .b = len_v });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = back_lt, .target_block = body_bb, .else_block = exit_bb });
                }
                _ = self.loop_stack.pop();

                self.cur_block = cont_bb;
                const c_cur = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = idx_slot });
                const c1b = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                const c_next = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = c_cur, .b = c1b });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx_slot, .b = c_next });
                const c_lt = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = c_next, .b = len_v });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = c_lt, .target_block = body_bb, .else_block = exit_bb });

                self.cur_block = exit_bb;
            },
            .for_of_stmt => {
                // Lower `for (const/let x of arrOrStrOrSetOrMap)` including `[k, v]` Map destructuring
                // and `[a, b]` nested-array destructuring!
                const my_label = self.pending_label;
                self.pending_label = null;
                var for_snap = try self.saveScope();
                defer self.restoreScope(&for_snap);
                const fop = hir_mod.forInOf(self.hir, id);
                // Zero-allocation unrolled `for (const [k, v] of Object.entries(obj))` for statically-shaped objects
                // (supports heterogeneous field types like `{ name: "x", count: 42 }` with break/continue!).
                if (self.hir.kindOf(fop.source) == .call_expr) {
                    const oecp = hir_mod.callOf(self.hir, fop.source);
                    const oe_args = hir_mod.callArgs(self.hir, fop.source);
                    if (oe_args.len >= 1 and self.hir.kindOf(oecp.callee) == .member_access) {
                        const oemp = hir_mod.memberOf(self.hir, oecp.callee);
                        if (identText(self.hir, self.sint, oemp.object)) |oname| {
                            if (std.mem.eql(u8, oname, "Object") and std.mem.eql(u8, self.sint.get(oemp.name), "entries")) {
                                const oe_obj = try self.lowerExpr(oe_args[0]);
                                if (self.shapeOfValue(oe_args[0], oe_obj)) |osid| {
                                    if (self.ctx.getShape(osid)) |oshape| {
                                        const tkind = self.hir.kindOf(fop.target);
                                        const is_mut_t = (tkind == .let_decl or tkind == .var_decl);
                                        const tname_node: NodeId = switch (tkind) {
                                            .let_decl, .const_decl, .var_decl => hir_mod.varDeclOf(self.hir, fop.target).name,
                                            else => fop.target,
                                        };
                                        const exit_oe = try self.f.addBlock();
                                        const fcount = oshape.fields.items.len;
                                        for (0..fcount) |fi| {
                                            const fld = oshape.fields.items[fi];
                                            const next_oe = if (fi + 1 < fcount) try self.f.addBlock() else exit_oe;
                                            const ksid = try self.ctx.module_ir.addString(fld.name);
                                            const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = ksid });
                                            const fty = fieldKindToValType(fld.kind);
                                            const vv = try self.f.emit(self.cur_block, .{
                                                .id = 0,
                                                .op = .load_field,
                                                .ty = fty,
                                                .a = oe_obj,
                                                .shape_id = osid,
                                                .slot_index = fld.slot_index,
                                            });
                                            if (tname_node != hir_mod.none_node_id and self.hir.kindOf(tname_node) == .array_pattern) {
                                                const pelems = hir_mod.patternElements(self.hir, tname_node);
                                                if (pelems.len >= 1 and pelems[0] != hir_mod.none_node_id and self.hir.kindOf(pelems[0]) == .parameter) {
                                                    if (identText(self.hir, self.sint, hir_mod.parameterOf(self.hir, pelems[0]).name)) |kn| {
                                                        try self.bindLocalValue(kn, kv, is_mut_t);
                                                    }
                                                }
                                                if (pelems.len >= 2 and pelems[1] != hir_mod.none_node_id and self.hir.kindOf(pelems[1]) == .parameter) {
                                                    if (identText(self.hir, self.sint, hir_mod.parameterOf(self.hir, pelems[1]).name)) |vn| {
                                                        try self.bindLocalValue(vn, vv, is_mut_t);
                                                    }
                                                }
                                            }
                                            try self.loop_stack.append(self.allocator, .{ .break_bb = exit_oe, .continue_bb = next_oe, .label = my_label, .finally_depth = self.finally_stack.items.len });
                                            try self.lowerStmt(fop.body);
                                            _ = self.loop_stack.pop();
                                            if (!self.blockHasTerminator(self.cur_block)) {
                                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = next_oe });
                                            }
                                            self.cur_block = next_oe;
                                        }
                                        if (fcount == 0) {
                                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = exit_oe });
                                            self.cur_block = exit_oe;
                                        }
                                        return;
                                    }
                                }
                            }
                        }
                    }
                }
                // Zero-allocation `for (const [i, v] of arr.entries())`, `arr.values()`, `arr.keys()`, and `map.entries()`!
                var is_arr_entries = false;
                var is_arr_keys = false;
                var pre_arr_v: ?ir.ValueId = null;
                if (self.hir.kindOf(fop.source) == .call_expr) {
                    const icp = hir_mod.callOf(self.hir, fop.source);
                    const iargs = hir_mod.callArgs(self.hir, fop.source);
                    if (iargs.len == 0 and self.hir.kindOf(icp.callee) == .member_access) {
                        const imp = hir_mod.memberOf(self.hir, icp.callee);
                        const imname = self.sint.get(imp.name);
                        if (std.mem.eql(u8, imname, "entries")) {
                            const probe = try self.lowerExpr(imp.object);
                            const pty = self.f.insts.items[probe].ty;
                            if (pty == .js_array_t) {
                                is_arr_entries = true;
                                pre_arr_v = probe;
                            } else if (pty == .raw_ptr_t and self.map_val_types.contains(probe)) {
                                pre_arr_v = probe;
                            }
                        } else if (std.mem.eql(u8, imname, "values") or std.mem.eql(u8, imname, "keys")) {
                            const probe = try self.lowerExpr(imp.object);
                            if (self.f.insts.items[probe].ty == .js_array_t) {
                                is_arr_keys = std.mem.eql(u8, imname, "keys");
                                pre_arr_v = probe;
                            }
                        }
                    }
                }
                var arr_v = pre_arr_v orelse try self.lowerObject(fop.source);
                var map_vals_arr: ?ir.ValueId = null;
                var map_vals_ety: ir.ValType = .i64_t;
                var map_parts: [2]StaticType = .{ .unknown, .unknown };
                if (self.f.insts.items[arr_v].ty == .raw_ptr_t and self.map_val_types.contains(arr_v)) {
                    const orig_map = arr_v;
                    map_parts = self.mapParts(orig_map);
                    const kty = self.map_key_types.get(orig_map) orelse .i64_t;
                    const sp = try self.f.emitCallArgs(&.{orig_map});
                    arr_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp.start, .args_len = sp.len });
                    try self.array_elem_types.put(arr_v, kty);
                    if (!self.set_vals.contains(orig_map)) {
                        map_vals_ety = self.map_val_types.get(orig_map) orelse .i64_t;
                        const sp_v = try self.f.emitCallArgs(&.{orig_map});
                        map_vals_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_values"), .args_start = sp_v.start, .args_len = sp_v.len });
                    }
                }
                const is_str_iter = (self.f.insts.items[arr_v].ty == .js_string_t);
                const elem_type: StaticType = if (pre_arr_v != null) .unknown else (try self.typeOf(fop.source)).element();
                const ety: ir.ValType = if (is_str_iter) .js_string_t else self.elemValType(arr_v, elem_type);
                const len_v = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = if (is_str_iter) .str_len else .array_len,
                    .ty = .i64_t,
                    .a = arr_v,
                });
                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                const idx_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx_slot, .b = z0 });

                const body_bb = try self.f.addBlock();
                const cont_bb = try self.f.addBlock();
                const exit_bb = try self.f.addBlock();

                const init_lt = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .br_if,
                    .ty = .void_t,
                    .a = init_lt,
                    .target_block = body_bb,
                    .else_block = exit_bb,
                });

                const target_kind = self.hir.kindOf(fop.target);
                const is_mutable_target = (target_kind == .let_decl or target_kind == .var_decl);
                const target_name_node: NodeId = switch (target_kind) {
                    .let_decl, .const_decl, .var_decl => hir_mod.varDeclOf(self.hir, fop.target).name,
                    else => fop.target,
                };
                const elem_name: ?[]const u8 = identText(self.hir, self.sint, target_name_node);

                try self.loop_stack.append(self.allocator, .{ .break_bb = exit_bb, .continue_bb = cont_bb, .label = my_label, .finally_depth = self.finally_stack.items.len });
                self.cur_block = body_bb;
                const cur_i = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = idx_slot });
                const raw_elem_v: ir.ValueId = if (is_arr_keys)
                    cur_i
                else if (is_str_iter) blk: {
                    const one_c = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                    const end_i = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = cur_i, .b = one_c });
                    break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_substring, .ty = .js_string_t, .a = arr_v, .b = cur_i, .c = end_i });
                } else try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = ety, .a = arr_v, .b = cur_i });
                const elem_v = try self.noteType(raw_elem_v, elem_type);
                if (ety == .nanbox_t and self.holdsBoxedElements(arr_v)) try self.boxed_vals.put(elem_v, {});
                if (ety == .js_array_t) {
                    if (self.nested_array_elem_types.get(arr_v)) |nety| {
                        try self.array_elem_types.put(elem_v, nety);
                    }
                } else if (ety == .aot_obj_t) {
                    if (self.array_elem_shapes.get(arr_v)) |esid| {
                        try self.val_shapes.put(elem_v, esid);
                    }
                }
                if (self.regex_array_vals.contains(arr_v)) {
                    try self.dyn_regex_vals.put(elem_v, {});
                }
                if (elem_name) |ename| {
                    if (is_mutable_target) {
                        const eslot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = ety, .imm_i64 = 1 });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = eslot, .b = elem_v });
                        try self.mutable_locals.put(ename, eslot);
                        _ = self.env.remove(ename);
                        if (self.array_elem_types.get(elem_v)) |sub_et| try self.array_elem_types.put(eslot, sub_et);
                    } else {
                        try self.env.put(ename, elem_v);
                        _ = self.mutable_locals.remove(ename);
                    }
                    try self.local_types.put(ename, if (is_str_iter) .string else elem_type);
                    if (self.val_shapes.get(elem_v)) |sid| try self.local_shapes.put(ename, sid) else _ = self.local_shapes.remove(ename);
                } else if (target_name_node != hir_mod.none_node_id and self.hir.kindOf(target_name_node) == .object_pattern) {
                    try self.bindDestructurePattern(target_name_node, elem_v, self.val_shapes.get(elem_v), elem_type, is_mutable_target);
                } else if (target_name_node != hir_mod.none_node_id and self.hir.kindOf(target_name_node) == .array_pattern) {
                    const pat_elems = hir_mod.patternElements(self.hir, target_name_node);
                    if (is_arr_entries) {
                        // Zero-allocation `for (const [i, v] of arr.entries())`!
                        if (pat_elems.len >= 1 and pat_elems[0] != hir_mod.none_node_id and self.hir.kindOf(pat_elems[0]) == .parameter) {
                            if (identText(self.hir, self.sint, hir_mod.parameterOf(self.hir, pat_elems[0]).name)) |inm| {
                                try self.bindLocalValue(inm, cur_i, is_mutable_target);
                            }
                        }
                        if (pat_elems.len >= 2 and pat_elems[1] != hir_mod.none_node_id and self.hir.kindOf(pat_elems[1]) == .parameter) {
                            if (identText(self.hir, self.sint, hir_mod.parameterOf(self.hir, pat_elems[1]).name)) |vnm| {
                                try self.bindLocalValue(vnm, elem_v, is_mutable_target);
                            }
                        }
                    } else if (map_vals_arr) |mva| {
                        // `for (const [k, v] of map)`!
                        const raw_val = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = map_vals_ety, .a = mva, .b = cur_i });
                        const val_v = try self.noteType(raw_val, map_parts[1]);
                        for (pat_elems[0..@min(pat_elems.len, 2)], [_]ir.ValueId{ elem_v, val_v }, map_parts) |pe, part_v, part| {
                            if (pe == hir_mod.none_node_id or self.hir.kindOf(pe) != .parameter) continue;
                            try self.bindTarget(hir_mod.parameterOf(self.hir, pe).name, part_v, part, is_mutable_target);
                        }
                    } else if (ety == .js_array_t and elem_type.holdsMixed()) {
                        try self.bindDestructurePattern(target_name_node, elem_v, null, elem_type, is_mutable_target);
                    } else if (ety == .js_array_t) {
                        // `for (const [a, b, ...] of pairs)`!
                        const row_ety = self.array_elem_types.get(elem_v) orelse .i64_t;
                        for (pat_elems, 0..) |pe, pi| {
                            if (pe == hir_mod.none_node_id or self.hir.kindOf(pe) != .parameter) continue;
                            const pp = hir_mod.parameterOf(self.hir, pe);
                            const pname = identText(self.hir, self.sint, pp.name) orelse continue;
                            const idx_c = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(pi) });
                            const pv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = row_ety, .a = elem_v, .b = idx_c });
                            try self.bindLocalValue(pname, pv, is_mutable_target);
                        }
                    }
                }
                try self.lowerStmt(fop.body);
                if (!self.blockHasTerminator(self.cur_block)) {
                    const ld_i = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = idx_slot });
                    const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                    const next_i = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ld_i, .b = c1 });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx_slot, .b = next_i });
                    const back_lt = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = next_i, .b = len_v });
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .br_if,
                        .ty = .void_t,
                        .a = back_lt,
                        .target_block = body_bb,
                        .else_block = exit_bb,
                    });
                }
                _ = self.loop_stack.pop();

                self.cur_block = cont_bb;
                const c_ld_i = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = idx_slot });
                const c_one = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                const c_next_i = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = c_ld_i, .b = c_one });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx_slot, .b = c_next_i });
                const c_lt = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = c_next_i, .b = len_v });
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .br_if,
                    .ty = .void_t,
                    .a = c_lt,
                    .target_block = body_bb,
                    .else_block = exit_bb,
                });

                self.cur_block = exit_bb;
            },
            .switch_stmt => {
                const my_label = self.pending_label;
                self.pending_label = null;
                const sp = hir_mod.switchOf(self.hir, id);
                const disc = try self.lowerExpr(sp.discriminant);
                const cases = self.hir.childSlice(sp.cases_start, sp.cases_len);
                const exit_bb = try self.f.addBlock();

                var case_bbs = try self.allocator.alloc(ir.BlockId, cases.len);
                defer self.allocator.free(case_bbs);
                var default_bb: ir.BlockId = exit_bb;
                for (cases, 0..) |cid, ci| {
                    case_bbs[ci] = try self.f.addBlock();
                    const cp = hir_mod.switchCaseOf(self.hir, cid);
                    if (cp.value == hir_mod.none_node_id) default_bb = case_bbs[ci];
                }

                // Dispatch chain (string cases use content equality `str_eq`, mixed int/float promotes to `f64`).
                const disc_ty = self.f.insts.items[disc].ty;
                for (cases, 0..) |cid, ci| {
                    const cp = hir_mod.switchCaseOf(self.hir, cid);
                    if (cp.value == hir_mod.none_node_id) continue;
                    var lhs_c = disc;
                    var cv = try self.lowerExpr(cp.value);
                    const cv_ty = self.f.insts.items[cv].ty;
                    const eq: ir.ValueId = if (disc_ty == .js_string_t and cv_ty == .js_string_t)
                        try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = lhs_c, .b = cv })
                    else if (disc_ty == .nanbox_t or cv_ty == .nanbox_t) blk_nb: {
                        break :blk_nb try self.callRuntime("__home_rt_strict_eq_nanbox", .bool_t, &.{ try self.boxMixed(lhs_c), try self.boxMixed(cv) });
                    } else blk: {
                        if (disc_ty == .f64_t and cv_ty == .i64_t) {
                            cv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = cv });
                        } else if (cv_ty == .f64_t and disc_ty == .i64_t) {
                            lhs_c = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = lhs_c });
                        }
                        break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = lhs_c, .b = cv });
                    };
                    const next_test = try self.f.addBlock();
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .br_if,
                        .ty = .void_t,
                        .a = eq,
                        .target_block = case_bbs[ci],
                        .else_block = next_test,
                    });
                    self.cur_block = next_test;
                }
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = default_bb });

                // Case bodies (with JS fallthrough support and block scoping!)
                try self.loop_stack.append(self.allocator, .{ .break_bb = exit_bb, .continue_bb = null, .label = my_label, .finally_depth = self.finally_stack.items.len });
                var sw_snap = try self.saveScope();
                defer self.restoreScope(&sw_snap);
                for (cases, 0..) |cid, ci| {
                    const cp = hir_mod.switchCaseOf(self.hir, cid);
                    self.cur_block = case_bbs[ci];
                    for (self.hir.childSlice(cp.stmts_start, cp.stmts_len)) |st| {
                        try self.lowerStmt(st);
                    }
                    if (!self.blockHasTerminator(self.cur_block)) {
                        const fallthrough = if (ci + 1 < cases.len) case_bbs[ci + 1] else exit_bb;
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = fallthrough });
                    }
                }
                _ = self.loop_stack.pop();
                self.cur_block = exit_bb;
            },
            .labeled_stmt => {
                const lp = hir_mod.labeledStmtOf(self.hir, id);
                const lname = identText(self.hir, self.sint, lp.label);
                if (lp.body == hir_mod.none_node_id) return;
                const bk = self.hir.kindOf(lp.body);
                if (bk == .while_stmt or bk == .do_while_stmt or bk == .for_stmt or bk == .for_in_stmt or bk == .for_of_stmt or bk == .switch_stmt) {
                    const prev = self.pending_label;
                    self.pending_label = lname;
                    try self.lowerStmt(lp.body);
                    self.pending_label = prev;
                } else {
                    const exit_bb = try self.f.addBlock();
                    try self.loop_stack.append(self.allocator, .{ .break_bb = exit_bb, .continue_bb = null, .label = lname, .finally_depth = self.finally_stack.items.len });
                    try self.lowerStmt(lp.body);
                    _ = self.loop_stack.pop();
                    if (!self.blockHasTerminator(self.cur_block)) {
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = exit_bb });
                    }
                    self.cur_block = exit_bb;
                }
            },
            .break_stmt => {
                const lbl = identText(self.hir, self.sint, hir_mod.labelOf(self.hir, id).label);
                var idx = self.loop_stack.items.len;
                while (idx > 0) {
                    idx -= 1;
                    const entry = self.loop_stack.items[idx];
                    const matched = if (lbl) |want|
                        (if (entry.label) |have| std.mem.eql(u8, want, have) else false)
                    else
                        true;
                    if (matched) {
                        try self.emitActiveFinallyBlocks(entry.finally_depth);
                        if (!self.blockHasTerminator(self.cur_block)) {
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = entry.break_bb });
                        }
                        break;
                    }
                }
            },
            .continue_stmt => {
                const lbl = identText(self.hir, self.sint, hir_mod.labelOf(self.hir, id).label);
                var idx = self.loop_stack.items.len;
                while (idx > 0) {
                    idx -= 1;
                    const entry = self.loop_stack.items[idx];
                    if (entry.continue_bb) |target| {
                        const matched = if (lbl) |want|
                            (if (entry.label) |have| std.mem.eql(u8, want, have) else false)
                        else
                            true;
                        if (matched) {
                            try self.emitActiveFinallyBlocks(entry.finally_depth);
                            if (!self.blockHasTerminator(self.cur_block)) {
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = target });
                            }
                            break;
                        }
                    }
                }
            },
            .try_stmt => {
                const tp = hir_mod.tryOf(self.hir, id);
                const has_catch = tp.catch_block != hir_mod.none_node_id;
                const has_finally = tp.finally_block != hir_mod.none_node_id;
                const catch_bb = try self.f.addBlock();
                self.f.blocks.items[catch_bb].is_cold = true;
                self.f.blocks.items[catch_bb].is_catch_pad = true;
                const merge_bb = try self.f.addBlock();

                const prev_catch = self.active_catch_block;
                const prev_thrown_shape = self.active_thrown_shape;
                self.active_catch_block = catch_bb;
                self.active_thrown_shape = null;
                if (has_finally) try self.finally_stack.append(self.allocator, .{ .block = tp.finally_block, .prev_catch = prev_catch });
                try self.lowerStmt(tp.block);
                const caught_shape = self.active_thrown_shape;
                self.active_catch_block = prev_catch;
                self.active_thrown_shape = prev_thrown_shape;
                if (!self.blockHasTerminator(self.cur_block)) {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                }

                self.cur_block = catch_bb;
                {
                    var catch_snap = try self.saveScope();
                    defer self.restoreScope(&catch_snap);
                    const exc_val = try self.f.emit(catch_bb, .{ .id = 0, .op = .catch_exc, .ty = if (caught_shape != null) .aot_obj_t else .nanbox_t });
                    if (caught_shape) |csid| {
                        try self.val_shapes.put(exc_val, csid);
                    }
                    if (has_catch) {
                        if (tp.catch_param != hir_mod.none_node_id) {
                            if (identText(self.hir, self.sint, tp.catch_param)) |ep_name| {
                                _ = self.mutable_locals.remove(ep_name);
                                try self.env.put(ep_name, exc_val);
                                try self.local_types.put(ep_name, if (caught_shape) |csid| .{ .class = csid } else .unknown);
                                if (caught_shape) |csid| {
                                    try self.local_shapes.put(ep_name, csid);
                                }
                            }
                        }
                        if (has_finally) {
                            // Route exceptions thrown inside `catch` through `finally` before rethrowing to `prev_catch`!
                            const catch_rethrow_bb = try self.f.addBlock();
                            self.f.blocks.items[catch_rethrow_bb].is_cold = true;
                            self.f.blocks.items[catch_rethrow_bb].is_catch_pad = true;
                            self.active_catch_block = catch_rethrow_bb;
                            try self.lowerStmt(tp.catch_block);
                            self.active_catch_block = prev_catch;
                            if (!self.blockHasTerminator(self.cur_block)) {
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                            }

                            self.cur_block = catch_rethrow_bb;
                            const re_exc = try self.f.emit(catch_rethrow_bb, .{ .id = 0, .op = .catch_exc, .ty = .nanbox_t });
                            const saved_fe = self.finally_stack.pop().?;
                            try self.lowerStmt(tp.finally_block);
                            try self.finally_stack.append(self.allocator, saved_fe);
                            if (!self.blockHasTerminator(self.cur_block)) {
                                _ = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .throw_exc,
                                    .ty = .void_t,
                                    .a = re_exc,
                                    .catch_block = prev_catch,
                                });
                            }
                        } else {
                            try self.lowerStmt(tp.catch_block);
                        }
                    } else if (has_finally) {
                        // `try { ... } finally { ... }` without `catch`: run finally then rethrow!
                        const saved_fe = self.finally_stack.pop().?;
                        try self.lowerStmt(tp.finally_block);
                        try self.finally_stack.append(self.allocator, saved_fe);
                        if (!self.blockHasTerminator(self.cur_block)) {
                            _ = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .throw_exc,
                                .ty = .void_t,
                                .a = exc_val,
                                .catch_block = prev_catch,
                            });
                        }
                    }
                }
                if (has_finally) _ = self.finally_stack.pop();
                if (!self.blockHasTerminator(self.cur_block)) {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                }

                self.cur_block = merge_bb;
                if (has_finally) {
                    try self.lowerStmt(tp.finally_block);
                }
            },
            .throw_stmt => {
                const val_id = hir_mod.throwOf(self.hir, id).value;
                var exc = try self.lowerExpr(val_id);
                if (self.shapeOfValue(val_id, exc)) |esid| {
                    self.active_thrown_shape = esid;
                } else {
                    exc = try self.boxToNanbox(exc);
                }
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
                var val = if (rp.value != hir_mod.none_node_id)
                    try self.lowerExpr(rp.value)
                else
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                if (self.inline_return_bb) |ret_bb| {
                    if (self.inline_return_slot) |rslot| {
                        const sty = self.f.insts.items[rslot].ty;
                        if (sty == .f64_t and self.f.insts.items[val].ty == .i64_t) {
                            val = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = val });
                        } else if (sty == .nanbox_t) {
                            self.f.insts.items[rslot].ty = self.f.insts.items[val].ty;
                        }
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = rslot, .b = val });
                    }
                    try self.emitActiveFinallyBlocks(self.inline_finally_depth);
                    if (!self.blockHasTerminator(self.cur_block)) {
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = ret_bb });
                    }
                    return;
                }
                val = try self.toNumberArray(val, self.result_type, false);
                val = try self.toBoxedArray(val, self.result_type);
                val = try self.coerceReturn(val, self.f.return_type);
                if (self.f.return_type == .aot_obj_t) {
                    if (self.val_shapes.get(val)) |rsid| {
                        if (!self.ctx.fn_return_shape_conflict.contains(self.f.name)) {
                            if (self.ctx.fn_return_shapes.get(self.f.name)) |prev_sid| {
                                if (prev_sid != rsid) {
                                    _ = self.ctx.fn_return_shapes.remove(self.f.name);
                                    try self.ctx.fn_return_shape_conflict.put(self.f.name, {});
                                }
                            } else {
                                try self.ctx.fn_return_shapes.put(self.f.name, rsid);
                            }
                        }
                    }
                } else if (self.f.return_type == .js_array_t) {
                    if (self.array_elem_types.get(val)) |aet| {
                        try self.ctx.fn_return_arr_types.put(self.f.name, aet);
                    }
                    if (self.array_elem_shapes.get(val)) |asid| {
                        try self.ctx.fn_return_arr_shapes.put(self.f.name, asid);
                    }
                }
                try self.emitActiveFinallyBlocks(0);
                if (!self.blockHasTerminator(self.cur_block)) {
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .ret, .ty = .void_t, .a = val });
                }
            },
            else => {
                _ = try self.lowerExpr(id);
            },
        }
    }

    /// Lower an expression whose members or elements are read. A string or an array that could have
    /// been empty is not empty here.
    fn lowerObject(self: *FnBuilder, id: NodeId) anyerror!ir.ValueId {
        const v = try self.lowerExpr(id);
        const inst = self.f.insts.items[v];
        if (inst.ty != .nanbox_t or inst.op == .const_null or inst.op == .const_undef) return v;
        const t = (try self.typeOf(id)).present();
        return if (t == .string or t == .map or pointerType(t) == .js_array_t) self.unboxAs(v, t) else v;
    }

    fn lowerExpr(self: *FnBuilder, id: NodeId) anyerror!ir.ValueId {
        const v = try self.lowerExprValue(id);
        if (id == hir_mod.none_node_id) return v;
        return switch (self.hir.kindOf(id)) {
            .call_expr => blk: {
                const t = try self.typeOf(id);
                if (t == .typed and self.makesTypedArray(id)) try self.sealTyped(v);
                break :blk self.noteType(v, t);
            },
            .new_expr => blk: {
                const t = try self.typeOf(id);
                if (t == .typed) try self.sealTyped(v);
                break :blk self.noteType(v, t);
            },
            .identifier, .member_access, .element_access, .array_literal => self.noteType(v, try self.typeOf(id)),
            else => {
                if (self.f.insts.items[v].ty == .js_array_t) try self.noteArray(v, try self.typeOf(id));
                return v;
            },
        };
    }

    /// Keep the length of the new typed array `v` as it is.
    fn sealTyped(self: *FnBuilder, v: ir.ValueId) !void {
        if (self.f.insts.items[v].ty == .js_array_t) _ = try self.callRuntime("__home_rt_packed_arr_seal", .js_array_t, &.{v});
    }

    /// Whether `call` is a method that makes a new typed array.
    fn makesTypedArray(self: *const FnBuilder, call: NodeId) bool {
        const callee = hir_mod.callOf(self.hir, call).callee;
        if (self.hir.kindOf(callee) != .member_access) return false;
        const makers = std.StaticStringMap(void).initComptime(.{
            .{"map"},        .{"filter"}, .{"slice"}, .{"subarray"}, .{"toSorted"},
            .{"toReversed"}, .{"with"},   .{"from"},  .{"of"},
        });
        return makers.has(self.sint.get(hir_mod.memberOf(self.hir, callee).name));
    }

    // ---- static types ----

    fn scope(self: *const FnBuilder) static_types.Scope {
        return .{
            .mod = self.mod,
            .names = &self.local_types,
            .this = self.local_shapes.get("this") orelse 0,
            .bound = .{ .context = self, .contains = isLocalName },
        };
    }

    fn isLocalName(context: *const anyopaque, name: []const u8) bool {
        const self: *const FnBuilder = @ptrCast(@alignCast(context));
        return self.env.contains(name) or self.mutable_locals.contains(name) or self.boxed_cells.contains(name);
    }

    /// Whether `name` is a variable, here or at the top of a module, and not a function of the program.
    fn isVariable(self: *const FnBuilder, name: []const u8) bool {
        return isLocalName(self, name) or (self.ctx.module_globals.contains(name) and !self.ctx.fn_decls.contains(name));
    }

    fn typeOf(self: *FnBuilder, id: NodeId) !StaticType {
        return self.ctx.types.?.expression(&self.scope(), id);
    }

    /// The type of a parameter: its annotation, else what it is given, else its default value.
    fn paramType(self: *FnBuilder, pp: hir_mod.ParameterPayload, given: StaticType) !StaticType {
        if (pp.type_annotation != hir_mod.none_node_id) return self.ctx.types.?.fromNode(self.mod, pp.type_annotation);
        return if (given == .unknown) self.typeOf(pp.default_value) else given;
    }

    /// Record what `t` says about `v`, a value whose own type may only be "64 bits".
    fn noteType(self: *FnBuilder, v: ir.ValueId, t: StaticType) !ir.ValueId {
        const inst = &self.f.insts.items[v];
        const inst_is_array = inst.ty == .js_array_t or (inst.ty == .i64_t and pointerType(t) == .js_array_t);
        if (inst.ty == .i64_t) switch (inst.op) {
            // These are typed by an array element or a callback, which defaults to i64.
            .get_packed_elem, .call_closure, .load_local => {
                if (pointerType(t)) |ty| inst.ty = ty;
                if (t == .boolean and inst.op == .call_closure) inst.ty = .bool_t;
                if (t == .mixed) inst.ty = .nanbox_t;
            },
            else => {},
        };
        switch (t) {
            .class => |sid| {
                const is_pointer = switch (inst.ty) {
                    .aot_obj_t => true,
                    .nanbox_t => inst.op == .param or inst.op == .load_local,
                    else => false,
                };
                if (is_pointer and !self.val_shapes.contains(v)) try self.val_shapes.put(v, sid);
            },
            .array => |elem| if (inst.ty == .js_array_t and (self.array_elem_types.get(v) orelse .i64_t) == .i64_t) {
                if (elem.* == .string) try self.array_elem_types.put(v, .js_string_t);
                if (elem.* == .boolean) try self.array_elem_types.put(v, .bool_t);
                if (elem.* == .array) {
                    try self.array_elem_types.put(v, .js_array_t);
                    if (!self.nested_array_elem_types.contains(v)) {
                        try self.nested_array_elem_types.put(v, if (elem.array.* == .string) .js_string_t else .i64_t);
                    }
                }
            },
            .number => try self.number_vals.put(v, {}),
            .maybe => |inner| if (inst.ty == .nanbox_t and holdsBoxed(inner.*)) {
                try self.boxed_vals.put(v, {});
            } else if (pointerType(inner.*) == inst.ty and inst.ty != .js_string_t and !self.isEmptyConst(v)) {
                return self.noteType(v, inner.*);
            },
            .mixed => if (inst.ty == .nanbox_t) try self.boxed_vals.put(v, {}),
            .map => if (!self.isEmptyConst(v)) {
                const m = if (inst.ty == .raw_ptr_t) v else try self.unboxPtr(v, .raw_ptr_t);
                try self.noteMap(m, t);
                return m;
            },
            else => {},
        }
        if (inst_is_array and t.holdsMixed()) try self.array_elem_types.put(v, .nanbox_t);
        if (inst_is_array and t == .array and t.array.holdsMixed()) try self.nested_array_elem_types.put(v, .nanbox_t);
        const out = try self.toNumberArray(v, t, true);
        try self.noteArray(out, t);
        return out;
    }

    /// Record what the map `m` holds.
    fn noteMap(self: *FnBuilder, m: ir.ValueId, t: StaticType) !void {
        try self.map_types.put(m, t);
        for (t.map, [_]*std.AutoHashMap(ir.ValueId, ir.ValType){ &self.map_key_types, &self.map_val_types }) |part, types| {
            const known = types.get(m) orelse .i64_t;
            if (known != .i64_t) continue;
            try types.put(m, self.ctx.mapPartType(part));
        }
    }

    /// Record what `v`, an array or object from map `m`, is.
    fn noteMapValue(self: *FnBuilder, v: ir.ValueId, m: ir.ValueId) !ir.ValueId {
        const t = self.mapParts(m)[1].present();
        return if (pointerType(t) == self.f.insts.items[v].ty) self.noteType(v, t) else v;
    }

    /// The static types of the keys and values of map `m`.
    fn mapParts(self: *const FnBuilder, m: ir.ValueId) [2]StaticType {
        const t = self.map_types.get(m) orelse return .{ .unknown, .unknown };
        return t.map.*;
    }

    /// Record the type of an array, for what depends on more than how it holds its elements.
    fn noteArray(self: *FnBuilder, v: ir.ValueId, static: StaticType) !void {
        const t = static.present();
        if (self.f.insts.items[v].ty != .js_array_t) return;
        if (t == .typed) try self.array_elem_types.put(v, if (t.typed.isFloat()) .f64_t else .i64_t);
        if (t == .typed or t.element() != .unknown) try self.array_types.put(v, t);
    }

    /// Describe the elements of array `v` to the runtime.
    fn elementKind(self: *const FnBuilder, v: ir.ValueId) ElementKind {
        if (self.entry_pair_val_types.get(v)) |ty| {
            var kind = self.ctx.elementKind(.unknown, ty, null);
            kind.depth += 1;
            kind.pair = kind.depth == 1;
            return kind;
        }
        var kind = self.ctx.elementKind(self.array_types.get(v) orelse .unknown, self.array_elem_types.get(v) orelse .i64_t, self.nested_array_elem_types.get(v));
        if (self.pair_val_types.get(v)) |ty| {
            kind = self.ctx.elementKind(.unknown, ty, null);
            kind.pair = kind.depth == 0;
        }
        return kind;
    }

    fn constInt(self: *FnBuilder, n: i64) !ir.ValueId {
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = n });
    }

    /// An array as a string: its elements with commas between them.
    fn arrayToStr(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        const no_separator = try self.constInt(0);
        return self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .packed_array_join,
            .ty = .js_string_t,
            .a = v,
            .b = no_separator,
            .imm_i64 = self.elementKind(v).code(),
        });
    }

    /// Prepare `v` for `str_concat`, which takes strings and plain numbers and booleans.
    fn concatOperand(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        return switch (self.f.insts.items[v].ty) {
            .nanbox_t => self.nanboxToStr(v),
            .js_array_t => self.arrayToStr(v),
            else => v,
        };
    }

    // ---- typed arrays ----

    /// The typed array class that global `name` stands for.
    fn typedKindNamed(self: *FnBuilder, name: []const u8) ?TypedKind {
        const kind = TypedKind.fromName(name) orelse return null;
        return if (self.ctx.types.?.isGlobal(&self.scope(), name)) kind else null;
    }

    /// The class of typed array `v`, or `null` when it is not known to be one.
    fn typedKind(self: *const FnBuilder, v: ir.ValueId) ?TypedKind {
        if (self.array_types.get(v)) |t| if (t == .typed) return t.typed;
        return if (self.buf_vals.contains(v)) .uint8 else null;
    }

    /// What `v` becomes when it is stored in a typed array.
    fn wrapTyped(self: *FnBuilder, kind: TypedKind, value: ir.ValueId) !ir.ValueId {
        const v = switch (self.f.insts.items[value].ty) {
            .js_string_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_to_f64, .ty = .f64_t, .a = value }),
            .nanbox_t => try self.toF64(value),
            else => value,
        };
        const inst = self.f.insts.items[v];
        if (kind == .float64) return self.toF64(v);
        if (kind == .float32) {
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .math_fround, .ty = .f64_t, .a = try self.toF64(v) });
        }
        if (inst.op == .const_i64) return self.constInt(@bitCast(kind.slot(@floatFromInt(inst.imm_i64))));
        if (inst.ty == .f64_t or kind == .uint8_clamped) {
            const code = try self.constInt(@backingInt(kind));
            return self.callRuntime("__home_rt_typed_slot", .i64_t, &.{ code, try self.toF64(v) });
        }
        const op: ir.Opcode, const operand: i64 = switch (kind) {
            .uint8 => .{ .bit_and, 0xFF },
            .uint16 => .{ .bit_and, 0xFFFF },
            .uint32 => .{ .bit_and, 0xFFFF_FFFF },
            .int8 => .{ .shl, 56 },
            .int16 => .{ .shl, 48 },
            else => .{ .shl, 32 },
        };
        const c = try self.constInt(operand);
        const low = try self.f.emit(self.cur_block, .{ .id = 0, .op = op, .ty = .i64_t, .a = v, .b = c });
        if (op == .bit_and) return low;
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = low, .b = c });
    }

    /// How the runtime converts the elements of `src` for a typed array of class `kind`.
    fn typedConversion(self: *FnBuilder, kind: TypedKind, src: ir.ValueId) !ir.ValueId {
        const how: aot_rt.abi.TypedConversion = .{ .to = kind, .from = self.elementKind(src).leaf };
        return self.constInt(@as(u8, @bitCast(how)));
    }

    /// A new typed array with the elements of array `src`.
    fn typedArrayFrom(self: *FnBuilder, kind: TypedKind, src: ir.ValueId) !ir.ValueId {
        const arr = if (self.typedKind(src) == kind)
            try self.callRuntime("__home_rt_packed_arr_clone", .js_array_t, &.{src})
        else
            try self.callRuntime("__home_rt_typed_arr_from", .js_array_t, &.{ src, try self.typedConversion(kind, src) });
        try self.noteArray(arr, .{ .typed = kind });
        return arr;
    }

    /// Lower the source of a new typed array. Sets, maps and strings become arrays.
    fn lowerTypedSource(self: *FnBuilder, id: NodeId) anyerror!ir.ValueId {
        const v = try self.lowerObject(id);
        if (self.f.insts.items[v].ty == .raw_ptr_t and self.map_val_types.contains(v)) {
            const keys = try self.callRuntime("__home_rt_map_keys", .js_array_t, &.{v});
            try self.array_elem_types.put(keys, self.map_key_types.get(v) orelse .i64_t);
            return keys;
        }
        return v;
    }

    /// `new Uint8Array(...)` and the like.
    fn lowerNewTypedArray(self: *FnBuilder, kind: TypedKind, args: []const NodeId) anyerror!ir.ValueId {
        const src = if (args.len > 0) try self.lowerTypedSource(args[0]) else try self.constInt(0);
        if (self.f.insts.items[src].ty == .js_array_t) return self.typedArrayFrom(kind, src);
        const len = try self.coerceStore(src, .i64_t);
        const arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array_sized, .ty = .js_array_t, .a = len });
        try self.noteArray(arr, .{ .typed = kind });
        return arr;
    }

    /// `Uint8Array.from(...)` and `Uint8Array.of(...)`; `null` when the arguments are not supported.
    fn lowerTypedArrayMaker(self: *FnBuilder, kind: TypedKind, method: []const u8, args: []const NodeId) anyerror!?ir.ValueId {
        for (args) |a| if (self.hir.kindOf(a) == .spread) return null;
        if (std.mem.eql(u8, method, "of")) {
            const arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = @intCast(@max(args.len, 8)) });
            for (args) |a| {
                const v = try self.wrapTyped(kind, try self.lowerExpr(a));
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = v });
            }
            try self.noteArray(arr, .{ .typed = kind });
            return arr;
        }
        if (!std.mem.eql(u8, method, "from") or args.len == 0) return null;
        if (args.len > 1) {
            const callback = self.hir.kindOf(args[1]);
            if (callback != .arrow_fn and callback != .fn_expr and !try self.isNamedCallback(args[1])) return null;
            return try self.typedArrayFrom(kind, try self.lowerArrayFromMapFn(args[0], args[1]));
        }
        var src = try self.lowerTypedSource(args[0]);
        if (self.f.insts.items[src].ty == .js_string_t) {
            const empty = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try self.ctx.module_ir.addString("") });
            src = try self.callRuntime("__home_rt_str_split", .js_array_t, &.{ src, empty });
            try self.array_elem_types.put(src, .js_string_t);
        }
        return if (self.f.insts.items[src].ty == .js_array_t) try self.typedArrayFrom(kind, src) else null;
    }

    /// When fractions can get into arrays, all number arrays hold f64. Make `v`, of static type `t`,
    /// one of them. The runtime and array literals make arrays of i64: `is_fresh` allows changing
    /// such an array in place, because nothing else refers to it.
    fn toNumberArray(self: *FnBuilder, v: ir.ValueId, t: StaticType, is_fresh: bool) !ir.ValueId {
        const inst = self.f.insts.items[v];
        if (!self.ctx.flow.?.float_arrays or inst.ty != .js_array_t or !t.holdsNumbers()) return v;
        const known = self.array_elem_types.get(v);
        if (t.array.* == .array) {
            try self.array_elem_types.put(v, .js_array_t);
            try self.nested_array_elem_types.put(v, if (t.array.array.* == .number) .f64_t else .js_array_t);
            return v;
        }
        if (known == .f64_t) return v;
        const holds_ints = switch (inst.op) {
            .alloc_packed_array, .packed_array_fill => true,
            .call_static => blk: {
                const name = inst.symbol orelse break :blk false;
                break :blk std.mem.startsWith(u8, name, "__home_rt_") and !std.mem.eql(u8, name, "__home_rt_global_get") and
                    !std.mem.eql(u8, name, "__home_rt_map_get");
            },
            else => false,
        };
        if (!holds_ints) {
            try self.array_elem_types.put(v, .f64_t);
            return v;
        }
        var arr = v;
        if (!is_fresh) arr = try self.callRuntime("__home_rt_packed_arr_clone", .js_array_t, &.{arr});
        arr = try self.callRuntime("__home_rt_packed_arr_ints_to_f64", .js_array_t, &.{arr});
        try self.array_elem_types.put(arr, .f64_t);
        return arr;
    }

    /// The runtime functions that take bytes or indexes expect an array of integers.
    fn toIntArray(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        if (self.f.insts.items[v].ty != .js_array_t or self.array_elem_types.get(v) != .f64_t) return v;
        const arr = try self.callRuntime("__home_rt_packed_arr_f64_to_ints", .js_array_t, &.{v});
        try self.array_elem_types.put(arr, .i64_t);
        return arr;
    }

    fn callRuntime(self: *FnBuilder, name: []const u8, ty: ir.ValType, args: []const ir.ValueId) !ir.ValueId {
        const span = try self.f.emitCallArgs(args);
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = ty, .symbol = try self.f.internSymbol(name), .args_start = span.start, .args_len = span.len });
    }

    /// Whether `v` is known to be a number, rather than 64 bits that may be a pointer.
    fn isNumberValue(self: *FnBuilder, v: ir.ValueId) bool {
        const inst = self.f.insts.items[v];
        if (inst.ty == .f64_t) return true;
        if (!isNumeric(inst.ty) or self.date_vals.contains(v) or self.bigint_vals.contains(v)) return false;
        return self.number_vals.contains(v) or switch (inst.op) {
            .param, .get_packed_elem, .load_field, .load_local, .call_closure, .call_static, .call_rt, .packed_array_pop => false,
            else => true,
        };
    }

    // ---- variables ----

    fn notesOf(self: *FnBuilder, v: ir.ValueId) ValueNotes {
        var notes: ValueNotes = .{
            .regex = self.regex_ids.get(v),
            .array_elem_shape = self.array_elem_shapes.get(v),
            .array_type = self.array_types.get(v),
            .map_type = self.map_types.get(v),
        };
        inline for (ValueNotes.type_maps, 0..) |name, i| notes.types[i] = @field(self, name).get(v);
        inline for (ValueNotes.flag_maps, 0..) |name, i| notes.flags[i] = @field(self, name).contains(v);
        return notes;
    }

    fn putNotes(self: *FnBuilder, v: ir.ValueId, notes: ValueNotes) !void {
        inline for (ValueNotes.type_maps, 0..) |name, i| if (notes.types[i]) |ty| try @field(self, name).put(v, ty);
        inline for (ValueNotes.flag_maps, 0..) |name, i| if (notes.flags[i]) try @field(self, name).put(v, {});
        if (notes.regex) |id| try self.regex_ids.put(v, id);
        if (notes.array_elem_shape) |sid| try self.array_elem_shapes.put(v, sid);
        if (notes.array_type) |t| try self.array_types.put(v, t);
        if (notes.map_type) |t| try self.map_types.put(v, t);
    }

    fn copyNotes(self: *FnBuilder, from: ir.ValueId, to: ir.ValueId) !void {
        try self.putNotes(to, self.notesOf(from));
    }

    /// Find object-literal field names that are `null` in one `return { ... }` of this function
    /// and an object-returning expression in another `return { ... }` (e.g. recursive tree nodes),
    /// so both return sites unify into a single `.aot_obj` shape (representing `null` as pointer `0`).
    fn scanNullableObjReturnKeys(self: *FnBuilder, body: NodeId) !void {
        var ret_objs: std.ArrayListUnmanaged(NodeId) = .empty;
        defer ret_objs.deinit(self.allocator);
        try collectReturnObjLiterals(self.allocator, self.hir, body, &ret_objs);
        if (ret_objs.items.len < 2) return;
        var null_keys = std.StringHashMap(void).init(self.allocator);
        defer null_keys.deinit();
        var obj_keys = std.StringHashMap(void).init(self.allocator);
        defer obj_keys.deinit();
        for (ret_objs.items) |oid| {
            const ol = hir_mod.objectLiteralOf(self.hir, oid);
            for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                if (self.hir.kindOf(pid) != .object_property) continue;
                const op = hir_mod.objectPropertyOf(self.hir, pid);
                const kn = identText(self.hir, self.sint, op.key) orelse continue;
                if (op.value == hir_mod.none_node_id) continue;
                const vk = self.hir.kindOf(op.value);
                if (vk == .literal_null) {
                    try null_keys.put(kn, {});
                } else if (vk == .object_literal) {
                    try obj_keys.put(kn, {});
                } else if (vk == .call_expr) {
                    const cp = hir_mod.callOf(self.hir, op.value);
                    if (identText(self.hir, self.sint, cp.callee)) |cname| {
                        if (std.mem.eql(u8, cname, self.f.name) or self.ctx.fn_return_types.get(cname) == .aot_obj_t) {
                            try obj_keys.put(kn, {});
                        }
                    }
                }
            }
        }
        var it = null_keys.keyIterator();
        while (it.next()) |kp| {
            if (obj_keys.contains(kp.*)) {
                try self.null_as_aot_obj_keys.put(kp.*, {});
            }
        }
    }

    fn collectReturnObjLiterals(allocator: std.mem.Allocator, hir: *const Hir, node: NodeId, out: *std.ArrayListUnmanaged(NodeId)) anyerror!void {
        if (node == hir_mod.none_node_id) return;
        const k = hir.kindOf(node);
        if (k == .fn_decl or k == .fn_expr or k == .arrow_fn) return;
        if (k == .return_stmt) {
            const v = hir_mod.returnOf(hir, node).value;
            if (v != hir_mod.none_node_id and hir.kindOf(v) == .object_literal) {
                try out.append(allocator, v);
            }
            return;
        }
        var children: std.ArrayListUnmanaged(NodeId) = .empty;
        defer children.deinit(allocator);
        try appendChildren(allocator, hir, node, &children);
        for (children.items) |ch| try collectReturnObjLiterals(allocator, hir, ch, out);
    }

    /// Find the variables that `body` assigns to, and those that closures refer to.
    fn scanVariables(self: *FnBuilder, body: NodeId) !void {
        try self.scanVariablesIn(body, false);
    }

    fn scanVariablesIn(self: *FnBuilder, id: NodeId, in_closure: bool) anyerror!void {
        if (id == hir_mod.none_node_id) return;
        const hir = self.hir;
        const kind = hir.kindOf(id);
        switch (kind) {
            .identifier => if (in_closure) {
                if (identText(hir, self.sint, id)) |name| try self.closed_over.put(name, {});
            },
            .assignment => try self.scanAssigned(hir_mod.assignmentOf(hir, id).target),
            .update_op => try self.scanAssigned(hir.update_payloads.items[hir.payloads.items[id]].operand),
            .for_of_stmt, .for_in_stmt => try self.scanAssigned(hir_mod.forInOf(hir, id).target),
            else => {},
        }
        var children: std.ArrayListUnmanaged(NodeId) = .empty;
        defer children.deinit(self.allocator);
        try appendChildren(self.allocator, hir, id, &children);
        // A callback that array methods run in place shares the variables of this function.
        const runs_inline = kind == .call_expr and blk: {
            const callee = hir_mod.callOf(hir, id).callee;
            break :blk callee != hir_mod.none_node_id and hir.kindOf(callee) == .member_access and
                runsCallbackInline(self.sint.get(hir_mod.memberOf(hir, callee).name));
        };
        const is_function = kind == .arrow_fn or kind == .fn_expr or kind == .fn_decl;
        for (children.items) |child| {
            if (runs_inline and child != hir_mod.none_node_id and (hir.kindOf(child) == .arrow_fn or hir.kindOf(child) == .fn_expr)) {
                var parts: std.ArrayListUnmanaged(NodeId) = .empty;
                defer parts.deinit(self.allocator);
                try appendChildren(self.allocator, hir, child, &parts);
                for (parts.items) |part| try self.scanVariablesIn(part, in_closure);
            } else {
                try self.scanVariablesIn(child, in_closure or is_function);
            }
        }
    }

    fn scanAssigned(self: *FnBuilder, target: NodeId) anyerror!void {
        try collectAssigned(self.allocator, self.hir, self.sint, target, &self.assigned);
    }

    /// Declare a variable that holds `val` at first. A closure has to see later assignments, so a
    /// variable it shares with this function lives in a cell on the heap.
    fn declareVariable(self: *FnBuilder, name: []const u8, val: ir.ValueId) !void {
        const ty = self.f.insts.items[val].ty;
        _ = self.env.remove(name);
        _ = self.local_fn_aliases.remove(name);
        if (!self.in_for_init and self.assigned.contains(name) and self.closed_over.contains(name)) {
            const cell = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_aot_obj, .ty = .aot_obj_t, .imm_i64 = 1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = cell, .b = val, .slot_index = 0 });
            try self.boxed_cells.put(name, cell);
            try self.boxed_cell_types.put(name, ty);
            _ = self.mutable_locals.remove(name);
            return self.copyNotes(val, cell);
        }
        const slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = ty });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = val });
        try self.mutable_locals.put(name, slot);
        _ = self.boxed_cells.remove(name);
        try self.copyNotes(val, slot);
    }

    fn storeVariable(self: *FnBuilder, name: []const u8, val: ir.ValueId) !void {
        if (self.boxed_cells.get(name)) |cell| {
            const v = try self.coerceStore(val, self.boxed_cell_types.get(name) orelse .i64_t);
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = cell, .b = v, .slot_index = 0 });
        } else if (self.mutable_locals.get(name)) |slot| {
            const v = try self.coerceStore(val, self.f.insts.items[slot].ty);
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = v });
            try self.copyNotes(val, slot);
        } else if (!self.env.contains(name) and self.ctx.module_globals.contains(name)) {
            try self.emitGlobalStore(self.ctx.module_globals.get(name).?, val);
        } else {
            try self.env.put(name, val);
        }
    }

    /// Box a value that shares a place with values that are boxed already.
    fn boxMixed(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        return switch (self.f.insts.items[v].ty) {
            .nanbox_t => v,
            .js_string_t => self.boxValue(v, .string),
            else => self.boxToNanbox(v),
        };
    }

    /// Whether one of two alternatives is boxed and the other one is not and has to be. Pointers to
    /// anything but a string stay as they are.
    fn mixesBoxed(self: *FnBuilder, a: ir.ValueId, b: ir.ValueId) bool {
        const a_boxed = self.f.insts.items[a].ty == .nanbox_t;
        if (a_boxed == (self.f.insts.items[b].ty == .nanbox_t)) return false;
        const other = if (a_boxed) b else a;
        const ty = self.f.insts.items[other].ty;
        return ty == .js_string_t or ty == .bool_t or ty == .f64_t or self.isNumberValue(other);
    }

    fn unifyBoxed(self: *FnBuilder, a: ir.ValueId, b: ir.ValueId) !?[2]ir.ValueId {
        if (!self.mixesBoxed(a, b)) return null;
        return .{ try self.boxMixed(a), try self.boxMixed(b) };
    }

    /// Convert `v` to the format of the elements of an array of `ety`.
    fn unboxElement(self: *FnBuilder, v: ir.ValueId, ety: ir.ValType) !ir.ValueId {
        const inst = self.f.insts.items[v];
        if (inst.ty != .nanbox_t) return emitNumberAs(self.f, self.cur_block, v, ety);
        if (self.isEmptyConst(v) or !self.isBoxed(v)) return v;
        return switch (ety) {
            .js_string_t, .js_array_t => self.unboxPtr(v, ety),
            else => self.coerceStore(v, ety),
        };
    }

    /// Whether the `nanbox_t` value `v` certainly has its number or string boxed. Values of unknown
    /// type can also be plain bits.
    fn isBoxed(self: *const FnBuilder, v: ir.ValueId) bool {
        return self.boxed_vals.contains(v) or switch (self.f.insts.items[v].op) {
            .load_local, .get_prop_ic, .box_i64, .box_f64, .box_bool => true,
            else => false,
        };
    }

    /// The value of `id` for a place that takes a plain string, array or number, such as an array
    /// element. A variable that may also be empty holds it boxed.
    fn plainValue(self: *FnBuilder, id: NodeId, v: ir.ValueId, number: ir.ValType) !ir.ValueId {
        if (self.f.insts.items[v].ty != .nanbox_t or self.isEmptyConst(v)) return v;
        const t = try self.typeOf(id);
        return switch (t.present()) {
            .string, .array, .typed, .tuple => self.unboxAs(v, t.present()),
            .number, .boolean => if (t == .maybe or self.isBoxed(v)) self.coerceStore(v, if (t.present() == .number) number else .bool_t) else v,
            else => v,
        };
    }

    /// Unbox the arguments `ids` of a built-in function, or of a method of a string or an array.
    fn plainArgs(self: *FnBuilder, callee: NodeId, ids: []const NodeId, args: []ir.ValueId) !void {
        const types = self.ctx.types.?;
        const s = self.scope();
        var number: ir.ValType = if (self.ctx.flow.?.float_arrays) .f64_t else .i64_t;
        if (self.hir.kindOf(callee) == .member_access) {
            const object = hir_mod.memberOf(self.hir, callee).object;
            const owner = identText(self.hir, self.sint, object);
            if (owner != null and types.isGlobal(&s, owner.?) and !self.sema.class_to_shape.contains(owner.?)) {
                const takes_any = std.StaticStringMap(void).initComptime(.{ .{"console"}, .{"JSON"}, .{"Object"}, .{"Promise"}, .{"Reflect"} });
                if (takes_any.has(owner.?)) return;
                number = .f64_t;
            } else switch ((try self.typeOf(object)).present()) {
                .string, .array, .typed, .tuple => {},
                else => return,
            }
        } else {
            const name = identText(self.hir, self.sint, callee) orelse return;
            if (!types.isGlobal(&s, name) or StaticTypes.conversions.has(name)) return;
            number = .f64_t;
        }
        for (ids, args) |id, *v| if (self.hir.kindOf(id) != .spread) {
            v.* = try self.plainValue(id, v.*, number);
        };
    }

    fn isEmptyConst(self: *const FnBuilder, v: ir.ValueId) bool {
        const op = self.f.insts.items[v].op;
        return op == .const_null or op == .const_undef;
    }

    /// Convert `v` to the type `want` of the place it is stored in.
    fn coerceStore(self: *FnBuilder, v: ir.ValueId, want: ir.ValType) !ir.ValueId {
        const have = self.f.insts.items[v].ty;
        if (have == want) return v;
        if (want == .nanbox_t) return if (have == .bool_t or have == .js_string_t or self.isNumberValue(v)) self.boxValue(v, .unknown) else v;
        if (have == .nanbox_t) switch (want) {
            .f64_t => return self.toF64(v),
            .i64_t => return self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_i64, .ty = .i64_t, .a = v }),
            .bool_t => return self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_bool, .ty = .bool_t, .a = v }),
            else => return v,
        };
        return emitNumberAs(self.f, self.cur_block, v, want);
    }

    // ---- maps ----

    /// Map functions take keys and values as 64 bits, whatever their type.
    fn emitMapArgs(self: *FnBuilder, args: []const ir.ValueId) !ir.FunctionIr.CallArgs {
        var raw: [8]ir.ValueId = undefined;
        for (args, raw[0..args.len]) |v, *out| out.* = if (self.f.insts.items[v].ty == .f64_t) try self.boxToNanbox(v) else v;
        return self.f.emitCallArgs(raw[0..args.len]);
    }

    fn emitMapGet(self: *FnBuilder, args: ir.FunctionIr.CallArgs, ty: ir.ValType) !ir.ValueId {
        const v = try self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .call_static,
            .ty = if (ty == .f64_t) .nanbox_t else ty,
            .symbol = try self.f.internSymbol("__home_rt_map_get"),
            .args_start = args.start,
            .args_len = args.len,
        });
        return if (ty == .f64_t) self.toF64(v) else v;
    }

    /// Convert a key or value of `map` to the format its numbers have, which `types` keeps. Writing
    /// a fraction to a map without number types makes it one that holds f64.
    fn mapNumber(self: *FnBuilder, types: *std.AutoHashMap(ir.ValueId, ir.ValType), map: ir.ValueId, v: ir.ValueId, is_write: bool) !ir.ValueId {
        const have = self.f.insts.items[v].ty;
        const want = types.get(map) orelse .i64_t;
        if (want == .f64_t and (have == .nanbox_t or have == .i64_t)) return self.toF64(v);
        if (want == .i64_t and have == .f64_t) {
            if (!is_write) return emitNumberAs(self.f, self.cur_block, v, .i64_t);
            try types.put(map, .f64_t);
        }
        return v;
    }

    /// Label a new `Map` or `Set` whose type says that it holds numbers.
    fn noteMapNumbers(self: *FnBuilder, map: ir.ValueId, annotation: NodeId, init_node: NodeId) !void {
        if (!self.ctx.flow.?.float_arrays) return;
        const numbers = try self.ctx.mapNumbers(self.mod, annotation, init_node);
        if (numbers.key) try self.map_key_types.put(map, .f64_t);
        if (numbers.value) try self.map_val_types.put(map, .f64_t);
    }

    // ---- callbacks ----

    fn sortWith(self: *FnBuilder, arr: ir.ValueId, compare: ir.ValueId, ety: ir.ValType, t: StaticType) !ir.ValueId {
        if (!self.ctx.flow.?.float_callbacks) {
            return self.callRuntime(if (ety == .f64_t) "__home_rt_packed_arr_sort_cmp_f64" else "__home_rt_packed_arr_sort_cmp_i64", .js_array_t, &.{ arr, compare });
        }
        const holds_ints = ety == .i64_t and t.element() == .number;
        const ints = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intFromBool(holds_ints) });
        return self.callRuntime("__home_rt_packed_arr_sort_cmp_boxed", .js_array_t, &.{ arr, compare, ints });
    }

    /// Call a function that is only known when the program runs. `types` are those of `args`, where
    /// known, and `result` is that of the result.
    fn callUnknown(self: *FnBuilder, closure: ir.ValueId, args: []const ir.ValueId, types: []const StaticType, result: StaticType) !ir.ValueId {
        const boxed = self.ctx.flow.?.float_callbacks;
        const given = try self.allocator.alloc(ir.ValueId, @max(args.len, self.ctx.optional_arity));
        defer self.allocator.free(given);
        @memcpy(given[0..args.len], args);
        for (given[args.len..]) |*v| v.* = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
        if (boxed) for (given[0..args.len], 0..) |*v, i| {
            const is_number = self.isNumberValue(v.*) or (i < types.len and types[i] == .number and isNumeric(self.f.insts.items[v.*].ty));
            if (is_number) v.* = try self.boxToNanbox(v.*);
        };
        const ty: ir.ValType = if (!boxed) .i64_t else pointerType(result) orelse switch (result) {
            .boolean => .bool_t,
            .nothing => .i64_t,
            else => .nanbox_t,
        };
        const span = try self.f.emitCallArgs(given);
        const v = try self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .call_closure,
            .ty = ty,
            .a = closure,
            .args_start = span.start,
            .args_len = span.len,
            .catch_block = self.active_catch_block,
        });
        return if (boxed and result == .number) self.toF64(v) else v;
    }

    /// `callUnknown` for the call expression `id`.
    fn callUnknownAt(self: *FnBuilder, id: NodeId, closure: ir.ValueId, args: []const ir.ValueId) !ir.ValueId {
        const args_hir = hir_mod.callArgs(self.hir, id);
        const types = try self.allocator.alloc(StaticType, args.len);
        defer self.allocator.free(types);
        for (types, 0..) |*t, i| t.* = if (args.len == args_hir.len) try self.typeOf(args_hir[i]) else .unknown;
        return self.callUnknown(closure, args, types, try self.typeOf(id));
    }

    /// How the elements of array `arr` are read, given their static type.
    fn elemValType(self: *const FnBuilder, arr: ir.ValueId, elem: StaticType) ir.ValType {
        const known = self.array_elem_types.get(arr) orelse .i64_t;
        return if (known == .i64_t) pointerType(elem) orelse known else known;
    }

    fn unboxPtr(self: *FnBuilder, v: ir.ValueId, ty: ir.ValType) !ir.ValueId {
        const args = try self.f.emitCallArgs(&.{v});
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = ty, .symbol = try self.f.internSymbol("__home_rt_unbox_ptr"), .args_start = args.start, .args_len = args.len });
    }

    /// Unbox a property value of static type `t`. It stays boxed when the type is not known.
    fn unboxAs(self: *FnBuilder, v: ir.ValueId, t: StaticType) !ir.ValueId {
        if (self.f.insts.items[v].ty != .nanbox_t) return v;
        if (t == .map) return self.noteType(v, t);
        if (pointerType(t)) |ty| return self.noteType(try self.unboxPtr(v, ty), t);
        return switch (t) {
            .number => self.toF64(v),
            .boolean => self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_bool, .ty = .bool_t, .a = v }),
            else => v,
        };
    }

    /// Whether the pointer `v` can be 0 or a boxed `null` or `undefined`: a map has no value for the
    /// key, or the array it was read from also holds those.
    fn mayBeMissing(self: *const FnBuilder, v: ir.ValueId) bool {
        const inst = self.f.insts.items[v];
        return switch (inst.ty) {
            .js_array_t, .aot_obj_t, .raw_ptr_t => switch (inst.op) {
                .alloc_aot_obj, .alloc_packed_array, .alloc_packed_array_sized => false,
                else => true,
            },
            .js_string_t => inst.op == .call_static and std.mem.eql(u8, inst.symbol orelse "", "__home_rt_map_get"),
            else => false,
        };
    }

    /// Whether the pointer `v` points to something. Both 0 and boxed values fail this check.
    fn isPresent(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        const before = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = v, .b = try self.constInt(-1) });
        const high = try self.f.emit(self.cur_block, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = before, .b = try self.constInt(48) });
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = high, .b = try self.constInt(0) });
    }

    /// Box `v` as a JavaScript value, tagging pointers. `t` tells pointers held as i64 from numbers.
    fn boxValue(self: *FnBuilder, v: ir.ValueId, t: StaticType) !ir.ValueId {
        const have = self.f.insts.items[v].ty;
        const ty = if (have == .i64_t) pointerType(t) orelse have else have;
        const tag: i64 = switch (ty) {
            .aot_obj_t => 1,
            .js_string_t => 2,
            .js_closure_t => 6,
            .js_array_t => blk: {
                const kind = if (have != .js_array_t)
                    self.ctx.elementKind(t, .i64_t, null)
                else if (self.array_elem_types.contains(v) or self.array_types.contains(v))
                    self.elementKind(v)
                else
                    break :blk 7;
                return self.callRuntime("__home_rt_box_arr", .nanbox_t, &.{ v, try self.constInt(kind.code()) });
            },
            else => return self.boxToNanbox(v),
        };
        const tag_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = tag });
        const args = try self.f.emitCallArgs(&.{ v, tag_v });
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .nanbox_t, .symbol = try self.f.internSymbol("__home_rt_box_ptr"), .args_start = args.start, .args_len = args.len });
    }

    /// Read a property by name, from an object whose layout is not known here.
    fn readProp(self: *FnBuilder, obj: ir.ValueId, name: []const u8, t: StaticType) !ir.ValueId {
        const str_id = try self.ctx.module_ir.addString(name);
        const v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_prop_ic, .ty = .nanbox_t, .a = obj, .imm_i64 = str_id });
        return self.unboxAs(v, t);
    }

    fn writeProp(self: *FnBuilder, obj: ir.ValueId, name: []const u8, v: ir.ValueId, t: StaticType) !void {
        const boxed = try self.boxValue(v, t);
        const str_id = try self.ctx.module_ir.addString(name);
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .set_prop_ic, .ty = .void_t, .a = obj, .b = boxed, .imm_i64 = str_id });
    }

    /// Convert a returned value to the representation callers expect.
    fn coerceReturn(self: *FnBuilder, v: ir.ValueId, want: ir.ValType) !ir.ValueId {
        const inst = self.f.insts.items[v];
        if (inst.ty == .nanbox_t) {
            if (inst.op == .const_undef) return v;
            const is_boxed = switch (inst.op) {
                .get_prop_ic, .load_local => true,
                .call_closure => self.ctx.flow.?.float_callbacks,
                else => false,
            };
            switch (want) {
                .js_string_t, .js_array_t, .aot_obj_t => return self.unboxPtr(v, want),
                .f64_t => if (is_boxed) return self.toF64(v),
                .i64_t => if (is_boxed and self.result_type == .number) return self.coerceStore(v, .i64_t),
                .bool_t => if (is_boxed) return self.unboxAs(v, .boolean),
                else => {},
            }
        }
        if (want == .nanbox_t and self.result_type == .maybe and holdsBoxed(self.result_type.maybe.*)) return self.coerceStore(v, want);
        return emitNumberAs(self.f, self.cur_block, v, want);
    }

    // ---- calls by symbol ----

    /// Add the default values of the parameters a call leaves out or passes `undefined` for.
    fn fillDefaults(self: *FnBuilder, sym: []const u8, args: *std.ArrayListUnmanaged(ir.ValueId), args_hir: []const NodeId, has_this: bool) !void {
        const decl = self.ctx.fn_nodes.get(sym) orelse return;
        for (args_hir) |a| if (self.hir.kindOf(a) == .spread) return;
        const hir = &decl.mod.hir;
        const params = hir_mod.fnParams(hir, decl.node);
        const base: usize = @intFromBool(has_this);
        var needed: usize = 0;
        for (params, 0..) |pid, i| {
            if (hir_mod.parameterOf(hir, pid).flags.is_rest) break;
            needed = i + 1;
        }
        const param_types = self.ctx.fn_param_types.get(sym) orelse return;
        for (params[0..needed], 0..) |pid, i| {
            const pp = hir_mod.parameterOf(hir, pid);
            const at = base + i;
            const given = at < args.items.len;
            if (given and pp.default_value == hir_mod.none_node_id) continue;
            if (given and self.f.insts.items[args.items[at]].op != .const_undef) {
                // An optional parameter passed on may be missing too. A pointer is null then.
                const have = self.f.insts.items[args.items[at]].ty;
                const may_be_missing = (have == .js_string_t or have == .js_array_t or have == .aot_obj_t) and
                    i < args_hir.len and switch (self.hir.kindOf(args_hir[i])) {
                    .identifier, .member_access, .element_access, .call_expr, .conditional => true,
                    else => false,
                };
                if (may_be_missing) args.items[at] = try self.defaultIfNull(decl, i, args.items, has_this, at);
                continue;
            }
            const value = (try self.lowerDefault(decl, i, args.items, has_this)) orelse switch (param_types[at]) {
                .nanbox_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t }),
                .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.nan(f64) }),
                else => try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 }),
            };
            if (given) args.items[at] = value else try args.append(self.allocator, value);
        }
    }

    fn defaultIfNull(self: *FnBuilder, decl: ClassDeclRef, index: usize, args: []const ir.ValueId, has_this: bool, at: usize) !ir.ValueId {
        const v = args[at];
        const ty = self.f.insts.items[v].ty;
        const slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = ty, .imm_i64 = 1 });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = v });
        const default_bb = try self.f.addBlock();
        const merge_bb = try self.f.addBlock();
        const zero = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const is_null = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = v, .b = zero });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = is_null, .target_block = default_bb, .else_block = merge_bb });
        self.cur_block = default_bb;
        const value = (try self.lowerDefault(decl, index, args, has_this)) orelse v;
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = value });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
        self.cur_block = merge_bb;
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = ty, .a = slot });
    }

    /// What parameter `index` of `decl` gets, as a `want`, from a call that passes `given` without
    /// knowing the function. `args` holds the parameters before it.
    fn givenOrDefault(self: *FnBuilder, decl: ClassDeclRef, index: usize, given: ir.ValueId, args: []const ir.ValueId, want: ir.ValType) !ir.ValueId {
        const params = hir_mod.fnParams(&decl.mod.hir, decl.node);
        const have = self.f.insts.items[given].ty;
        const is_optional = index < params.len and blk: {
            const pp = hir_mod.parameterOf(&decl.mod.hir, params[index]);
            break :blk pp.default_value != hir_mod.none_node_id or pp.flags.is_optional;
        };
        // Such calls pass nothing in the registers for f64.
        if (!is_optional or have == .f64_t) return emitCallbackAs(self.f, self.cur_block, given, want);
        const is_missing = try self.callRuntime("__home_rt_is_undef_nanbox", .bool_t, &.{given});
        const slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = want, .imm_i64 = 1 });
        const default_bb = try self.f.addBlock();
        const given_bb = try self.f.addBlock();
        const merge_bb = try self.f.addBlock();
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = is_missing, .target_block = default_bb, .else_block = given_bb });
        self.cur_block = default_bb;
        var value = (try self.lowerDefault(decl, index, args, false)) orelse switch (want) {
            .nanbox_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t }),
            .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.nan(f64) }),
            else => try self.constInt(0),
        };
        const t = try self.ctx.types.?.fromNode(decl.mod, hir_mod.parameterOf(&decl.mod.hir, params[index]).type_annotation);
        value = try self.toBoxedArray(try self.toNumberArray(value, t, false), t);
        value = try self.coerceStore(value, want);
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = value });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
        self.cur_block = given_bb;
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = try emitCallbackAs(self.f, self.cur_block, given, want) });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
        self.cur_block = merge_bb;
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = want, .a = slot });
    }

    /// Evaluate the default value of parameter `index` where it is declared: it sees the parameters
    /// before it and `this`, not the variables of the caller.
    fn lowerDefault(self: *FnBuilder, decl: ClassDeclRef, index: usize, args: []const ir.ValueId, has_this: bool) !?ir.ValueId {
        const hir = &decl.mod.hir;
        const params = hir_mod.fnParams(hir, decl.node);
        const value = hir_mod.parameterOf(hir, params[index]).default_value;
        if (value == hir_mod.none_node_id) return null;
        if (decl.mod != self.mod) return self.lowerCrossModConst(hir, &decl.mod.sint, value);
        switch (hir.kindOf(value)) {
            .literal_number, .literal_string, .literal_bool => return try self.lowerExpr(value),
            else => {},
        }
        var snap = try self.saveScope();
        defer self.restoreScope(&snap);
        self.env.clearRetainingCapacity();
        self.mutable_locals.clearRetainingCapacity();
        self.boxed_cells.clearRetainingCapacity();
        self.local_shapes.clearRetainingCapacity();
        self.local_types.clearRetainingCapacity();
        const base: usize = @intFromBool(has_this);
        if (has_this) {
            try self.env.put("this", args[0]);
            if (self.val_shapes.get(args[0])) |sid| try self.local_shapes.put("this", sid);
        }
        for (params[0..index], args[base..][0..index]) |pid, arg| {
            const pp = hir_mod.parameterOf(hir, pid);
            const name = identText(hir, &decl.mod.sint, pp.name) orelse continue;
            const t = try self.paramType(pp, .unknown);
            try self.env.put(name, try self.noteType(arg, t));
            try self.local_types.put(name, t);
            if (self.val_shapes.get(arg)) |sid| try self.local_shapes.put(name, sid);
        }
        return try self.lowerExpr(value);
    }

    /// Call the function `sym` directly with `args`.
    fn callSymbol(self: *FnBuilder, sym: []const u8, args: []ir.ValueId) !ir.ValueId {
        try self.coerceCallArgs(sym, args);
        const span = try self.f.emitCallArgs(args);
        const v = try self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .call_static,
            .ty = self.ctx.fn_return_types.get(sym) orelse .i64_t,
            .symbol = try self.f.internSymbol(sym),
            .args_start = span.start,
            .args_len = span.len,
            .catch_block = self.active_catch_block,
        });
        if (self.ctx.fn_return_shapes.get(sym)) |sid| try self.val_shapes.put(v, sid);
        return v;
    }

    /// The function a callback name stands for, when a direct call can reach it.
    fn callbackTarget(self: *FnBuilder, name: []const u8) ?[]const u8 {
        if (self.local_fn_aliases.get(name)) |sym| return sym;
        if (isLocalName(self, name)) return null;
        return if (self.ctx.fn_decls.contains(name)) name else null;
    }

    /// Whether `node` names a function or closure that `callNamedCallback` can call.
    fn isNamedCallback(self: *FnBuilder, node: NodeId) !bool {
        if (self.builtinCallback(node) != null) return true;
        const name = identText(self.hir, self.sint, node) orelse return false;
        if (self.callbackTarget(name)) |sym| {
            const decl = self.ctx.fn_nodes.get(sym) orelse return false;
            const params = hir_mod.fnParams(&decl.mod.hir, decl.node);
            return params.len == 0 or !hir_mod.parameterOf(&decl.mod.hir, params[params.len - 1]).flags.is_rest;
        }
        return self.isVariable(name) and try self.typeOf(node) == .function;
    }

    /// The name of the built-in function `node` stands for, when `callBuiltin` can call it.
    fn builtinCallback(self: *FnBuilder, node: NodeId) ?[]const u8 {
        const types = self.ctx.types.?;
        const s = self.scope();
        if (types.isMathFunction(&s, node)) {
            const name = self.sint.get(hir_mod.memberOf(self.hir, node).name);
            return if (unary_math.has(name)) name else null;
        }
        const name = identText(self.hir, self.sint, node) orelse return null;
        return if (StaticTypes.conversions.has(name) and types.isGlobal(&s, name)) name else null;
    }

    const unary_math = std.StaticStringMap(void).initComptime(.{ .{"floor"}, .{"ceil"}, .{"round"}, .{"trunc"}, .{"abs"}, .{"sqrt"} });

    fn callNamedCallback(self: *FnBuilder, node: NodeId, given: []const ir.ValueId, types: []const StaticType) !ir.ValueId {
        if (self.builtinCallback(node)) |name| {
            if (unary_math.has(name)) return (try self.lowerMathIntrinsic(name, given[0..@min(given.len, 1)])).?;
            return (try self.lowerConversion(name, given)).?;
        }
        const name = identText(self.hir, self.sint, node).?;
        var args: std.ArrayListUnmanaged(ir.ValueId) = .empty;
        defer args.deinit(self.allocator);
        try args.appendSlice(self.allocator, given);
        if (self.callbackTarget(name)) |sym| {
            // A callback receives more arguments than it usually declares.
            args.shrinkRetainingCapacity(@min(given.len, self.ctx.fn_param_types.get(sym).?.len));
            try self.fillDefaults(sym, &args, &.{}, false);
            return self.callSymbol(sym, args.items);
        }
        const closure = try self.lowerExpr(node);
        const result = try self.ctx.types.?.callbackResult(&self.scope(), node, types);
        const known = self.known_closures.get(closure) orelse return self.callUnknown(closure, args.items, types, result);
        args.shrinkRetainingCapacity(@min(given.len, self.ctx.fn_param_types.get(known.symbol).?.len));
        try self.fillDefaults(known.symbol, &args, &.{}, false);
        try self.coerceCallArgs(known.symbol, args.items);
        const span = try self.f.emitCallArgs(args.items);
        return self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .call_closure,
            .ty = self.ctx.fn_return_types.get(known.symbol) orelse .i64_t,
            .a = known.direct,
            .args_start = span.start,
            .args_len = span.len,
            .catch_block = self.active_catch_block,
        });
    }

    /// Whether the callback `node` returns f64.
    fn callbackReturnsFloat(self: *FnBuilder, node: NodeId) bool {
        if (self.builtinCallback(node)) |name| return StaticTypes.conversions.get(name) orelse .number == .number;
        if (identText(self.hir, self.sint, node)) |name| {
            const sym = self.callbackTarget(name) orelse return self.ctx.flow.?.float_callbacks;
            return self.ctx.fn_return_types.get(sym) == .f64_t;
        }
        return self.ctx.flow.?.mayReturnFraction(self.mod, node) or
            subtreeHasFloat(self.hir, self.sint, hir_mod.fnDeclOf(self.hir, node).body);
    }

    /// Run a callback on `args`, whose static types are `types`: inline when it is written in place.
    fn evalCallback(self: *FnBuilder, node: NodeId, args: []const ir.ValueId, types: []const StaticType, default_ret_ty: ir.ValType) anyerror!ir.ValueId {
        const kind = self.hir.kindOf(node);
        if (kind == .arrow_fn or kind == .fn_expr) return self.evalInlineCallback(node, args, types, default_ret_ty);
        const v = try self.callNamedCallback(node, args, types);
        return self.noteType(v, try self.ctx.types.?.callbackResult(&self.scope(), node, types));
    }

    /// The representations of the elements of an array literal.
    const MixedKinds = struct {
        number: bool = false,
        string: bool = false,
        boolean: bool = false,
        pointer: bool = false,
        array: bool = false,
        empty: bool = false,
        /// Something whose bits may mean anything.
        opaque_bits: bool = false,

        fn add(self: *MixedKinds, ty: ir.ValType, is_number: bool) void {
            switch (ty) {
                .js_string_t => self.string = true,
                .bool_t => self.boolean = true,
                .aot_obj_t, .js_closure_t => self.pointer = true,
                .js_array_t => self.array = true,
                .void_t => self.empty = true,
                else => if (is_number) {
                    self.number = true;
                } else {
                    self.opaque_bits = true;
                },
            }
        }

        fn mix(self: MixedKinds) bool {
            if (self.opaque_bits) return false;
            const count = @as(u8, @intFromBool(self.number)) + @intFromBool(self.string) + @intFromBool(self.boolean) + @intFromBool(self.pointer) + @intFromBool(self.array);
            return count > 1 or (self.empty and (self.number or self.boolean or count == 0));
        }
    };

    /// Box `v`, of static type `t`, for an array that holds boxed values.
    fn boxElement(self: *FnBuilder, v: ir.ValueId, t: StaticType) !ir.ValueId {
        if (self.f.insts.items[v].ty != .nanbox_t) return self.boxValue(v, t);
        if (self.isEmptyConst(v) or self.isBoxed(v)) return v;
        return self.boxUnknown(v, t);
    }

    /// The boxed element `v`, as a value of static type `t`.
    fn unboxRead(self: *FnBuilder, v: ir.ValueId, t: StaticType) !ir.ValueId {
        try self.boxed_vals.put(v, {});
        return self.unboxAs(v, t);
    }

    /// Box objects for `console.log`, and arrays that may also be `null`.
    fn printable(self: *FnBuilder, v: ir.ValueId, t: StaticType) !ir.ValueId {
        return switch (self.f.insts.items[v].ty) {
            .aot_obj_t, .js_closure_t => self.boxValue(v, .unknown),
            .nanbox_t => if (pointerType(t.present()) == .js_array_t and !self.isEmptyConst(v)) self.boxUnknown(v, t) else v,
            else => v,
        };
    }

    /// Box a value whose representation is not known here: boxed already, or a bare pointer.
    fn boxUnknown(self: *FnBuilder, v: ir.ValueId, static: StaticType) !ir.ValueId {
        const t = static.present();
        const boxed = if (pointerType(t) == .js_array_t)
            try self.callRuntime("__home_rt_box_arr", .nanbox_t, &.{ v, try self.constInt(self.ctx.elementKind(t, .i64_t, null).code()) })
        else
            try self.callRuntime("__home_rt_box_any", .nanbox_t, &.{v});
        try self.boxed_vals.put(boxed, {});
        return boxed;
    }

    /// Whether the elements of array `arr` are boxed values.
    fn holdsBoxedElements(self: *const FnBuilder, arr: ir.ValueId) bool {
        return self.array_elem_types.get(arr) == .nanbox_t;
    }

    /// Give a place of type `t` that needs an array of boxed values one, made from `v`.
    fn toBoxedArray(self: *FnBuilder, v: ir.ValueId, t: StaticType) !ir.ValueId {
        if (!t.holdsMixed() or self.f.insts.items[v].ty != .js_array_t or self.holdsBoxedElements(v)) return v;
        const from = self.array_types.get(v) orelse return v;
        if (from.holdsMixed()) return v;
        const arr = try self.callRuntime("__home_rt_packed_arr_box", .js_array_t, &.{ v, try self.constInt(self.elementKind(v).code()) });
        return self.noteType(arr, t);
    }

    /// `Array(...)` and `new Array(...)`: one number is a length, anything else is an element.
    fn lowerArrayCall(self: *FnBuilder, args: []const NodeId, t: StaticType) anyerror!ir.ValueId {
        if (args.len == 1 and self.hir.kindOf(args[0]) != .spread and t.element() == .unknown) {
            const len = try self.coerceStore(try self.lowerExpr(args[0]), .i64_t);
            const arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array_sized, .ty = .js_array_t, .a = len });
            try self.array_elem_types.put(arr, .i64_t);
            return arr;
        }
        return self.lowerArrayElements(args, t);
    }

    /// A new array of the values of `elems`, whose static type is `t`.
    fn lowerArrayElements(self: *FnBuilder, elems: []const NodeId, t: StaticType) anyerror!ir.ValueId {
        const ElemItem = struct { val: ir.ValueId, is_spread: bool, spread_ety: ir.ValType = .i64_t, type: StaticType = .unknown };
        var items: std.ArrayListUnmanaged(ElemItem) = .empty;
        defer items.deinit(self.allocator);
        var has_float = false;
        var has_str = false;
        var has_arr = false;
        var has_obj = false;
        var common_obj_sid: ?sema_mod.ShapeId = null;
        var obj_sid_conflict = false;
        var all_regex = elems.len > 0;
        var nested_ety: ir.ValType = .i64_t;
        var kinds: MixedKinds = .{};
        for (elems) |e| {
            if (self.hir.kindOf(e) == .spread) {
                all_regex = false;
                const sp_expr = hir_mod.spreadOf(self.hir, e).expression;
                var sv = try self.lowerExpr(sp_expr);
                if (self.f.insts.items[sv].ty == .raw_ptr_t and self.map_val_types.contains(sv)) {
                    const kty = self.map_key_types.get(sv) orelse .i64_t;
                    const sp_c = try self.f.emitCallArgs(&.{sv});
                    sv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp_c.start, .args_len = sp_c.len });
                    try self.array_elem_types.put(sv, kty);
                } else if (self.f.insts.items[sv].ty == .js_string_t) {
                    const empty_sid = try self.ctx.module_ir.addString("");
                    const empty_s = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = empty_sid });
                    const sp_c = try self.f.emitCallArgs(&.{ sv, empty_s });
                    sv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_str_split"), .args_start = sp_c.start, .args_len = sp_c.len });
                    try self.array_elem_types.put(sv, .js_string_t);
                }
                const sety = self.array_elem_types.get(sv) orelse .i64_t;
                if (sety == .f64_t) has_float = true;
                if (sety == .js_string_t) has_str = true;
                if (sety == .aot_obj_t) has_obj = true;
                if (sety == .js_array_t) {
                    has_arr = true;
                    if (self.nested_array_elem_types.get(sv)) |ne| nested_ety = ne;
                }
                kinds.add(sety, sety == .f64_t or sety == .i64_t and (try self.typeOf(sp_expr)).element() == .number);
                try items.append(self.allocator, .{ .val = sv, .is_spread = true, .spread_ety = sety, .type = (try self.typeOf(sp_expr)).element() });
            } else {
                const raw_v = try self.lowerExpr(e);
                const elem_type = try self.typeOf(e);
                if (t.holdsMixed()) {
                    try items.append(self.allocator, .{ .val = raw_v, .is_spread = false, .type = elem_type });
                    continue;
                }
                const ev = try self.plainValue(e, raw_v, if (self.ctx.flow.?.float_arrays) .f64_t else .i64_t);
                kinds.add(if (self.isEmptyConst(ev)) .void_t else self.f.insts.items[ev].ty, self.isNumberValue(ev));
                const et = self.f.insts.items[ev].ty;
                if (!self.regex_ids.contains(ev)) all_regex = false;
                if (et == .f64_t) has_float = true;
                if (et == .js_string_t) has_str = true;
                if (et == .aot_obj_t) {
                    has_obj = true;
                    if (self.val_shapes.get(ev)) |esid| {
                        if (common_obj_sid) |prev| {
                            if (prev != esid) obj_sid_conflict = true;
                        } else {
                            common_obj_sid = esid;
                        }
                    } else {
                        obj_sid_conflict = true;
                    }
                }
                if (et == .js_array_t) {
                    const held = self.array_elem_types.get(ev) orelse .i64_t;
                    // Without a common type, read the elements as plain bits.
                    nested_ety = if (has_arr and held != nested_ety) .i64_t else held;
                    has_arr = true;
                }
                try items.append(self.allocator, .{ .val = ev, .is_spread = false, .type = elem_type });
            }
        }
        const arr = try self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .alloc_packed_array,
            .ty = .js_array_t,
            .imm_i64 = @intCast(@max(elems.len, 8)),
        });
        if (all_regex and !t.holdsMixed()) {
            try self.array_elem_types.put(arr, .raw_ptr_t);
            try self.regex_array_vals.put(arr, {});
            for (items.items) |it| {
                const rx_id = self.regex_ids.get(it.val).?;
                const rx = &self.const_pool.regexes.items[rx_id];
                var flags_bits: i64 = 0;
                if (rx.flags.ignore_case) flags_bits |= 1;
                if (rx.flags.multiline) flags_bits |= 2;
                if (rx.flags.dot_all) flags_bits |= 4;
                const anchored_zero: i64 = if (rx.anchored_start and !rx.flags.multiline) 1 else 0;
                const g_flag: i64 = if (rx.flags.global) 1 else 0;
                const fb_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = flags_bits });
                const anc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = anchored_zero });
                const g_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = g_flag });
                const sp_rx = try self.f.emitCallArgs(&.{ it.val, fb_v, anc_v, g_v });
                const rx_obj = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .call_static,
                    .ty = .raw_ptr_t,
                    .symbol = try self.f.internSymbol("__home_rt_regex_new"),
                    .args_start = sp_rx.start,
                    .args_len = sp_rx.len,
                });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = rx_obj });
            }
            return arr;
        }
        const holds_f64 = has_float or (self.ctx.flow.?.float_arrays and t.element() == .number);
        const is_mixed = t.holdsMixed() or (t.element() == .unknown and kinds.mix());
        const ety: ir.ValType = if (is_mixed) .nanbox_t else if (has_arr) .js_array_t else if (has_obj) .aot_obj_t else if (has_str) .js_string_t else if (holds_f64) .f64_t else .i64_t;
        try self.array_elem_types.put(arr, ety);
        if (has_obj and !obj_sid_conflict and !is_mixed) {
            if (common_obj_sid) |csid| try self.array_elem_shapes.put(arr, csid);
        }
        if (has_arr and !is_mixed) try self.nested_array_elem_types.put(arr, nested_ety);
        for (items.items) |it| {
            if (it.is_spread) {
                // Inline copy loop for `...spread_arr` into `arr`!
                const slen = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = it.val });
                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                const si_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = si_slot, .b = z0 });
                const s_body = try self.f.addBlock();
                const s_done = try self.f.addBlock();
                const s_guard = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = slen });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = s_guard, .target_block = s_body, .else_block = s_done });

                self.cur_block = s_body;
                const si = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = si_slot });
                var sev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = it.spread_ety, .a = it.val, .b = si });
                if (ety == .f64_t and it.spread_ety == .i64_t) {
                    sev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = sev });
                }
                if (is_mixed) sev = if (it.spread_ety == .nanbox_t) sev else try self.boxElement(sev, it.type);
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = sev });
                const k1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                const si_next = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = si, .b = k1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = si_slot, .b = si_next });
                const s_more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = si_next, .b = slen });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = s_more, .target_block = s_body, .else_block = s_done });
                self.cur_block = s_done;
            } else {
                var ev = it.val;
                if (is_mixed) {
                    ev = try self.boxElement(ev, it.type);
                } else if (ety == .f64_t and self.f.insts.items[ev].ty == .i64_t) {
                    ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = ev });
                }
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = ev });
            }
        }
        return arr;
    }

    fn lowerExprValue(self: *FnBuilder, id: NodeId) anyerror!ir.ValueId {
        if (id == hir_mod.none_node_id) {
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
        }
        switch (self.hir.kindOf(id)) {
            .as_expr, .satisfies_expr, .type_assertion, .non_null_expr => {
                const ae = hir_mod.asExpressionOf(self.hir, id);
                if (self.hir.kindOf(id) != .non_null_expr) {
                    if (try self.tryLowerTypedJsonParse(ae.expr, ae.type_node)) |jv| return jv;
                }
                return self.lowerExpr(ae.expr);
            },
            .literal_number => {
                const fv = hir_mod.literalNumberOf(self.hir, id);
                // Preserve IEEE-754 negative zero (`-0.0`) as f64_t!
                if (@floor(fv) == fv and !std.math.signbit(fv) and @abs(fv) < 9007199254740991.0) {
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intFromFloat(fv) });
                }
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = fv });
            },
            .literal_bigint => {
                const digits = self.sint.get(hir_mod.literalBigIntOf(self.hir, id).digits);
                const iv = parseBigIntI64(digits) orelse 0;
                const v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = iv });
                try self.bigint_vals.put(v, {});
                return v;
            },
            .literal_bool => {
                const bv = hir_mod.literalBoolOf(self.hir, id);
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (bv) 1 else 0 });
            },
            .literal_string => {
                const raw_s = self.sint.get(hir_mod.literalStringOf(self.hir, id).value);
                const cooked = try cookStringLiteral(self.allocator, raw_s);
                defer cooked.deinit(self.allocator);
                _ = try self.const_pool.internString(cooked.text);
                const sid = try self.ctx.module_ir.addString(cooked.text);
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
            },
            .literal_regex => {
                const sp = self.hir.spanOf(id);
                if (sp.end <= self.mod.source.len and sp.end > sp.start + 1 and self.mod.source[sp.start] == '/') {
                    const raw = self.mod.source[sp.start..sp.end];
                    if (std.mem.lastIndexOfScalar(u8, raw, '/')) |close_idx| {
                        if (close_idx > 0) {
                            const pattern = raw[1..close_idx];
                            const flags = raw[close_idx + 1 ..];
                            const rx_id = try self.const_pool.compileRegex(pattern, flags);
                            const bc = self.const_pool.regexes.items[rx_id].bytecode;
                            const bc_sid = try self.ctx.module_ir.addString(bc);
                            const v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = bc_sid });
                            try self.regex_ids.put(v, rx_id);
                            return v;
                        }
                    }
                }
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
            },
            .template_literal => {
                const texts = hir_mod.templateLiteralTexts(self.hir, id);
                const exprs = hir_mod.templateLiteralExprs(self.hir, id);
                if (exprs.len == 0 and texts.len > 0) {
                    return self.lowerExpr(texts[0]);
                }
                var acc: ?ir.ValueId = null;
                for (texts, 0..) |t_node, ti| {
                    const t_str = if (self.hir.kindOf(t_node) == .literal_string)
                        self.sint.get(hir_mod.literalStringOf(self.hir, t_node).value)
                    else
                        "";
                    if (t_str.len > 0) {
                        const tv = try self.lowerExpr(t_node);
                        acc = if (acc) |prev|
                            try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = prev, .b = tv })
                        else
                            tv;
                    }
                    if (ti < exprs.len) {
                        const ev = try self.concatOperand(try self.lowerExpr(exprs[ti]));
                        if (acc) |prev| {
                            acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = prev, .b = ev });
                        } else if (self.f.insts.items[ev].ty == .js_string_t) {
                            acc = ev;
                        } else {
                            // Leading non-string interpolation `` `${x}` `` -> concat with empty string ""
                            const empty_sid = try self.ctx.module_ir.addString("");
                            const empty_s = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = empty_sid });
                            acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = empty_s, .b = ev });
                        }
                    }
                }
                if (acc) |res| return res;
                const empty_sid = try self.ctx.module_ir.addString("");
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = empty_sid });
            },
            .arrow_fn, .fn_expr => {
                const clo_res = try self.lowerClosureFunction(id, "anon");
                return clo_res.closure_val;
            },
            .literal_null => return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_null, .ty = .nanbox_t }),
            .this_expr => {
                if (self.env.get("this")) |v| return v;
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
            },
            .identifier => {
                const name = identText(self.hir, self.sint, id) orelse return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                if (self.boxed_cells.get(name)) |cell| {
                    const cty = self.boxed_cell_types.get(name) orelse .i64_t;
                    const ld = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_field, .ty = cty, .a = cell, .slot_index = 0 });
                    if (self.local_shapes.get(name)) |sid| try self.val_shapes.put(ld, sid);
                    try self.copyNotes(cell, ld);
                    return ld;
                }
                if (self.mutable_locals.get(name)) |slot| {
                    const ty = self.f.insts.items[slot].ty;
                    const ld = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = ty, .a = slot });
                    if (self.local_shapes.get(name)) |sid| try self.val_shapes.put(ld, sid);
                    try self.copyNotes(slot, ld);
                    return ld;
                }
                if (self.env.get(name)) |v| return v;
                if (self.ctx.module_globals.get(name)) |ginfo| {
                    return self.emitGlobalLoad(ginfo);
                }
                // Built-in global numeric/primitive constants
                if (std.mem.eql(u8, name, "NaN")) {
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.nan(f64) });
                }
                if (std.mem.eql(u8, name, "Infinity")) {
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.inf(f64) });
                }
                if (std.mem.eql(u8, name, "undefined")) {
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                }
                // First-class top-level function value passed as callback!
                if (self.ctx.fn_return_types.contains(name)) {
                    return self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .alloc_closure,
                        .ty = .js_closure_t,
                        .symbol = try self.f.internSymbol(try self.ctx.callbackSymbol(name, false)),
                    });
                }
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
            },
            .array_literal => {
                const al = hir_mod.arrayLiteralOf(self.hir, id);
                return self.lowerArrayElements(self.hir.childSlice(al.elements_start, al.elements_len), try self.typeOf(id));
            },
            .element_access => {
                const ep = hir_mod.elementOf(self.hir, id);
                // `process.env[key]` -> `__home_rt_process_env_get(key)`
                if (self.hir.kindOf(ep.object) == .member_access) {
                    const omp = hir_mod.memberOf(self.hir, ep.object);
                    if (std.mem.eql(u8, self.sint.get(omp.name), "env")) {
                        if (objBindingName(self.hir, self.sint, omp.object)) |oname| {
                            if (std.mem.eql(u8, oname, "process")) {
                                const kv = try self.lowerExpr(ep.index);
                                const sp = try self.f.emitCallArgs(&.{kv});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_process_env_get"), .args_start = sp.start, .args_len = sp.len });
                            }
                        }
                    }
                }
                const arr = try self.lowerObject(ep.object);
                const arr_ty = self.f.insts.items[arr].ty;
                if (ep.optional) {
                    if (self.f.insts.items[arr].op == .const_null or self.f.insts.items[arr].op == .const_undef) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                    }
                    if (arr_ty == .nanbox_t) {
                        const sp_n = try self.f.emitCallArgs(&.{arr});
                        const is_nullish = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = .bool_t,
                            .symbol = try self.f.internSymbol("__home_rt_is_nullish_nanbox"),
                            .args_start = sp_n.start,
                            .args_len = sp_n.len,
                        });
                        const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .nanbox_t, .imm_i64 = 1 });
                        const undef_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = undef_v });
                        const access_bb = try self.f.addBlock();
                        const merge_bb = try self.f.addBlock();
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = is_nullish, .target_block = merge_bb, .else_block = access_bb });
                        self.cur_block = access_bb;
                        const idx_v = try self.lowerExpr(ep.index);
                        const elem_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = .nanbox_t, .a = arr, .b = idx_v });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = elem_v });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                        self.cur_block = merge_bb;
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .nanbox_t, .a = res_slot });
                    }
                }
                const idx = try self.lowerExpr(ep.index);
                if (arr_ty == .js_string_t) {
                    const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                    const end_idx = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = idx, .b = c1 });
                    return self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .str_substring,
                        .ty = .js_string_t,
                        .a = arr,
                        .b = idx,
                        .c = end_idx,
                    });
                }
                var ety = self.array_elem_types.get(arr) orelse if (arr_ty == .nanbox_t) ir.ValType.nanbox_t else ir.ValType.i64_t;
                if (self.pair_val_types.get(arr)) |pvty| {
                    if (self.f.insts.items[idx].op == .const_i64) {
                        ety = if (self.f.insts.items[idx].imm_i64 == 0) .js_string_t else pvty;
                    }
                }
                const arr_ptr = if (arr_ty == .nanbox_t) try self.unboxPtr(arr, .js_array_t) else arr;
                if (self.holdsBoxedElements(arr)) try self.array_elem_types.put(arr_ptr, .nanbox_t);
                const elem_v = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .get_packed_elem,
                    .ty = ety,
                    .a = arr_ptr,
                    .b = idx,
                });
                if (ety == .js_array_t) {
                    if (self.nested_array_elem_types.get(arr)) |nety| {
                        try self.array_elem_types.put(elem_v, nety);
                    }
                    if (self.entry_pair_val_types.get(arr)) |pvty| {
                        try self.pair_val_types.put(elem_v, pvty);
                    }
                } else if (ety == .aot_obj_t) {
                    if (self.array_elem_shapes.get(arr)) |esid| {
                        try self.val_shapes.put(elem_v, esid);
                    }
                }
                if (self.regex_array_vals.contains(arr)) {
                    try self.dyn_regex_vals.put(elem_v, {});
                }
                return if (self.holdsBoxedElements(arr_ptr)) self.unboxRead(elem_v, try self.typeOf(id)) else elem_v;
            },
            .object_literal => {
                const ol = hir_mod.objectLiteralOf(self.hir, id);
                const props = self.hir.childSlice(ol.props_start, ol.props_len);

                const PropEntry = struct {
                    name: []const u8,
                    owned_name: bool = false,
                    val: ir.ValueId,
                    kind: aot_rt.compiled_shape.FieldKind,
                    nested_shape: ?sema_mod.ShapeId = null,
                    nested_arr_ety: ?ir.ValType = null,
                    elements: ?ElementKind = null,
                };
                var entries: std.ArrayListUnmanaged(PropEntry) = .empty;
                defer {
                    for (entries.items) |e| {
                        if (e.owned_name) self.allocator.free(e.name);
                    }
                    entries.deinit(self.allocator);
                }

                for (props) |pid| {
                    const pk = self.hir.kindOf(pid);
                    if (pk == .spread) {
                        const sp_expr = hir_mod.spreadOf(self.hir, pid).expression;
                        const src_v = try self.lowerExpr(sp_expr);
                        if (self.shapeOfValue(sp_expr, src_v)) |src_sid| {
                            if (self.ctx.getShape(src_sid)) |src_shape| {
                                for (src_shape.fields.items) |sf| {
                                    const fty = fieldKindToValType(sf.kind);
                                    const fv = try self.f.emit(self.cur_block, .{
                                        .id = 0,
                                        .op = .load_field,
                                        .ty = fty,
                                        .a = src_v,
                                        .shape_id = src_sid,
                                        .slot_index = sf.slot_index,
                                    });
                                    const nsh = self.ctx.field_shapes.get(LowerContext.fieldMetaKey(src_sid, sf.slot_index));
                                    const nae = self.ctx.field_arr_types.get(LowerContext.fieldMetaKey(src_sid, sf.slot_index));
                                    const elements = if (sf.kind == .js_array) try self.ctx.fieldElements(src_sid, sf.name, sf.slot_index) else null;
                                    var updated = false;
                                    for (entries.items) |*ex| {
                                        if (std.mem.eql(u8, ex.name, sf.name)) {
                                            ex.val = fv;
                                            ex.kind = sf.kind;
                                            ex.nested_shape = nsh;
                                            ex.nested_arr_ety = nae;
                                            ex.elements = elements;
                                            updated = true;
                                            break;
                                        }
                                    }
                                    if (!updated) {
                                        try entries.append(self.allocator, .{
                                            .name = sf.name,
                                            .val = fv,
                                            .kind = sf.kind,
                                            .nested_shape = nsh,
                                            .nested_arr_ety = nae,
                                            .elements = elements,
                                        });
                                    }
                                }
                            }
                        }
                        continue;
                    }
                    if (pk != .object_property) continue;
                    const op = hir_mod.objectPropertyOf(self.hir, pid);
                    var pname: ?[]const u8 = null;
                    var owned_name = false;
                    if (op.key != hir_mod.none_node_id) {
                        if (op.is_computed) {
                            if (try self.tryResolveStaticKeyName(op.key)) |ck| {
                                pname = ck.text;
                                owned_name = ck.owned;
                            }
                        } else if (self.hir.kindOf(op.key) == .identifier) {
                            pname = self.sint.get(hir_mod.identifierOf(self.hir, op.key).name);
                        } else if (self.hir.kindOf(op.key) == .literal_string) {
                            const raw_k = self.sint.get(hir_mod.literalStringOf(self.hir, op.key).value);
                            const ck = try cookStringLiteral(self.allocator, raw_k);
                            pname = ck.text;
                            owned_name = ck.owned;
                        } else if (self.hir.kindOf(op.key) == .literal_number) {
                            const num = hir_mod.literalNumberOf(self.hir, op.key);
                            if (@floor(num) == num and num >= -9007199254740992.0 and num <= 9007199254740992.0) {
                                pname = try std.fmt.allocPrint(self.allocator, "{d}", .{@as(i64, @intFromFloat(num))});
                            } else {
                                pname = try std.fmt.allocPrint(self.allocator, "{d}", .{num});
                            }
                            owned_name = true;
                        }
                    }
                    var pv = try self.lowerExpr(op.value);
                    if (pname != null and self.f.insts.items[pv].op == .const_null and self.null_as_aot_obj_keys.contains(pname.?)) {
                        pv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .aot_obj_t, .imm_i64 = 0 });
                    }
                    if (pname != null and self.f.insts.items[pv].ty == .i64_t and self.ctx.flow.?.names.contains(pname.?) and
                        try self.typeOf(op.value) == .number) pv = try self.toF64(pv);
                    const pty = self.f.insts.items[pv].ty;
                    const fkind = valTypeToFieldKind(pty);
                    const nsh = self.shapeOfValue(op.value, pv);
                    const nae = self.array_elem_types.get(pv);
                    const elements = if (pty == .js_array_t) self.elementKind(pv) else null;
                    if (pname) |kn| {
                        var updated = false;
                        for (entries.items) |*ex| {
                            if (std.mem.eql(u8, ex.name, kn)) {
                                ex.val = pv;
                                ex.kind = fkind;
                                ex.nested_shape = nsh;
                                ex.nested_arr_ety = nae;
                                ex.elements = elements;
                                if (owned_name) self.allocator.free(kn);
                                updated = true;
                                break;
                            }
                        }
                        if (!updated) {
                            try entries.append(self.allocator, .{
                                .name = kn,
                                .owned_name = owned_name,
                                .val = pv,
                                .kind = fkind,
                                .nested_shape = nsh,
                                .nested_arr_ety = nae,
                                .elements = elements,
                            });
                        }
                    } else if (owned_name) {
                        self.allocator.free(pname.?);
                    }
                }

                // Reuse an existing sealed dyn_shape when field names, kinds, and compatible nested metadata match!
                var matched_sid: ?sema_mod.ShapeId = null;
                for (self.ctx.dyn_shapes.items) |*ds| {
                    if (ds.fields.items.len != entries.items.len) continue;
                    var same = true;
                    for (ds.fields.items, entries.items, 0..) |df, e, slot_i| {
                        if (df.kind != e.kind or !std.mem.eql(u8, df.name, e.name)) {
                            same = false;
                            break;
                        }
                        const fk = LowerContext.fieldMetaKey(ds.id, @intCast(slot_i));
                        const ex_sh = self.ctx.field_shapes.get(fk);
                        const ex_ae = self.ctx.field_arr_types.get(fk);
                        const ex_elements = self.ctx.field_elements.get(fk);
                        if ((ex_sh != null and e.nested_shape != null and ex_sh.? != e.nested_shape.?) or
                            (ex_ae != null and e.nested_arr_ety != null and ex_ae.? != e.nested_arr_ety.?) or
                            (ex_elements != null and e.elements != null and ex_elements.? != e.elements.?))
                        {
                            same = false;
                            break;
                        }
                    }
                    if (same) {
                        matched_sid = ds.id;
                        for (entries.items, 0..) |e, slot_i| {
                            const fk = LowerContext.fieldMetaKey(ds.id, @intCast(slot_i));
                            if (e.nested_shape) |nsid| {
                                if (!self.ctx.field_shapes.contains(fk)) try self.ctx.field_shapes.put(fk, nsid);
                            }
                            if (e.nested_arr_ety) |naet| {
                                if (!self.ctx.field_arr_types.contains(fk)) try self.ctx.field_arr_types.put(fk, naet);
                            }
                            if (e.elements) |kind| try self.ctx.field_elements.put(fk, kind);
                        }
                        break;
                    }
                }

                const sid: sema_mod.ShapeId = if (matched_sid) |existing_sid| existing_sid else blk_new_shape: {
                    const new_sid: sema_mod.ShapeId = @intCast(self.sema.shapes.items.len + self.ctx.dyn_shapes.items.len + 1);
                    var shape = sema_mod.InferredShape{
                        .id = new_sid,
                        .name = try std.fmt.allocPrint(self.allocator, "__dynobj_{d}", .{new_sid}),
                        .module_id = self.mod.id,
                        .is_class = false,
                        .is_sealed = true,
                    };
                    errdefer shape.deinit(self.allocator);
                    for (entries.items, 0..) |e, slot_i| {
                        const fdup = try self.allocator.dupe(u8, e.name);
                        errdefer self.allocator.free(fdup);
                        try shape.fields.append(self.allocator, .{
                            .name = fdup,
                            .kind = e.kind,
                            .slot_index = @intCast(slot_i),
                        });
                        if (e.nested_shape) |nsid| {
                            try self.ctx.field_shapes.put(LowerContext.fieldMetaKey(new_sid, @intCast(slot_i)), nsid);
                        }
                        if (e.nested_arr_ety) |naet| {
                            try self.ctx.field_arr_types.put(LowerContext.fieldMetaKey(new_sid, @intCast(slot_i)), naet);
                        }
                        if (e.elements) |kind| try self.ctx.field_elements.put(LowerContext.fieldMetaKey(new_sid, @intCast(slot_i)), kind);
                    }
                    try self.ctx.dyn_shapes.append(self.allocator, shape);
                    break :blk_new_shape new_sid;
                };

                const slot_count: i64 = @intCast(@max(entries.items.len, 1));
                const obj = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .alloc_aot_obj,
                    .ty = .aot_obj_t,
                    .shape_id = sid,
                    .imm_i64 = slot_count,
                });
                try self.val_shapes.put(obj, sid);
                for (entries.items, 0..) |e, slot_i| {
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .store_field,
                        .ty = .void_t,
                        .a = obj,
                        .b = e.val,
                        .shape_id = sid,
                        .slot_index = @intCast(slot_i),
                    });
                }
                return obj;
            },
            .conditional => {
                const cp = hir_mod.conditionalOf(self.hir, id);
                const cond = try self.toBranchCond(try self.lowerExpr(cp.cond));
                // Fast branchless `select` (`csel`/`cmov`) when both arms are pure side-effect-free atoms!
                const t_kind = self.hir.kindOf(cp.then_branch);
                const e_kind = self.hir.kindOf(cp.else_branch);
                const both_simple = (t_kind == .literal_number or t_kind == .literal_bool or t_kind == .identifier) and
                    (e_kind == .literal_number or e_kind == .literal_bool or e_kind == .identifier);
                if (both_simple) {
                    var tv = try self.lowerExpr(cp.then_branch);
                    var ev = try self.lowerExpr(cp.else_branch);
                    if (try self.unifyBoxed(tv, ev)) |both| {
                        tv = both[0];
                        ev = both[1];
                    }
                    const is_fp = (self.f.insts.items[tv].ty == .f64_t or self.f.insts.items[ev].ty == .f64_t);
                    if (is_fp) {
                        if (self.f.insts.items[tv].ty != .f64_t) tv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = tv });
                        if (self.f.insts.items[ev].ty != .f64_t) ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = ev });
                    }
                    return self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .select,
                        .ty = if (is_fp) .f64_t else self.f.insts.items[tv].ty,
                        .a = cond,
                        .b = tv,
                        .c = ev,
                    });
                }
                // General short-circuit diamond (with mixed i64/f64 promotion!)
                const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                const then_bb = try self.f.addBlock();
                const else_bb = try self.f.addBlock();
                const merge_bb = try self.f.addBlock();
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = cond, .target_block = then_bb, .else_block = else_bb });

                self.cur_block = then_bb;
                var tv = try self.lowerExpr(cp.then_branch);
                const then_end_bb = self.cur_block;
                self.cur_block = else_bb;
                var ev = try self.lowerExpr(cp.else_branch);
                const else_end_bb = self.cur_block;

                // Both branches store the same type, which is only known now.
                const t_ty = self.f.insts.items[tv].ty;
                const e_ty = self.f.insts.items[ev].ty;
                const res_ty: ir.ValType = if (self.mixesBoxed(tv, ev)) .nanbox_t else if ((t_ty == .f64_t and e_ty == .i64_t) or (e_ty == .f64_t and t_ty == .i64_t)) .f64_t else t_ty;
                self.f.insts.items[res_slot].ty = res_ty;
                for ([_]*ir.ValueId{ &tv, &ev }, [_]ir.BlockId{ then_end_bb, else_end_bb }) |v, bb| {
                    self.cur_block = bb;
                    if (res_ty == .nanbox_t) v.* = try self.boxMixed(v.*) else if (res_ty == .f64_t) v.* = try emitNumberAs(self.f, bb, v.*, .f64_t);
                    _ = try self.f.emit(bb, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = v.* });
                    _ = try self.f.emit(bb, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                }

                self.cur_block = merge_bb;
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = self.f.insts.items[res_slot].ty, .a = res_slot });
            },
            .logical_op => {
                const lp = hir_mod.logicalOf(self.hir, id);
                const lhs = try self.lowerExpr(lp.lhs);
                const lty = self.f.insts.items[lhs].ty;
                // True JS nullish coalescing (`??`): unboxed primitives/objects/strings/arrays are NEVER null/undefined,
                // static `const_null` / `const_undef` always evaluate to `rhs`, and dynamic `.nanbox_t` values
                // check `tag == .null || tag == .undefined` via `__home_rt_is_nullish_nanbox` (preserving `0`, `""`, `false`)!
                if (lp.op == .nullish) {
                    if (lty != .nanbox_t and !self.mayBeMissing(lhs)) return lhs;
                    if (self.f.insts.items[lhs].op == .const_null or self.f.insts.items[lhs].op == .const_undef) {
                        return self.lowerExpr(lp.rhs);
                    }
                }
                if (lp.op == .@"or" and (self.f.insts.items[lhs].op == .const_null or self.f.insts.items[lhs].op == .const_undef)) {
                    return self.lowerExpr(lp.rhs);
                }
                const lhs_cond = if (lp.op == .nullish and lty != .nanbox_t) try self.isPresent(lhs) else if (lp.op == .nullish) blk_nc: {
                    const sp_n = try self.f.emitCallArgs(&.{lhs});
                    const is_nullish = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .bool_t,
                        .symbol = try self.f.internSymbol("__home_rt_is_nullish_nanbox"),
                        .args_start = sp_n.start,
                        .args_len = sp_n.len,
                    });
                    const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                    break :blk_nc try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = is_nullish, .b = z });
                } else try self.toBranchCond(lhs);
                const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = lty, .imm_i64 = 1 });
                const lhs_store = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = lhs });
                const lhs_bb = self.cur_block;
                const rhs_bb = try self.f.addBlock();
                const merge_bb = try self.f.addBlock();
                switch (lp.op) {
                    .@"and" => {
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = lhs_cond, .target_block = rhs_bb, .else_block = merge_bb });
                    },
                    .@"or", .nullish => {
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = lhs_cond, .target_block = merge_bb, .else_block = rhs_bb });
                    },
                }
                self.cur_block = rhs_bb;
                var rhs = try self.lowerExpr(lp.rhs);
                const rty = self.f.insts.items[rhs].ty;
                if (lty == .nanbox_t and rty != .nanbox_t) {
                    rhs = try self.boxMixed(rhs);
                } else if (rty == .nanbox_t and lty != .nanbox_t) {
                    const box_op: ?ir.Opcode = switch (lty) {
                        .i64_t => .box_i64,
                        .f64_t => .box_f64,
                        .bool_t => .box_bool,
                        else => null,
                    };
                    if (box_op) |bop| {
                        const box_id: ir.ValueId = @intCast(self.f.insts.items.len);
                        try self.f.insts.append(self.f.allocator, .{ .id = box_id, .op = bop, .ty = .nanbox_t, .a = lhs });
                        const b_insts = &self.f.blocks.items[lhs_bb].insts;
                        const ins_pos = if (b_insts.items.len >= 2) b_insts.items.len - 2 else 0;
                        try b_insts.insert(self.f.allocator, ins_pos, box_id);
                        self.f.insts.items[lhs_store].b = box_id;
                    }
                    self.f.insts.items[res_slot].ty = .nanbox_t;
                } else if (lty == .f64_t and rty == .i64_t) {
                    rhs = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = rhs });
                } else if (rty == .f64_t and (lty == .i64_t or lty == .bool_t)) {
                    const conv_id: ir.ValueId = @intCast(self.f.insts.items.len);
                    try self.f.insts.append(self.f.allocator, .{ .id = conv_id, .op = .i64_to_f64, .ty = .f64_t, .a = lhs });
                    const b_insts = &self.f.blocks.items[lhs_bb].insts;
                    const ins_pos = if (b_insts.items.len >= 2) b_insts.items.len - 2 else 0;
                    try b_insts.insert(self.f.allocator, ins_pos, conv_id);
                    self.f.insts.items[lhs_store].b = conv_id;
                    self.f.insts.items[res_slot].ty = .f64_t;
                }
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = rhs });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                self.cur_block = merge_bb;
                const result = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = self.f.insts.items[res_slot].ty, .a = res_slot });
                // `s ?? "none"` is a string even though `s` may be empty.
                const t = try self.typeOf(id);
                return if (t == .string or t == .array or t == .typed) self.unboxAs(result, t) else result;
            },
            .update_op => {
                const up = self.hir.update_payloads.items[self.hir.payloads.items[id]];
                const target = try self.evalTargetOnce(up.operand);
                const old_val = try self.readEvaluatedTarget(target, up.operand);
                const is_fp = self.f.insts.items[old_val].ty == .f64_t;
                const one = if (is_fp)
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 1.0 })
                else
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                const is_inc = (up.op == .pre_inc or up.op == .post_inc);
                const op: ir.Opcode = if (is_fp)
                    (if (is_inc) .add_f64 else .sub_f64)
                else
                    (if (is_inc) .add_i64 else .sub_i64);
                const new_val = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = op,
                    .ty = if (is_fp) .f64_t else .i64_t,
                    .a = old_val,
                    .b = one,
                });
                try self.storeEvaluatedTarget(target, new_val);
                return if (up.op == .post_inc or up.op == .post_dec) old_val else new_val;
            },
            .await_expr => {
                const op_node = hir_mod.awaitExprOf(self.hir, id).expr;
                const awaited = try self.lowerExpr(op_node);
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .coro_suspend, .ty = .nanbox_t, .a = awaited });
            },
            .yield_expr => {
                const op_node = hir_mod.yieldExprOf(self.hir, id).expr;
                const yielded = try self.lowerExpr(op_node);
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .coro_suspend, .ty = .nanbox_t, .a = yielded, .imm_i64 = 1 });
            },
            .unary_op => {
                const up = hir_mod.unaryOf(self.hir, id);
                // Handle `delete obj.prop` / `delete obj[key]` before lowering `up.operand` as a value read!
                if (up.op == .delete) {
                    const okind = self.hir.kindOf(up.operand);
                    if (okind == .member_access) {
                        const mp = hir_mod.memberOf(self.hir, up.operand);
                        const obj_v = try self.lowerObject(mp.object);
                        const fname = self.sint.get(mp.name);
                        const ksid = try self.ctx.module_ir.addString(fname);
                        const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = ksid });
                        const sp = try self.f.emitCallArgs(&.{ obj_v, kv });
                        return self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = .bool_t,
                            .symbol = try self.f.internSymbol("__home_rt_delete_prop_str"),
                            .args_start = sp.start,
                            .args_len = sp.len,
                        });
                    }
                    if (okind == .element_access) {
                        const ep = hir_mod.elementOf(self.hir, up.operand);
                        const obj_v = try self.lowerObject(ep.object);
                        const key_v = try self.lowerExpr(ep.index);
                        if (self.f.insts.items[key_v].ty == .js_string_t) {
                            const sp = try self.f.emitCallArgs(&.{ obj_v, key_v });
                            return self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_static,
                                .ty = .bool_t,
                                .symbol = try self.f.internSymbol("__home_rt_delete_prop_str"),
                                .args_start = sp.start,
                                .args_len = sp.len,
                            });
                        }
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
                    }
                    _ = try self.lowerExpr(up.operand);
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
                }
                const inner = try self.lowerExpr(up.operand);
                const inner_ty = self.f.insts.items[inner].ty;
                return switch (up.op) {
                    .neg => blk: {
                        // Preserve IEEE-754 negative zero (`-0.0`) so `Object.is(0, -0)` is false!
                        if (self.hir.kindOf(up.operand) == .literal_number and hir_mod.literalNumberOf(self.hir, up.operand) == 0.0) {
                            break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = -0.0 });
                        }
                        const res = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = if (inner_ty == .f64_t) .neg_f64 else .neg_i64,
                            .ty = if (inner_ty == .f64_t) .f64_t else .i64_t,
                            .a = inner,
                        });
                        if (self.bigint_vals.contains(inner)) try self.bigint_vals.put(res, {});
                        break :blk res;
                    },
                    .not => blk: {
                        const cond_v = try self.toBranchCond(inner);
                        const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = cond_v, .b = z });
                    },
                    .bit_not => blk: {
                        if (self.bigint_vals.contains(inner)) {
                            const not_bi = try self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = inner });
                            try self.bigint_vals.put(not_bi, {});
                            break :blk not_bi;
                        }
                        var int_v = inner;
                        if (inner_ty == .f64_t) {
                            int_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = inner });
                        }
                        const not_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = int_v });
                        break :blk try self.emitToInt32(not_v);
                    },
                    .plus => blk: {
                        if (inner_ty == .js_string_t) {
                            break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .str_to_f64, .ty = .f64_t, .a = inner });
                        }
                        if (inner_ty == .bool_t) {
                            const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = inner, .b = z });
                        }
                        break :blk inner;
                    },
                    .typeof => blk: {
                        if (self.hir.kindOf(up.operand) == .literal_null) {
                            const sid = try self.ctx.module_ir.addString("object");
                            break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                        }
                        const static_str: ?[]const u8 = if (self.bigint_vals.contains(inner))
                            "bigint"
                        else if (self.regex_ids.contains(inner))
                            "object"
                        else switch (inner_ty) {
                            .i32_t, .i64_t, .f64_t => "number",
                            .bool_t => "boolean",
                            .js_string_t => "string",
                            .aot_obj_t, .js_array_t, .raw_ptr_t => "object",
                            .js_closure_t => "function",
                            else => null,
                        };
                        if (static_str) |ts| {
                            const sid = try self.ctx.module_ir.addString(ts);
                            break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                        }
                        break :blk self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .typeof_val,
                            .ty = .js_string_t,
                            .a = inner,
                            .imm_i64 = 0,
                        });
                    },
                    .void_ => self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t }),
                    else => inner,
                };
            },
            .binary_op => {
                const bp = hir_mod.binopOf(self.hir, id);
                if (bp.op == .instanceof) {
                    const lhs = try self.lowerExpr(bp.lhs);
                    const lty = self.f.insts.items[lhs].ty;
                    if (identText(self.hir, self.sint, bp.rhs)) |rhs_name| {
                        if (std.mem.eql(u8, rhs_name, "Array")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (lty == .js_array_t) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "Map")) {
                            const ok = lty == .raw_ptr_t and self.map_val_types.contains(lhs) and !self.set_vals.contains(lhs);
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (ok) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "Set")) {
                            const ok = lty == .raw_ptr_t and self.set_vals.contains(lhs);
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (ok) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "RegExp")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (self.regex_ids.contains(lhs)) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "Date")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (self.date_vals.contains(lhs)) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "TextEncoder")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (self.text_encoder_vals.contains(lhs)) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "TextDecoder")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (self.text_decoder_vals.contains(lhs)) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "URL")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (self.url_vals.contains(lhs)) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "URLSearchParams")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (self.usp_vals.contains(lhs)) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "ArrayBuffer")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (self.ab_vals.contains(lhs)) 1 else 0 });
                        }
                        if (std.mem.eql(u8, rhs_name, "DataView")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (self.dv_vals.contains(lhs)) 1 else 0 });
                        }
                        if (isBuiltinErrorName(rhs_name)) {
                            var ok = false;
                            if (self.shapeOfValue(bp.lhs, lhs)) |obj_sid| {
                                if (self.ctx.getShape(obj_sid)) |sh| {
                                    if (std.mem.eql(u8, rhs_name, "Error")) {
                                        ok = isBuiltinErrorName(sh.name);
                                    } else {
                                        ok = std.mem.eql(u8, sh.name, rhs_name);
                                    }
                                }
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (ok) 1 else 0 });
                        }
                        if (self.sema.class_to_shape.get(rhs_name)) |target_sid| {
                            if (self.shapeOfValue(bp.lhs, lhs)) |obj_sid| {
                                // Fast static fold when `obj_sid` already is (or inherits from) `target_sid`.
                                var static_match = false;
                                var cur_sid: ?sema_mod.ShapeId = obj_sid;
                                var depth: usize = 0;
                                while (cur_sid) |cs| : (depth += 1) {
                                    if (depth >= 32) break;
                                    if (cs == target_sid) {
                                        static_match = true;
                                        break;
                                    }
                                    cur_sid = if (self.ctx.getShape(cs)) |sh| sh.parent_shape else null;
                                }
                                if (static_match) {
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
                                }
                                // Polymorphic downcast check: if `obj_sid` has subclasses (e.g. `a: Animal` checked against `Dog`),
                                // read the runtime `shape_id` from `AotObjectHeader` and check `target_sid` + its subclasses!
                                if (obj_sid > 0 and obj_sid <= self.sema.shapes.items.len and self.sema.shapes.items[obj_sid - 1].has_subclasses) {
                                    const sp_sh = try self.f.emitCallArgs(&.{lhs});
                                    const rt_sid = try self.f.emit(self.cur_block, .{
                                        .id = 0,
                                        .op = .call_static,
                                        .ty = .i64_t,
                                        .symbol = try self.f.internSymbol("__home_rt_obj_get_shape_id"),
                                        .args_start = sp_sh.start,
                                        .args_len = sp_sh.len,
                                    });
                                    var acc_bool = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                                    for (self.sema.shapes.items) |*cand_sh| {
                                        if (!cand_sh.is_class) continue;
                                        var inherits_target = (cand_sh.id == target_sid);
                                        var walk = cand_sh.parent_shape;
                                        var wsteps: usize = 0;
                                        while (!inherits_target and walk != null and wsteps < 32) : (wsteps += 1) {
                                            if (walk.? == target_sid) {
                                                inherits_target = true;
                                                break;
                                            }
                                            walk = if (walk.? > 0 and walk.? <= self.sema.shapes.items.len) self.sema.shapes.items[walk.? - 1].parent_shape else null;
                                        }
                                        if (inherits_target) {
                                            const cid_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = cand_sh.id });
                                            const eq_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = rt_sid, .b = cid_v });
                                            acc_bool = try self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_or, .ty = .bool_t, .a = acc_bool, .b = eq_v });
                                        }
                                    }
                                    return acc_bool;
                                }
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                        }
                    }
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                }
                // Fast fusion: `(a / b) | 0` with non-zero constant integer divisor -> `div_i64`!
                if (bp.op == .bit_or and self.hir.kindOf(bp.rhs) == .literal_number and hir_mod.literalNumberOf(self.hir, bp.rhs) == 0.0 and self.hir.kindOf(bp.lhs) == .binary_op) {
                    const inner_bp = hir_mod.binopOf(self.hir, bp.lhs);
                    if (inner_bp.op == .div and self.hir.kindOf(inner_bp.rhs) == .literal_number) {
                        const dv = hir_mod.literalNumberOf(self.hir, inner_bp.rhs);
                        if (dv != 0.0 and dv != -1.0 and @floor(dv) == dv and @abs(dv) < 2147483647.0) {
                            const dl = try self.lowerExpr(inner_bp.lhs);
                            if (self.f.insts.items[dl].ty == .i64_t) {
                                const dr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intFromFloat(dv) });
                                const q = try self.f.emit(self.cur_block, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = dl, .b = dr });
                                return self.emitToInt32(q);
                            }
                        }
                    }
                }
                var lhs = try self.lowerExpr(bp.lhs);
                var rhs = try self.lowerExpr(bp.rhs);
                if (bp.op == .comma) return rhs;
                const lty = self.f.insts.items[lhs].ty;
                const rty = self.f.insts.items[rhs].ty;

                // Exact JS `===` / `!==` vs `==` / `!=` semantics!
                const lhs_bi = self.bigint_vals.contains(lhs);
                const rhs_bi = self.bigint_vals.contains(rhs);
                const is_bi = lhs_bi or rhs_bi;
                if (bp.op == .eq_strict or bp.op == .neq_strict) {
                    const l_is_num = (lty == .i64_t or lty == .i32_t or lty == .f64_t);
                    const r_is_num = (rty == .i64_t or rty == .i32_t or rty == .f64_t);
                    const mismatch_prim = (lhs_bi != rhs_bi) or
                        (lty == .bool_t and (r_is_num or rty == .js_string_t)) or
                        (rty == .bool_t and (l_is_num or lty == .js_string_t)) or
                        (lty == .js_string_t and r_is_num) or
                        (rty == .js_string_t and l_is_num);
                    if (mismatch_prim) {
                        return self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .const_bool,
                            .ty = .bool_t,
                            .imm_i64 = if (bp.op == .neq_strict) 1 else 0,
                        });
                    }
                }
                // A pointer compared with `null` or `undefined`.
                if ((bp.op == .eq_strict or bp.op == .neq_strict or bp.op == .eq or bp.op == .neq) and
                    ((self.mayBeMissing(lhs) and self.isEmptyConst(rhs)) or (self.mayBeMissing(rhs) and self.isEmptyConst(lhs))))
                {
                    const present = try self.isPresent(if (self.isEmptyConst(rhs)) lhs else rhs);
                    if (bp.op == .neq_strict or bp.op == .neq) return present;
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = present, .b = try self.constInt(0) });
                }
                if ((bp.op == .eq or bp.op == .neq) and lty == .nanbox_t and rty == .nanbox_t) {
                    const sp = try self.f.emitCallArgs(&.{ lhs, rhs });
                    const eq_v = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .bool_t,
                        .symbol = try self.f.internSymbol("__home_rt_loose_eq_nanbox"),
                        .args_start = sp.start,
                        .args_len = sp.len,
                    });
                    if (bp.op == .eq) return eq_v;
                    const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = eq_v, .b = z });
                }

                if (bp.op == .in) {
                    if (self.shapeOfValue(bp.rhs, rhs)) |rsid| {
                        if (self.hir.kindOf(bp.lhs) == .literal_string) {
                            const raw_k = self.sint.get(hir_mod.literalStringOf(self.hir, bp.lhs).value);
                            const ck = try cookStringLiteral(self.allocator, raw_k);
                            defer ck.deinit(self.allocator);
                            // Check inline fields across inheritance chain, plus class methods & getters/setters.
                            var cur_sid: ?sema_mod.ShapeId = rsid;
                            var depth: usize = 0;
                            while (cur_sid) |csid| : (depth += 1) {
                                if (depth >= 32) break;
                                const sh = self.ctx.getShape(csid) orelse break;
                                if (sh.findFieldSlot(ck.text) != null) {
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
                                }
                                cur_sid = sh.parent_shape;
                            }
                            if ((try self.resolveMethodSymbol(rsid, ck.text)) != null or
                                (try self.resolveAccessorSymbol(rsid, ck.text, false)) != null or
                                (try self.resolveAccessorSymbol(rsid, ck.text, true)) != null)
                            {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
                            }
                        }
                    }
                    if (rty == .js_array_t and (lty == .i64_t or lty == .i32_t)) {
                        const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        const alen = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = rhs });
                        const ge0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = lhs, .b = z0 });
                        const lt_len = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = lhs, .b = alen });
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_and, .ty = .bool_t, .a = ge0, .b = lt_len });
                    }
                    if (lty == .js_string_t) {
                        const sp = try self.f.emitCallArgs(&.{ rhs, lhs });
                        return self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = .bool_t,
                            .symbol = try self.f.internSymbol("__home_rt_has_prop_str"),
                            .args_start = sp.start,
                            .args_len = sp.len,
                        });
                    }
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                }
                if (bp.op == .add and (lty == .js_string_t or rty == .js_string_t or lty == .js_array_t or rty == .js_array_t)) {
                    const sl = try self.concatOperand(lhs);
                    const sr = try self.concatOperand(rhs);
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = sl, .b = sr });
                }
                const is_equality = bp.op == .eq_strict or bp.op == .neq_strict or bp.op == .eq or bp.op == .neq;
                if (is_equality and (lty == .nanbox_t or rty == .nanbox_t) and !self.isEmptyConst(lhs) and !self.isEmptyConst(rhs) and
                    (lty == rty or lty == .js_string_t or rty == .js_string_t or
                        (lty == .nanbox_t and (self.isBoxed(lhs) or try self.typeOf(bp.lhs) == .maybe)) or
                        (rty == .nanbox_t and (self.isBoxed(rhs) or try self.typeOf(bp.rhs) == .maybe))))
                {
                    const eq = try self.callRuntime("__home_rt_strict_eq_nanbox", .bool_t, &.{ try self.boxMixed(lhs), try self.boxMixed(rhs) });
                    if (bp.op == .eq or bp.op == .eq_strict) return eq;
                    const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = eq, .b = z });
                }
                const is_order = bp.op == .lt or bp.op == .le or bp.op == .gt or bp.op == .ge;
                if (is_order and (lty == .nanbox_t or rty == .nanbox_t)) {
                    if ((try self.typeOf(bp.lhs)).present() == .string and (try self.typeOf(bp.rhs)).present() == .string) {
                        lhs = try self.plainValue(bp.lhs, lhs, .f64_t);
                        rhs = try self.plainValue(bp.rhs, rhs, .f64_t);
                    }
                }
                if (self.f.insts.items[lhs].ty == .js_string_t and self.f.insts.items[rhs].ty == .js_string_t) {
                    if (bp.op == .eq or bp.op == .eq_strict) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = lhs, .b = rhs });
                    }
                    if (bp.op == .neq or bp.op == .neq_strict) {
                        const eq = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = lhs, .b = rhs });
                        const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = eq, .b = z });
                    }
                    if (bp.op == .lt or bp.op == .le or bp.op == .gt or bp.op == .ge) {
                        const sp = try self.f.emitCallArgs(&.{ lhs, rhs });
                        const cmp_r = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = .i64_t,
                            .symbol = try self.f.internSymbol("__home_rt_str_cmp"),
                            .args_start = sp.start,
                            .args_len = sp.len,
                        });
                        const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        const cmp_op: ir.Opcode = switch (bp.op) {
                            .lt => .cmp_lt,
                            .le => .cmp_le,
                            .gt => .cmp_gt,
                            .ge => .cmp_ge,
                            else => unreachable,
                        };
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = cmp_op, .ty = .bool_t, .a = cmp_r, .b = z });
                    }
                }
                // Exponentiation `a ** b` with fast inline paths for common small integer exponents & 0.5!
                if (bp.op == .pow) {
                    const rhs_inst = self.f.insts.items[rhs];
                    if (rhs_inst.op == .const_i64) {
                        if (rhs_inst.imm_i64 == 0) {
                            const pv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                            if (is_bi) try self.bigint_vals.put(pv, {});
                            return pv;
                        }
                        if (rhs_inst.imm_i64 == 1) return lhs;
                        if (rhs_inst.imm_i64 == 2) {
                            const pv = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = if (lty == .f64_t and !is_bi) .mul_f64 else .mul_i64,
                                .ty = if (lty == .f64_t and !is_bi) .f64_t else .i64_t,
                                .a = lhs,
                                .b = lhs,
                            });
                            if (is_bi) try self.bigint_vals.put(pv, {});
                            return pv;
                        }
                        if (rhs_inst.imm_i64 == 3) {
                            const mul_op: ir.Opcode = if (lty == .f64_t and !is_bi) .mul_f64 else .mul_i64;
                            const mty: ir.ValType = if (lty == .f64_t and !is_bi) .f64_t else .i64_t;
                            const sq = try self.f.emit(self.cur_block, .{ .id = 0, .op = mul_op, .ty = mty, .a = lhs, .b = lhs });
                            const pv = try self.f.emit(self.cur_block, .{ .id = 0, .op = mul_op, .ty = mty, .a = sq, .b = lhs });
                            if (is_bi) try self.bigint_vals.put(pv, {});
                            return pv;
                        }
                    } else if (rhs_inst.op == .const_f64 and rhs_inst.imm_f64 == 0.5) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .math_sqrt, .ty = .f64_t, .a = try self.toF64(lhs) });
                    }
                    return self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .math_pow,
                        .ty = .f64_t,
                        .a = try self.toF64(lhs),
                        .b = try self.toF64(rhs),
                    });
                }
                const is_bitwise = switch (bp.op) {
                    .bit_and, .bit_or, .bit_xor, .shl, .shr, .shr_unsigned => true,
                    else => false,
                };
                if (is_bitwise) {
                    if (is_bi) {
                        const bi_op: ir.Opcode = switch (bp.op) {
                            .bit_and => .bit_and,
                            .bit_or => .bit_or,
                            .bit_xor => .bit_xor,
                            .shl => .shl,
                            .shr => .shr,
                            .shr_unsigned => .ushr,
                            else => unreachable,
                        };
                        const bi_res = try self.f.emit(self.cur_block, .{ .id = 0, .op = bi_op, .ty = .i64_t, .a = lhs, .b = rhs });
                        try self.bigint_vals.put(bi_res, {});
                        return bi_res;
                    }
                    // Exact ECMA-262 32-bit bitwise ops (`ToInt32` / `ToUint32`, shift count `& 31`).
                    if (lty == .f64_t) lhs = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = lhs });
                    if (rty == .f64_t) rhs = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = rhs });
                    if (lty == .nanbox_t) lhs = try self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_i64, .ty = .i64_t, .a = lhs });
                    if (rty == .nanbox_t) rhs = try self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_i64, .ty = .i64_t, .a = rhs });
                    if (bp.op == .shr_unsigned) {
                        const lu = try self.emitToUint32(lhs);
                        const rs = try self.emitMaskShift32(rhs);
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = lu, .b = rs });
                    }
                    if (bp.op == .shl or bp.op == .shr) {
                        const li = try self.emitToInt32(lhs);
                        const rs = try self.emitMaskShift32(rhs);
                        const shifted = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = if (bp.op == .shl) .shl else .shr,
                            .ty = .i64_t,
                            .a = li,
                            .b = rs,
                        });
                        return self.emitToInt32(shifted);
                    }
                    const raw_bw = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = switch (bp.op) {
                            .bit_and => .bit_and,
                            .bit_or => .bit_or,
                            .bit_xor => .bit_xor,
                            else => unreachable,
                        },
                        .ty = .i64_t,
                        .a = lhs,
                        .b = rhs,
                    });
                    return self.emitToInt32(raw_bw);
                }
                // Only the values themselves say whether `+` adds or joins.
                if (bp.op == .add and !is_bi and ((lty == .nanbox_t and try self.typeOf(bp.lhs) == .mixed) or (rty == .nanbox_t and try self.typeOf(bp.rhs) == .mixed))) {
                    const l = try self.boxElement(lhs, try self.typeOf(bp.lhs));
                    const r = try self.boxElement(rhs, try self.typeOf(bp.rhs));
                    const sum = try self.callRuntime("__home_rt_add_nanbox", .nanbox_t, &.{ l, r });
                    try self.boxed_vals.put(sum, {});
                    return sum;
                }
                // JS `/` performs IEEE-754 float64 division for numbers, and truncating integer division for BigInt!
                const is_arith_or_ord = switch (bp.op) {
                    .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge => true,
                    else => false,
                };
                const is_float = !is_bi and ((lty == .f64_t or rty == .f64_t) or (bp.op == .div) or (is_arith_or_ord and (lty == .nanbox_t or rty == .nanbox_t)));
                if (is_float) {
                    lhs = try self.toF64(lhs);
                    rhs = try self.toF64(rhs);
                }
                const op: ir.Opcode = switch (bp.op) {
                    .add => if (is_float) .add_f64 else .add_i64,
                    .sub => if (is_float) .sub_f64 else .sub_i64,
                    .mul => if (is_float) .mul_f64 else .mul_i64,
                    .div => if (is_bi) .div_i64 else .div_f64,
                    .mod => if (is_float) .mod_f64 else .mod_i64,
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
                    .add_f64, .sub_f64, .mul_f64, .div_f64, .mod_f64 => .f64_t,
                    .call_rt => .nanbox_t,
                    else => .i64_t,
                };
                const bin_res = try self.f.emit(self.cur_block, .{ .id = 0, .op = op, .ty = res_ty, .a = lhs, .b = rhs });
                if (is_bi and res_ty == .i64_t) try self.bigint_vals.put(bin_res, {});
                return bin_res;
            },
            .new_expr => {
                const cp = hir_mod.callOf(self.hir, id);
                const cname = identText(self.hir, self.sint, cp.callee) orelse "Object";
                // Native `new URL(input, base?)`, `new URLSearchParams(init?)`, `new ArrayBuffer(n)`, `new DataView(buf)`.
                if (std.mem.eql(u8, cname, "URL")) {
                    const args_hir = hir_mod.callArgs(self.hir, id);
                    if (args_hir.len >= 1) {
                        const href_v = try self.lowerExpr(args_hir[0]);
                        const base_v = if (args_hir.len >= 2)
                            try self.lowerExpr(args_hir[1])
                        else
                            try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        const sp = try self.f.emitCallArgs(&.{ href_v, base_v });
                        const u_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_url_parse"), .args_start = sp.start, .args_len = sp.len });
                        try self.url_vals.put(u_v, {});
                        return u_v;
                    }
                }
                if (std.mem.eql(u8, cname, "URLSearchParams")) {
                    const args_hir = hir_mod.callArgs(self.hir, id);
                    if (args_hir.len == 0) {
                        const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        const sp = try self.f.emitCallArgs(&.{z0});
                        const u_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_usp_new"), .args_start = sp.start, .args_len = sp.len });
                        try self.usp_vals.put(u_v, {});
                        return u_v;
                    }
                    const init_v = try self.lowerExpr(args_hir[0]);
                    if (self.f.insts.items[init_v].ty == .js_string_t) {
                        const sp = try self.f.emitCallArgs(&.{init_v});
                        const u_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_usp_new"), .args_start = sp.start, .args_len = sp.len });
                        try self.usp_vals.put(u_v, {});
                        return u_v;
                    }
                    const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                    const sp0 = try self.f.emitCallArgs(&.{z0});
                    const u_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_usp_new"), .args_start = sp0.start, .args_len = sp0.len });
                    if (self.shapeOfValue(args_hir[0], init_v)) |sid| {
                        if (self.ctx.getShape(sid)) |sh| {
                            for (sh.fields.items) |sf| {
                                const ksid = try self.ctx.module_ir.addString(sf.name);
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = ksid });
                                const fty = fieldKindToValType(sf.kind);
                                var fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_field, .ty = fty, .a = init_v, .shape_id = sid, .slot_index = sf.slot_index });
                                if (fty != .js_string_t) {
                                    const sp_c = try self.f.emitCallArgs(&.{fv});
                                    const csym = if (fty == .f64_t) "__home_rt_f64_to_str" else if (fty == .bool_t) "__home_rt_bool_to_str" else "__home_rt_i64_to_str";
                                    fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol(csym), .args_start = sp_c.start, .args_len = sp_c.len });
                                }
                                const sp_a = try self.f.emitCallArgs(&.{ u_v, kv, fv });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_usp_append"), .args_start = sp_a.start, .args_len = sp_a.len });
                            }
                        }
                    }
                    try self.usp_vals.put(u_v, {});
                    return u_v;
                }
                if (std.mem.eql(u8, cname, "ArrayBuffer")) {
                    const args_hir = hir_mod.callArgs(self.hir, id);
                    const blen = if (args_hir.len >= 1)
                        try self.lowerExpr(args_hir[0])
                    else
                        try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                    const sp = try self.f.emitCallArgs(&.{blen});
                    const ab_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_ab_new"), .args_start = sp.start, .args_len = sp.len });
                    try self.ab_vals.put(ab_v, {});
                    return ab_v;
                }
                if (std.mem.eql(u8, cname, "DataView")) {
                    const args_hir = hir_mod.callArgs(self.hir, id);
                    if (args_hir.len >= 1) {
                        const buf_v = try self.lowerExpr(args_hir[0]);
                        try self.dv_vals.put(buf_v, {});
                        return buf_v;
                    }
                }
                // Zero-allocation `new TextEncoder()` and `new TextDecoder()` handles.
                if (std.mem.eql(u8, cname, "TextEncoder")) {
                    const v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                    try self.text_encoder_vals.put(v, {});
                    return v;
                }
                if (std.mem.eql(u8, cname, "TextDecoder")) {
                    const v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                    try self.text_decoder_vals.put(v, {});
                    return v;
                }
                // Unboxed native `Date`: epoch milliseconds (`i64_t`) tracked in `date_vals`.
                if (std.mem.eql(u8, cname, "Date")) {
                    const args_hir = hir_mod.callArgs(self.hir, id);
                    var dv: ir.ValueId = undefined;
                    if (args_hir.len == 0) {
                        dv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_date_now") });
                    } else if (args_hir.len == 1) {
                        const a0 = try self.lowerExpr(args_hir[0]);
                        const a0_ty = self.f.insts.items[a0].ty;
                        if (a0_ty == .js_string_t) {
                            const sp = try self.f.emitCallArgs(&.{a0});
                            dv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_date_parse"), .args_start = sp.start, .args_len = sp.len });
                        } else if (a0_ty == .f64_t) {
                            dv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = a0 });
                        } else {
                            dv = a0;
                        }
                    } else {
                        var lowered_d: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                        defer lowered_d.deinit(self.allocator);
                        for (args_hir) |ah| try lowered_d.append(self.allocator, try self.lowerExpr(ah));
                        dv = try self.emitDateUtcCall(lowered_d.items);
                    }
                    try self.date_vals.put(dv, {});
                    return dv;
                }
                // `new RegExp("pattern", "flags")` -> build-time Thompson NFA bytecode in `.rodata`!
                if (std.mem.eql(u8, cname, "RegExp")) {
                    const args_hir = hir_mod.callArgs(self.hir, id);
                    if (args_hir.len >= 1 and self.hir.kindOf(args_hir[0]) == .literal_string) {
                        const raw_pat = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value);
                        const cooked_pat = try cookStringLiteral(self.allocator, raw_pat);
                        defer cooked_pat.deinit(self.allocator);
                        const raw_flags = if (args_hir.len >= 2 and self.hir.kindOf(args_hir[1]) == .literal_string)
                            self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[1]).value)
                        else
                            "";
                        const cooked_flags = try cookStringLiteral(self.allocator, raw_flags);
                        defer cooked_flags.deinit(self.allocator);
                        const rx_id = try self.const_pool.compileRegex(cooked_pat.text, cooked_flags.text);
                        const bc = self.const_pool.regexes.items[rx_id].bytecode;
                        const bc_sid = try self.ctx.module_ir.addString(bc);
                        const v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = bc_sid });
                        try self.regex_ids.put(v, rx_id);
                        return v;
                    }
                }
                // Built-in `Error` / `TypeError` / `RangeError` / `SyntaxError` / `ReferenceError`
                if (isBuiltinErrorName(cname)) {
                    const args_hir = hir_mod.callArgs(self.hir, id);
                    const msg_v: ?ir.ValueId = if (args_hir.len >= 1) try self.lowerExpr(args_hir[0]) else null;
                    return self.emitBuiltinError(cname, msg_v);
                }
                // `new Map()` / `new Map([[k, v], ...])` / `new Map(otherMap)` / `new Set([..])` / `new Set(otherSet)`!
                if (std.mem.eql(u8, cname, "Map") or std.mem.eql(u8, cname, "Set")) {
                    const m = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .raw_ptr_t,
                        .symbol = try self.f.internSymbol("__home_rt_map_new"),
                    });
                    try self.map_val_types.put(m, .i64_t);
                    try self.map_key_types.put(m, .i64_t);
                    try self.noteMapNumbers(m, hir_mod.none_node_id, id);
                    // What is put in the map has to match what its type says to the places it goes.
                    const map_t = try self.typeOf(id);
                    if (map_t == .map) try self.noteMap(m, map_t);
                    const args_hir = hir_mod.callArgs(self.hir, id);
                    if (std.mem.eql(u8, cname, "Set")) {
                        try self.set_vals.put(m, {});
                        // Support `new Set([1, 2, 3])` AND `new Set(otherSet)`!
                        if (args_hir.len >= 1) {
                            var init_v = try self.lowerExpr(args_hir[0]);
                            var ety: ir.ValType = .i64_t;
                            if (self.f.insts.items[init_v].ty == .raw_ptr_t and self.map_val_types.contains(init_v)) {
                                ety = self.map_key_types.get(init_v) orelse .i64_t;
                                const sp_k = try self.f.emitCallArgs(&.{init_v});
                                init_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp_k.start, .args_len = sp_k.len });
                                try self.array_elem_types.put(init_v, ety);
                            } else if (self.f.insts.items[init_v].ty == .js_string_t) {
                                const empty_sid = try self.ctx.module_ir.addString("");
                                const empty_s = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = empty_sid });
                                const sp_sp = try self.f.emitCallArgs(&.{ init_v, empty_s });
                                init_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_str_split"), .args_start = sp_sp.start, .args_len = sp_sp.len });
                                ety = .js_string_t;
                                try self.array_elem_types.put(init_v, .js_string_t);
                            } else if (self.f.insts.items[init_v].ty == .js_array_t) {
                                ety = self.array_elem_types.get(init_v) orelse .i64_t;
                            }
                            if (self.f.insts.items[init_v].ty == .js_array_t) {
                                try self.map_key_types.put(m, ety);
                                const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = init_v });
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
                                const b_bb = try self.f.addBlock();
                                const e_bb = try self.f.addBlock();
                                const g = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g, .target_block = b_bb, .else_block = e_bb });
                                self.cur_block = b_bb;
                                const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
                                const ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = ety, .a = init_v, .b = ci });
                                const one = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                                const is_sk = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (ety == .js_string_t) 1 else 0 });
                                const sp_a = try self.emitMapArgs(&.{ m, ev, one, is_sk });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp_a.start, .args_len = sp_a.len });
                                const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = one });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
                                const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = b_bb, .else_block = e_bb });
                                self.cur_block = e_bb;
                            }
                        }
                    } else if (args_hir.len >= 1) {
                        // Support `new Map([["a", 1], ["b", 2]])` AND `new Map(otherMap)`!
                        if (self.hir.kindOf(args_hir[0]) == .array_literal) {
                            const al = hir_mod.arrayLiteralOf(self.hir, args_hir[0]);
                            const pairs = self.hir.childSlice(al.elements_start, al.elements_len);
                            for (pairs) |pair_node| {
                                if (self.hir.kindOf(pair_node) != .array_literal) continue;
                                const pal = hir_mod.arrayLiteralOf(self.hir, pair_node);
                                const pelems = self.hir.childSlice(pal.elements_start, pal.elements_len);
                                if (pelems.len < 2) continue;
                                const kv = try self.mapNumber(&self.map_key_types, m, try self.lowerExpr(pelems[0]), true);
                                const vv = try self.mapNumber(&self.map_val_types, m, try self.lowerExpr(pelems[1]), true);
                                const kty = self.f.insts.items[kv].ty;
                                const vty = self.f.insts.items[vv].ty;
                                if (kty == .js_string_t) try self.map_key_types.put(m, .js_string_t);
                                if (vty == .js_string_t or vty == .js_array_t or vty == .aot_obj_t) try self.map_val_types.put(m, vty);
                                const is_sk = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (kty == .js_string_t) 1 else 0 });
                                const sp_a = try self.emitMapArgs(&.{ m, kv, vv, is_sk });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp_a.start, .args_len = sp_a.len });
                            }
                        } else {
                            const init_v = try self.lowerExpr(args_hir[0]);
                            if (self.f.insts.items[init_v].ty == .raw_ptr_t and self.map_val_types.contains(init_v) and !self.set_vals.contains(init_v)) {
                                const kty = self.map_key_types.get(init_v) orelse .i64_t;
                                const vty = self.map_val_types.get(init_v) orelse .i64_t;
                                try self.map_key_types.put(m, kty);
                                try self.map_val_types.put(m, vty);
                                const sp_k = try self.f.emitCallArgs(&.{init_v});
                                const keys_a = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp_k.start, .args_len = sp_k.len });
                                const sp_v = try self.f.emitCallArgs(&.{init_v});
                                const vals_a = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_values"), .args_start = sp_v.start, .args_len = sp_v.len });
                                const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = keys_a });
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
                                const b_bb = try self.f.addBlock();
                                const e_bb = try self.f.addBlock();
                                const g = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g, .target_block = b_bb, .else_block = e_bb });
                                self.cur_block = b_bb;
                                const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = kty, .a = keys_a, .b = ci });
                                const vv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = vty, .a = vals_a, .b = ci });
                                const is_sk = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (kty == .js_string_t) 1 else 0 });
                                const sp_a = try self.emitMapArgs(&.{ m, kv, vv, is_sk });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp_a.start, .args_len = sp_a.len });
                                const one = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                                const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = one });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
                                const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = b_bb, .else_block = e_bb });
                                self.cur_block = e_bb;
                            }
                        }
                    }
                    return m;
                }
                if (self.typedKindNamed(cname)) |kind| return self.lowerNewTypedArray(kind, hir_mod.callArgs(self.hir, id));
                // `new Array(n)` -> pre-sized zero-initialized packed array!
                if (std.mem.eql(u8, cname, "Array")) return self.lowerArrayCall(hir_mod.callArgs(self.hir, id), try self.typeOf(id));
                const sid = self.sema.class_to_shape.get(cname) orelse 0;
                const slot_count: i64 = if (sid > 0 and sid <= self.sema.shapes.items.len)
                    @intCast(@max(self.sema.shapes.items[sid - 1].fields.items.len, 1))
                else
                    4;
                const obj = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .alloc_aot_obj,
                    .ty = .aot_obj_t,
                    .shape_id = sid,
                    .imm_i64 = slot_count,
                });
                if (sid > 0) try self.val_shapes.put(obj, sid);
                // Initialize class field default values along the inheritance chain (ancestor-first) BEFORE constructor!
                if (sid > 0 and sid <= self.sema.shapes.items.len) {
                    try self.initClassFieldDefaults(obj, sid, 0);
                }
                if (self.findInheritedCtorClass(cname)) |ctor_cls| {
                    const args_hir = hir_mod.callArgs(self.hir, id);
                    var call_vals: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                    defer call_vals.deinit(self.allocator);
                    try call_vals.append(self.allocator, obj);
                    for (args_hir) |a| try call_vals.append(self.allocator, try self.lowerExpr(a));
                    const ctor_sym = try std.fmt.allocPrint(self.allocator, "{s}__ctor", .{ctor_cls});
                    defer self.allocator.free(ctor_sym);
                    try self.fillDefaults(ctor_sym, &call_vals, args_hir, true);
                    try self.coerceCallArgs(ctor_sym, call_vals.items);
                    const arg_span = try self.f.emitCallArgs(call_vals.items);
                    const interned = try self.f.internSymbol(ctor_sym);
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .void_t,
                        .symbol = interned,
                        .args_start = arg_span.start,
                        .args_len = arg_span.len,
                        .catch_block = self.active_catch_block,
                    });
                }
                return obj;
            },
            .member_access => {
                const mp = hir_mod.memberOf(self.hir, id);
                const fname = self.sint.get(mp.name);

                // Compile-time Math.*, Number.*, and TypeScript Enum constants (zero runtime cost!)
                if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                    if (self.ctx.class_static_fields.count() > 0) {
                        const skey = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ oname, fname });
                        defer self.allocator.free(skey);
                        if (self.ctx.class_static_fields.get(skey)) |ginfo| {
                            return self.emitGlobalLoad(ginfo);
                        }
                    }
                    if (self.ctx.enum_members.count() > 0) {
                        const ekey = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ oname, fname });
                        defer self.allocator.free(ekey);
                        if (self.ctx.enum_members.get(ekey)) |ev| {
                            return switch (ev) {
                                .int => |iv| self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = iv }),
                                .float => |fv| self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = fv }),
                                .str => |sv| blk: {
                                    _ = try self.const_pool.internString(sv);
                                    const sid = try self.ctx.module_ir.addString(sv);
                                    break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                                },
                            };
                        }
                    }
                    if (std.mem.eql(u8, oname, "Math")) {
                        const math_const: ?f64 = if (std.mem.eql(u8, fname, "PI"))
                            std.math.pi
                        else if (std.mem.eql(u8, fname, "E"))
                            std.math.e
                        else if (std.mem.eql(u8, fname, "SQRT2"))
                            std.math.sqrt2
                        else if (std.mem.eql(u8, fname, "SQRT1_2"))
                            std.math.sqrt1_2
                        else if (std.mem.eql(u8, fname, "LN2"))
                            std.math.ln2
                        else if (std.mem.eql(u8, fname, "LN10"))
                            std.math.ln10
                        else if (std.mem.eql(u8, fname, "LOG2E"))
                            std.math.log2e
                        else if (std.mem.eql(u8, fname, "LOG10E"))
                            std.math.log10e
                        else
                            null;
                        if (math_const) |mc| {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = mc });
                        }
                    } else if (std.mem.eql(u8, oname, "Number")) {
                        if (std.mem.eql(u8, fname, "MAX_SAFE_INTEGER")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 9007199254740991 });
                        }
                        if (std.mem.eql(u8, fname, "MIN_SAFE_INTEGER")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -9007199254740991 });
                        }
                        if (std.mem.eql(u8, fname, "NaN")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.nan(f64) });
                        }
                        if (std.mem.eql(u8, fname, "POSITIVE_INFINITY")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.inf(f64) });
                        }
                        if (std.mem.eql(u8, fname, "NEGATIVE_INFINITY")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = -std.math.inf(f64) });
                        }
                        if (std.mem.eql(u8, fname, "EPSILON")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 2.220446049250313e-16 });
                        }
                        if (std.mem.eql(u8, fname, "MAX_VALUE")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 1.7976931348623157e+308 });
                        }
                        if (std.mem.eql(u8, fname, "MIN_VALUE")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 5e-324 });
                        }
                    } else if (std.mem.eql(u8, oname, "path")) {
                        if (std.mem.eql(u8, fname, "sep")) {
                            const sid = try self.ctx.module_ir.addString(if (self.ctx.target.isWindows()) "\\" else "/");
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                        }
                        if (std.mem.eql(u8, fname, "delimiter")) {
                            const sid = try self.ctx.module_ir.addString(if (self.ctx.target.isWindows()) ";" else ":");
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                        }
                    } else if (std.mem.eql(u8, oname, "os")) {
                        if (std.mem.eql(u8, fname, "EOL")) {
                            const sid = try self.ctx.module_ir.addString(if (self.ctx.target.isWindows()) "\r\n" else "\n");
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                        }
                    } else if (std.mem.eql(u8, oname, "process")) {
                        if (std.mem.eql(u8, fname, "platform")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_process_platform") });
                        }
                        if (std.mem.eql(u8, fname, "arch")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_process_arch") });
                        }
                        if (std.mem.eql(u8, fname, "exitCode")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_process_get_exit_code") });
                        }
                        if (std.mem.eql(u8, fname, "pid")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_process_pid") });
                        }
                        if (std.mem.eql(u8, fname, "ppid")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_process_ppid") });
                        }
                        if (std.mem.eql(u8, fname, "argv")) {
                            const av = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_process_argv") });
                            try self.array_elem_types.put(av, .js_string_t);
                            return av;
                        }
                    } else if (std.mem.eql(u8, fname, "BYTES_PER_ELEMENT")) {
                        const bpe: ?i64 = if (std.mem.eql(u8, oname, "Int8Array") or std.mem.eql(u8, oname, "Uint8Array") or std.mem.eql(u8, oname, "Uint8ClampedArray"))
                            1
                        else if (std.mem.eql(u8, oname, "Int16Array") or std.mem.eql(u8, oname, "Uint16Array"))
                            2
                        else if (std.mem.eql(u8, oname, "Int32Array") or std.mem.eql(u8, oname, "Uint32Array") or std.mem.eql(u8, oname, "Float32Array"))
                            4
                        else if (std.mem.eql(u8, oname, "Float64Array") or std.mem.eql(u8, oname, "BigInt64Array") or std.mem.eql(u8, oname, "BigUint64Array"))
                            8
                        else
                            null;
                        if (bpe) |b| {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = b });
                        }
                    }
                }
                // `process.env.FOO` -> `__home_rt_process_env_get("FOO")`
                if (self.hir.kindOf(mp.object) == .member_access) {
                    const omp = hir_mod.memberOf(self.hir, mp.object);
                    if (std.mem.eql(u8, self.sint.get(omp.name), "env")) {
                        if (objBindingName(self.hir, self.sint, omp.object)) |oname| {
                            if (std.mem.eql(u8, oname, "process")) {
                                const ksid = try self.ctx.module_ir.addString(fname);
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = ksid });
                                const sp = try self.f.emitCallArgs(&.{kv});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_process_env_get"), .args_start = sp.start, .args_len = sp.len });
                            }
                        }
                    }
                }

                // `super.prop` property/getter read inside a subclass method!
                if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                    if (std.mem.eql(u8, oname, "super")) {
                        if (self.class_name) |cname| {
                            if (self.sema.class_to_shape.get(cname)) |sid| {
                                if (sid > 0 and sid <= self.sema.shapes.items.len) {
                                    if (self.sema.shapes.items[sid - 1].parent_shape) |psid| {
                                        const this_v = self.env.get("this") orelse try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                        if (try self.resolveAccessorSymbol(psid, fname, false)) |get_sym| {
                                            const sp = try self.f.emitCallArgs(&.{this_v});
                                            const rty = self.ctx.fn_return_types.get(get_sym) orelse .i64_t;
                                            const call_v = try self.f.emit(self.cur_block, .{
                                                .id = 0,
                                                .op = .call_static,
                                                .ty = rty,
                                                .symbol = try self.f.internSymbol(get_sym),
                                                .args_start = sp.start,
                                                .args_len = sp.len,
                                                .catch_block = self.active_catch_block,
                                            });
                                            if (self.ctx.fn_return_shapes.get(get_sym)) |rsid| try self.val_shapes.put(call_v, rsid);
                                            return call_v;
                                        }
                                        if (self.ctx.getShape(psid)) |psh| {
                                            if (psh.findFieldSlot(fname)) |slot| {
                                                const fty = fieldKindToValType(psh.findFieldKind(fname) orelse .i64_val);
                                                return self.f.emit(self.cur_block, .{
                                                    .id = 0,
                                                    .op = .load_field,
                                                    .ty = fty,
                                                    .a = this_v,
                                                    .shape_id = psid,
                                                    .slot_index = slot,
                                                });
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                const obj = try self.lowerObject(mp.object);
                const obj_ty = self.f.insts.items[obj].ty;
                // Optional chaining `obj?.prop`: short-circuit static null/undefined and runtime nullish `.nanbox_t`!
                if (mp.optional) {
                    if (self.f.insts.items[obj].op == .const_null or self.f.insts.items[obj].op == .const_undef) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                    }
                    if (obj_ty == .nanbox_t) {
                        const sp_n = try self.f.emitCallArgs(&.{obj});
                        const is_nullish = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = .bool_t,
                            .symbol = try self.f.internSymbol("__home_rt_is_nullish_nanbox"),
                            .args_start = sp_n.start,
                            .args_len = sp_n.len,
                        });
                        const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .nanbox_t, .imm_i64 = 1 });
                        const undef_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = undef_v });
                        const access_bb = try self.f.addBlock();
                        const merge_bb = try self.f.addBlock();
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = is_nullish, .target_block = merge_bb, .else_block = access_bb });
                        self.cur_block = access_bb;
                        const str_id = try self.ctx.module_ir.addString(fname);
                        const prop_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_prop_ic, .ty = .nanbox_t, .a = obj, .imm_i64 = str_id });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = prop_v });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                        self.cur_block = merge_bb;
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .nanbox_t, .a = res_slot });
                    }
                }
                // Native `fs.Stats` property getters (`.size`, `.mtimeMs`)
                if (self.stat_vals.contains(obj)) {
                    if (std.mem.eql(u8, fname, "size")) {
                        const k0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        const sp = try self.f.emitCallArgs(&.{ obj, k0 });
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_fs_stat_i64"), .args_start = sp.start, .args_len = sp.len });
                    }
                    if (std.mem.eql(u8, fname, "mtimeMs")) {
                        const sp = try self.f.emitCallArgs(&.{obj});
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_fs_stat_mtime_ms"), .args_start = sp.start, .args_len = sp.len });
                    }
                }
                if ((self.ed25519_vals.contains(obj) or self.x25519_vals.contains(obj)) and (std.mem.eql(u8, fname, "publicKey") or std.mem.eql(u8, fname, "privateKey"))) {
                    return obj;
                }
                // Native `URL`, `URLSearchParams`, `ArrayBuffer`, and `DataView` property getters
                if (self.url_vals.contains(obj)) {
                    if (std.mem.eql(u8, fname, "searchParams")) {
                        const f8 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
                        const sp_s = try self.f.emitCallArgs(&.{ obj, f8 });
                        const search_s = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_url_part"), .args_start = sp_s.start, .args_len = sp_s.len });
                        const sp_u = try self.f.emitCallArgs(&.{search_s});
                        const usp_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_usp_new"), .args_start = sp_u.start, .args_len = sp_u.len });
                        try self.usp_vals.put(usp_v, {});
                        return usp_v;
                    }
                    const url_fid: ?i64 = if (std.mem.eql(u8, fname, "protocol"))
                        0
                    else if (std.mem.eql(u8, fname, "username"))
                        1
                    else if (std.mem.eql(u8, fname, "password"))
                        2
                    else if (std.mem.eql(u8, fname, "hostname"))
                        3
                    else if (std.mem.eql(u8, fname, "port"))
                        4
                    else if (std.mem.eql(u8, fname, "host"))
                        5
                    else if (std.mem.eql(u8, fname, "origin"))
                        6
                    else if (std.mem.eql(u8, fname, "pathname"))
                        7
                    else if (std.mem.eql(u8, fname, "search"))
                        8
                    else if (std.mem.eql(u8, fname, "hash"))
                        9
                    else if (std.mem.eql(u8, fname, "href"))
                        10
                    else
                        null;
                    if (url_fid) |fid| {
                        const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = fid });
                        const sp = try self.f.emitCallArgs(&.{ obj, fv });
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_url_part"), .args_start = sp.start, .args_len = sp.len });
                    }
                }
                if (self.usp_vals.contains(obj) and std.mem.eql(u8, fname, "size")) {
                    const sp = try self.f.emitCallArgs(&.{obj});
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_usp_size"), .args_start = sp.start, .args_len = sp.len });
                }
                if ((self.ab_vals.contains(obj) or self.dv_vals.contains(obj)) and std.mem.eql(u8, fname, "byteLength")) {
                    const sp = try self.f.emitCallArgs(&.{obj});
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_ab_byte_len"), .args_start = sp.start, .args_len = sp.len });
                }
                if (self.dv_vals.contains(obj) and std.mem.eql(u8, fname, "byteOffset")) {
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                }
                if (self.dv_vals.contains(obj) and std.mem.eql(u8, fname, "buffer")) {
                    try self.ab_vals.put(obj, {});
                    return obj;
                }
                // Compile-time static RegExp property folding (`.source`, `.flags`, `.ignoreCase`, `.multiline`, `.global`, `.dotAll`)
                if (self.regex_ids.get(obj)) |rx_id| {
                    const rx = &self.const_pool.regexes.items[rx_id];
                    if (std.mem.eql(u8, fname, "source")) {
                        const sid = try self.ctx.module_ir.addString(rx.pattern);
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                    }
                    if (std.mem.eql(u8, fname, "flags")) {
                        var fbuf: [8]u8 = undefined;
                        var flen: usize = 0;
                        if (rx.flags.global) {
                            fbuf[flen] = 'g';
                            flen += 1;
                        }
                        if (rx.flags.ignore_case) {
                            fbuf[flen] = 'i';
                            flen += 1;
                        }
                        if (rx.flags.multiline) {
                            fbuf[flen] = 'm';
                            flen += 1;
                        }
                        if (rx.flags.dot_all) {
                            fbuf[flen] = 's';
                            flen += 1;
                        }
                        if (rx.flags.unicode) {
                            fbuf[flen] = 'u';
                            flen += 1;
                        }
                        if (rx.flags.sticky) {
                            fbuf[flen] = 'y';
                            flen += 1;
                        }
                        const sid = try self.ctx.module_ir.addString(fbuf[0..flen]);
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                    }
                    if (std.mem.eql(u8, fname, "ignoreCase")) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (rx.flags.ignore_case) 1 else 0 });
                    }
                    if (std.mem.eql(u8, fname, "multiline")) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (rx.flags.multiline) 1 else 0 });
                    }
                    if (std.mem.eql(u8, fname, "global")) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (rx.flags.global) 1 else 0 });
                    }
                    if (std.mem.eql(u8, fname, "dotAll")) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (rx.flags.dot_all) 1 else 0 });
                    }
                    if (std.mem.eql(u8, fname, "unicode")) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (rx.flags.unicode) 1 else 0 });
                    }
                    if (std.mem.eql(u8, fname, "sticky")) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (rx.flags.sticky) 1 else 0 });
                    }
                    if (std.mem.eql(u8, fname, "lastIndex")) {
                        const rx_id_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(rx_id) });
                        const sp_li = try self.f.emitCallArgs(&.{rx_id_v});
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_regex_get_last_index"), .args_start = sp_li.start, .args_len = sp_li.len });
                    }
                }

                if (std.mem.eql(u8, fname, "size") and obj_ty == .raw_ptr_t and self.map_val_types.contains(obj)) {
                    const sp = try self.f.emitCallArgs(&.{obj});
                    return self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .i64_t,
                        .symbol = try self.f.internSymbol("__home_rt_map_size"),
                        .args_start = sp.start,
                        .args_len = sp.len,
                    });
                }
                if (std.mem.eql(u8, fname, "length")) {
                    if (obj_ty == .js_array_t) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = obj });
                    }
                    if (obj_ty == .js_string_t) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = obj });
                    }
                }
                if (self.shapeOfValue(mp.object, obj)) |sid| {
                    // Check class getters along the inheritance chain first!
                    if (try self.resolveAccessorSymbol(sid, fname, false)) |get_sym| {
                        const sp = try self.f.emitCallArgs(&.{obj});
                        const rty = self.ctx.fn_return_types.get(get_sym) orelse .i64_t;
                        const call_v = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = rty,
                            .symbol = try self.f.internSymbol(get_sym),
                            .args_start = sp.start,
                            .args_len = sp.len,
                            .catch_block = self.active_catch_block,
                        });
                        if (self.ctx.fn_return_shapes.get(get_sym)) |rsid| try self.val_shapes.put(call_v, rsid);
                        return call_v;
                    }
                    if (self.ctx.getShape(sid)) |shape| {
                        if (shape.findFieldSlot(fname)) |slot| {
                            const fty = fieldKindToValType(shape.findFieldKind(fname) orelse .i64_val);
                            const obj_ptr = if (obj_ty == .nanbox_t) blk_up: {
                                const mask = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x0000_FFFF_FFFF_FFFF });
                                break :blk_up try self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_and, .ty = .aot_obj_t, .a = obj, .b = mask });
                            } else obj;
                            const ld = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .load_field,
                                .ty = fty,
                                .a = obj_ptr,
                                .shape_id = sid,
                                .slot_index = slot,
                            });
                            if (self.ctx.field_shapes.get(LowerContext.fieldMetaKey(sid, slot))) |fsid| {
                                try self.val_shapes.put(ld, fsid);
                            }
                            if (self.ctx.field_arr_types.get(LowerContext.fieldMetaKey(sid, slot))) |faet| {
                                try self.array_elem_types.put(ld, faet);
                            }
                            return ld;
                        }
                    }
                }
                return self.readProp(obj, fname, try self.typeOf(id));
            },
            .assignment => {
                const ap = hir_mod.assignmentOf(self.hir, id);
                // Array destructuring assignment & swap: `[a, b] = [b, a]` or `[x, y] = arr`!
                if (ap.op == null and self.hir.kindOf(ap.target) == .array_literal) {
                    const lhs_al = hir_mod.arrayLiteralOf(self.hir, ap.target);
                    const lhs_elems = self.hir.childSlice(lhs_al.elements_start, lhs_al.elements_len);
                    if (self.hir.kindOf(ap.value) == .array_literal) {
                        const rhs_al = hir_mod.arrayLiteralOf(self.hir, ap.value);
                        const rhs_elems = self.hir.childSlice(rhs_al.elements_start, rhs_al.elements_len);
                        var vals = try self.allocator.alloc(ir.ValueId, rhs_elems.len);
                        defer self.allocator.free(vals);
                        for (rhs_elems, 0..) |re, ri| {
                            vals[ri] = try self.lowerExpr(re);
                        }
                        for (lhs_elems, 0..) |le, li| {
                            if (le == hir_mod.none_node_id or li >= vals.len) continue;
                            try self.storeAssignTarget(le, vals[li]);
                        }
                        return if (vals.len > 0) vals[0] else try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                    }
                    const rhs_arr = try self.lowerExpr(ap.value);
                    const ety = self.array_elem_types.get(rhs_arr) orelse .i64_t;
                    for (lhs_elems, 0..) |le, li| {
                        if (le == hir_mod.none_node_id) continue;
                        const idx_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(li) });
                        const ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = ety, .a = rhs_arr, .b = idx_v });
                        try self.storeAssignTarget(le, ev);
                    }
                    return rhs_arr;
                }
                // Object destructuring assignment: `({ a, b: alias } = obj)`!
                if (ap.op == null and self.hir.kindOf(ap.target) == .object_literal) {
                    const rhs_obj = try self.lowerExpr(ap.value);
                    const sid_opt = self.shapeOfValue(ap.value, rhs_obj);
                    const ol = hir_mod.objectLiteralOf(self.hir, ap.target);
                    const props = self.hir.childSlice(ol.props_start, ol.props_len);
                    for (props) |prop_id| {
                        if (self.hir.kindOf(prop_id) != .object_property) continue;
                        const op = hir_mod.objectPropertyOf(self.hir, prop_id);
                        const kname = identText(self.hir, self.sint, op.key) orelse continue;
                        const target_node = if (op.value != hir_mod.none_node_id) op.value else op.key;
                        if (sid_opt) |sid| {
                            if (self.ctx.getShape(sid)) |shape| {
                                if (shape.findFieldSlot(kname)) |slot| {
                                    const fty = fieldKindToValType(shape.findFieldKind(kname) orelse .i64_val);
                                    const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_field, .ty = fty, .a = rhs_obj, .shape_id = sid, .slot_index = slot });
                                    try self.storeAssignTarget(target_node, fv);
                                }
                            }
                        }
                    }
                    return rhs_obj;
                }
                // Short-circuiting ES2021 logical compound assignment (`||=`, `&&=`, `??=`)!
                // Evaluate target sub-expressions ONCE to avoid duplicate side effects (e.g. `arr[i++] ||= 5`).
                if (ap.op == .logical_or or ap.op == .logical_and or ap.op == .nullish_coalesce) {
                    const target = try self.evalTargetOnce(ap.target);
                    const cur = try self.readEvaluatedTarget(target, ap.target);
                    const cty = self.f.insts.items[cur].ty;
                    if (ap.op == .nullish_coalesce and cty != .nanbox_t) return cur;
                    const cond = if (ap.op == .nullish_coalesce) blk_nc: {
                        const sp_n = try self.f.emitCallArgs(&.{cur});
                        const is_nullish = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = .bool_t,
                            .symbol = try self.f.internSymbol("__home_rt_is_nullish_nanbox"),
                            .args_start = sp_n.start,
                            .args_len = sp_n.len,
                        });
                        const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        break :blk_nc try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = is_nullish, .b = z });
                    } else try self.toBranchCond(cur);
                    const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = cty, .imm_i64 = 1 });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = cur });
                    const assign_bb = try self.f.addBlock();
                    const done_bb = try self.f.addBlock();
                    if (ap.op == .logical_and) {
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = cond, .target_block = assign_bb, .else_block = done_bb });
                    } else {
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = cond, .target_block = done_bb, .else_block = assign_bb });
                    }
                    self.cur_block = assign_bb;
                    var nv = try self.lowerExpr(ap.value);
                    if (cty == .nanbox_t and self.f.insts.items[nv].ty != .nanbox_t) {
                        nv = try self.boxToNanbox(nv);
                    } else if (cty == .f64_t and self.f.insts.items[nv].ty == .i64_t) {
                        nv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = nv });
                    }
                    try self.storeEvaluatedTarget(target, nv);
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = nv });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
                    self.cur_block = done_bb;
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = cty, .a = res_slot });
                }
                // Detect synthesized postfix `x++` / `x--` (ts_parser desugars `x++` into `x += 1` with `ap.value` span = "++"/"--" AFTER `ap.target`).
                const is_postfix_update: bool = blk: {
                    if (ap.op != .add and ap.op != .sub) break :blk false;
                    if (self.hir.kindOf(ap.value) != .literal_number) break :blk false;
                    const vsp = self.hir.spanOf(ap.value);
                    const tsp = self.hir.spanOf(ap.target);
                    if (vsp.end <= self.mod.source.len and vsp.end >= vsp.start and vsp.end - vsp.start == 2 and vsp.start >= tsp.end) {
                        const tok = self.mod.source[vsp.start..vsp.end];
                        break :blk std.mem.eql(u8, tok, "++") or std.mem.eql(u8, tok, "--");
                    }
                    break :blk false;
                };
                var prev_val: ?ir.ValueId = null;
                // Evaluate target receiver/index ONCE left-to-right BEFORE evaluating RHS!
                const eval_target = try self.evalTargetOnce(ap.target);
                const cur_for_compound: ?ir.ValueId = if (ap.op != null) try self.readEvaluatedTarget(eval_target, ap.target) else null;
                const raw_rhs = try self.lowerExpr(ap.value);
                const rhs: ir.ValueId = if (ap.op) |compound_op| blk: {
                    var cur = cur_for_compound.?;
                    if (is_postfix_update) prev_val = cur;
                    var r = raw_rhs;
                    if (compound_op == .add and (self.f.insts.items[cur].ty == .js_string_t or self.f.insts.items[r].ty == .js_string_t)) {
                        cur = try self.concatOperand(cur);
                        r = try self.concatOperand(r);
                        break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = cur, .b = r });
                    }
                    if (compound_op == .pow) {
                        const r_inst = self.f.insts.items[r];
                        if (r_inst.op == .const_i64 and r_inst.imm_i64 == 2) {
                            const cur_fp = self.f.insts.items[cur].ty == .f64_t;
                            break :blk try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = if (cur_fp) .mul_f64 else .mul_i64,
                                .ty = if (cur_fp) .f64_t else .i64_t,
                                .a = cur,
                                .b = cur,
                            });
                        }
                        break :blk try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .math_pow,
                            .ty = .f64_t,
                            .a = try self.toF64(cur),
                            .b = try self.toF64(r),
                        });
                    }
                    const is_bitwise = switch (compound_op) {
                        .bit_and, .bit_or, .bit_xor, .shl, .shr, .shr_unsigned => true,
                        else => false,
                    };
                    if (is_bitwise) {
                        if (self.f.insts.items[cur].ty == .f64_t) cur = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = cur });
                        if (self.f.insts.items[r].ty == .f64_t) r = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = r });
                        if (self.f.insts.items[cur].ty == .nanbox_t) cur = try self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_i64, .ty = .i64_t, .a = cur });
                        if (self.f.insts.items[r].ty == .nanbox_t) r = try self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_i64, .ty = .i64_t, .a = r });
                        if (compound_op == .shr_unsigned) {
                            const cu = try self.emitToUint32(cur);
                            const rs = try self.emitMaskShift32(r);
                            break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = cu, .b = rs });
                        }
                        if (compound_op == .shl or compound_op == .shr) {
                            const ci = try self.emitToInt32(cur);
                            const rs = try self.emitMaskShift32(r);
                            const shifted = try self.f.emit(self.cur_block, .{ .id = 0, .op = if (compound_op == .shl) .shl else .shr, .ty = .i64_t, .a = ci, .b = rs });
                            break :blk try self.emitToInt32(shifted);
                        }
                        const raw_bw = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = switch (compound_op) {
                                .bit_and => .bit_and,
                                .bit_or => .bit_or,
                                .bit_xor => .bit_xor,
                                else => unreachable,
                            },
                            .ty = .i64_t,
                            .a = cur,
                            .b = r,
                        });
                        break :blk try self.emitToInt32(raw_bw);
                    }
                    const is_float = (self.f.insts.items[cur].ty == .f64_t or self.f.insts.items[r].ty == .f64_t or
                        self.f.insts.items[cur].ty == .nanbox_t or self.f.insts.items[r].ty == .nanbox_t) or (compound_op == .div);
                    if (is_float) {
                        cur = try self.toF64(cur);
                        r = try self.toF64(r);
                    }
                    const bin_op: ir.Opcode = switch (compound_op) {
                        .add => if (is_float) .add_f64 else .add_i64,
                        .sub => if (is_float) .sub_f64 else .sub_i64,
                        .mul => if (is_float) .mul_f64 else .mul_i64,
                        .div => .div_f64,
                        .mod => if (is_float) .mod_f64 else .mod_i64,
                        else => .add_i64,
                    };
                    break :blk try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = bin_op,
                        .ty = if (is_float) .f64_t else .i64_t,
                        .a = cur,
                        .b = r,
                    });
                } else raw_rhs;
                const expr_res = prev_val orelse rhs;
                try self.storeEvaluatedTarget(eval_target, rhs);
                return expr_res;
            },
            .call_expr => {
                const cp = hir_mod.callOf(self.hir, id);
                const args_hir = hir_mod.callArgs(self.hir, id);
                if (identText(self.hir, self.sint, cp.callee)) |name| {
                    if (std.mem.eql(u8, name, "Array") and self.ctx.types.?.isGlobal(&self.scope(), name)) {
                        return self.lowerArrayCall(args_hir, try self.typeOf(id));
                    }
                }

                // Optional call `fn?.(...)`: short-circuit static null/undefined and dynamic nullish `.nanbox_t` callees!
                if (cp.optional) {
                    const ck = self.hir.kindOf(cp.callee);
                    if (ck == .literal_null or ck == .literal_undefined) {
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                    }
                    if (ck == .identifier) {
                        if (identText(self.hir, self.sint, cp.callee)) |cname| {
                            if (self.env.get(cname)) |cv| {
                                if (self.f.insts.items[cv].op == .const_null or self.f.insts.items[cv].op == .const_undef) {
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                                }
                                if (self.f.insts.items[cv].ty == .nanbox_t) {
                                    const sp_n = try self.f.emitCallArgs(&.{cv});
                                    const is_nullish = try self.f.emit(self.cur_block, .{
                                        .id = 0,
                                        .op = .call_static,
                                        .ty = .bool_t,
                                        .symbol = try self.f.internSymbol("__home_rt_is_nullish_nanbox"),
                                        .args_start = sp_n.start,
                                        .args_len = sp_n.len,
                                    });
                                    const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .nanbox_t, .imm_i64 = 1 });
                                    const undef_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = undef_v });
                                    const call_bb = try self.f.addBlock();
                                    const merge_bb = try self.f.addBlock();
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = is_nullish, .target_block = merge_bb, .else_block = call_bb });
                                    self.cur_block = call_bb;
                                    var opt_args: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                                    defer opt_args.deinit(self.allocator);
                                    for (args_hir) |a| {
                                        try opt_args.append(self.allocator, try self.lowerExpr(a));
                                    }
                                    const result = try self.callUnknownAt(id, cv, opt_args.items);
                                    // Pointers stay as they are, like in other variables that may be undefined.
                                    const call_v = switch (try self.typeOf(id)) {
                                        .number, .boolean => try self.boxToNanbox(result),
                                        else => if (self.f.insts.items[result].ty == .f64_t) try self.boxToNanbox(result) else result,
                                    };
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = call_v });
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                                    self.cur_block = merge_bb;
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .nanbox_t, .a = res_slot });
                                }
                            }
                        }
                    }
                }

                // Zero-overhead inlined higher-order packed-array methods (`map`, `filter`, `reduce`, `forEach`, `every`, `some`, `find`, `findIndex`)
                // AND fast-path `arr.sort((a, b) => a - b)` / `(a, b) => b - a` without closure allocation!
                if (self.hir.kindOf(cp.callee) == .member_access and args_hir.len >= 1) {
                    const mp = hir_mod.memberOf(self.hir, cp.callee);
                    const mname = self.sint.get(mp.name);
                    // `String.raw` tagged template (`` String.raw`a\nb${x}` ``) & explicit `String.raw({ raw: [...] }, ...subs)`
                    if (std.mem.eql(u8, mname, "raw")) {
                        if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                            if (std.mem.eql(u8, oname, "String")) {
                                return self.lowerStringRaw(cp.is_tagged_template, args_hir);
                            }
                        }
                    }
                    const cb_kind = self.hir.kindOf(args_hir[0]);
                    if (inline_array_methods.has(mname) and (cb_kind == .arrow_fn or cb_kind == .fn_expr or try self.isNamedCallback(args_hir[0]))) {
                        const recv = try self.lowerObject(mp.object);
                        if (self.f.insts.items[recv].ty == .js_array_t) {
                            return self.lowerInlineArrayHof(recv, try self.typeOf(mp.object), mname, args_hir);
                        }
                        if (std.mem.eql(u8, mname, "forEach") and self.f.insts.items[recv].ty == .raw_ptr_t and self.map_val_types.contains(recv)) {
                            // Zero-closure inlined `map.forEach((v, k) => ...)` / `set.forEach((v) => ...)`!
                            const kty = self.map_key_types.get(recv) orelse .i64_t;
                            const is_set_r = self.set_vals.contains(recv);
                            const vty = if (is_set_r) kty else (self.map_val_types.get(recv) orelse .i64_t);
                            const sp_k = try self.f.emitCallArgs(&.{recv});
                            const keys_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp_k.start, .args_len = sp_k.len });
                            const vals_arr: ir.ValueId = if (is_set_r) keys_arr else blk_mv: {
                                const sp_v = try self.f.emitCallArgs(&.{recv});
                                break :blk_mv try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_values"), .args_start = sp_v.start, .args_len = sp_v.len });
                            };
                            const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = keys_arr });
                            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                            const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
                            const b_bb = try self.f.addBlock();
                            const e_bb = try self.f.addBlock();
                            const g = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g, .target_block = b_bb, .else_block = e_bb });
                            self.cur_block = b_bb;
                            const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
                            const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = kty, .a = keys_arr, .b = ci });
                            const vv = if (is_set_r) kv else try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = vty, .a = vals_arr, .b = ci });
                            const parts = self.mapParts(recv);
                            const val_type = if (is_set_r) parts[0] else parts[1];
                            _ = try self.evalCallback(args_hir[0], &.{ vv, kv, recv }, &[_]StaticType{ val_type, parts[0], .unknown }, .i64_t);
                            const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
                            const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = b_bb, .else_block = e_bb });
                            self.cur_block = e_bb;
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }
                    }
                    // ES2026 `map.getOrInsertComputed(key, callbackFn)`: lazy zero-closure inline callback on cache miss!
                    if (std.mem.eql(u8, mname, "getOrInsertComputed") and args_hir.len >= 2 and
                        (self.hir.kindOf(args_hir[1]) == .arrow_fn or self.hir.kindOf(args_hir[1]) == .fn_expr))
                    {
                        const recv_m = try self.lowerObject(mp.object);
                        if (self.f.insts.items[recv_m].ty == .raw_ptr_t and self.map_val_types.contains(recv_m)) {
                            const k = try self.mapNumber(&self.map_key_types, recv_m, try self.lowerExpr(args_hir[0]), true);
                            const kty = self.f.insts.items[k].ty;
                            const is_str_k = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (kty == .js_string_t) 1 else 0 });
                            if (kty == .js_string_t) try self.map_key_types.put(recv_m, .js_string_t);
                            const vty = self.map_val_types.get(recv_m) orelse .i64_t;
                            const sp_h = try self.emitMapArgs(&.{ recv_m, k, is_str_k });
                            const has_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_map_has"), .args_start = sp_h.start, .args_len = sp_h.len });
                            const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = vty, .imm_i64 = 1 });
                            const hit_bb = try self.f.addBlock();
                            const miss_bb = try self.f.addBlock();
                            const done_bb = try self.f.addBlock();
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = has_v, .target_block = hit_bb, .else_block = miss_bb });
                            self.cur_block = hit_bb;
                            const sp_g = try self.emitMapArgs(&.{ recv_m, k, is_str_k });
                            const got_v = try self.emitMapGet(sp_g, vty);
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = got_v });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
                            self.cur_block = miss_bb;
                            const comp_v = try emitNumberAs(self.f, self.cur_block, try self.evalInlineCallback(args_hir[1], &.{k}, &.{}, vty), vty);
                            const sp_s = try self.emitMapArgs(&.{ recv_m, k, comp_v, is_str_k });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp_s.start, .args_len = sp_s.len });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = comp_v });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
                            self.cur_block = done_bb;
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = vty, .a = res_slot });
                        }
                    }
                    // Spread call-argument fast paths (`Math.min(...arr)`, `Math.max(...arr)`, `arr.push(...other)`)!
                    var has_spread_arg = false;
                    for (args_hir) |a| {
                        if (self.hir.kindOf(a) == .spread) {
                            has_spread_arg = true;
                            break;
                        }
                    }
                    if (has_spread_arg) {
                        if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                            if (std.mem.eql(u8, oname, "String") and (std.mem.eql(u8, mname, "fromCharCode") or std.mem.eql(u8, mname, "fromCodePoint"))) {
                                const is_cp = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, mname, "fromCodePoint")) 1 else 0 });
                                const cc_sym = if (std.mem.eql(u8, mname, "fromCodePoint")) "__home_rt_str_from_code_point" else "__home_rt_str_from_char_code";
                                var acc_s: ?ir.ValueId = null;
                                for (args_hir) |a| {
                                    const chunk: ir.ValueId = if (self.hir.kindOf(a) == .spread) blk_sp: {
                                        const sv = try self.toIntArray(try self.lowerExpr(hir_mod.spreadOf(self.hir, a).expression));
                                        const sp = try self.f.emitCallArgs(&.{ sv, is_cp });
                                        break :blk_sp try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_str_from_char_codes_arr"), .args_start = sp.start, .args_len = sp.len });
                                    } else blk_sc: {
                                        var cv = try self.lowerExpr(a);
                                        if (self.f.insts.items[cv].ty == .f64_t) cv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = cv });
                                        const sp = try self.f.emitCallArgs(&.{cv});
                                        break :blk_sc try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol(cc_sym), .args_start = sp.start, .args_len = sp.len });
                                    };
                                    acc_s = if (acc_s) |prev|
                                        try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = prev, .b = chunk })
                                    else
                                        chunk;
                                }
                                if (acc_s) |s_out| return s_out;
                                const esid = try self.ctx.module_ir.addString("");
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = esid });
                            }
                            if (std.mem.eql(u8, oname, "Math") and (std.mem.eql(u8, mname, "min") or std.mem.eql(u8, mname, "max"))) {
                                const is_min = std.mem.eql(u8, mname, "min");
                                const mm_op: ir.Opcode = if (is_min) .math_min else .math_max;
                                const ArgSpec = struct { val: ir.ValueId, is_spread: bool, ety: ir.ValType };
                                var specs: std.ArrayListUnmanaged(ArgSpec) = .empty;
                                defer specs.deinit(self.allocator);
                                var use_fp = false;
                                for (args_hir) |a| {
                                    if (self.hir.kindOf(a) == .spread) {
                                        const sv = try self.lowerExpr(hir_mod.spreadOf(self.hir, a).expression);
                                        const sety = self.array_elem_types.get(sv) orelse .i64_t;
                                        if (sety == .f64_t) use_fp = true;
                                        try specs.append(self.allocator, .{ .val = sv, .is_spread = true, .ety = sety });
                                    } else {
                                        const ev = try self.lowerExpr(a);
                                        const ety = self.f.insts.items[ev].ty;
                                        if (ety == .f64_t) use_fp = true;
                                        try specs.append(self.allocator, .{ .val = ev, .is_spread = false, .ety = ety });
                                    }
                                }
                                const acc_ty: ir.ValType = if (use_fp) .f64_t else .i64_t;
                                const init_acc = if (use_fp)
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = if (is_min) std.math.inf(f64) else -std.math.inf(f64) })
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (is_min) std.math.maxInt(i64) else std.math.minInt(i64) });
                                const acc_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = acc_ty, .imm_i64 = 1 });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc_slot, .b = init_acc });
                                for (specs.items) |sp_it| {
                                    if (sp_it.is_spread) {
                                        const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = sp_it.val });
                                        const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                        const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                                        const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
                                        const b_bb = try self.f.addBlock();
                                        const e_bb = try self.f.addBlock();
                                        const g = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g, .target_block = b_bb, .else_block = e_bb });
                                        self.cur_block = b_bb;
                                        const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
                                        var ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = sp_it.ety, .a = sp_it.val, .b = ci });
                                        if (use_fp and sp_it.ety != .f64_t) ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = ev });
                                        const cur_a = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = acc_ty, .a = acc_slot });
                                        const nxt_a = try self.f.emit(self.cur_block, .{ .id = 0, .op = mm_op, .ty = acc_ty, .a = cur_a, .b = ev });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc_slot, .b = nxt_a });
                                        const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
                                        const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = b_bb, .else_block = e_bb });
                                        self.cur_block = e_bb;
                                    } else {
                                        var ev = sp_it.val;
                                        if (use_fp and sp_it.ety != .f64_t) ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = ev });
                                        const cur_a = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = acc_ty, .a = acc_slot });
                                        const nxt_a = try self.f.emit(self.cur_block, .{ .id = 0, .op = mm_op, .ty = acc_ty, .a = cur_a, .b = ev });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = acc_slot, .b = nxt_a });
                                    }
                                }
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = acc_ty, .a = acc_slot });
                            }
                        }
                        if (std.mem.eql(u8, mname, "push")) {
                            const recv = try self.lowerObject(mp.object);
                            if (self.f.insts.items[recv].ty == .js_array_t) {
                                const ety = self.array_elem_types.get(recv) orelse .i64_t;
                                for (args_hir) |a| {
                                    if (self.hir.kindOf(a) == .spread) {
                                        const sv = try self.lowerExpr(hir_mod.spreadOf(self.hir, a).expression);
                                        const sety = self.array_elem_types.get(sv) orelse .i64_t;
                                        const slen = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = sv });
                                        const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                        const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                                        const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
                                        const b_bb = try self.f.addBlock();
                                        const e_bb = try self.f.addBlock();
                                        const g = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = slen });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g, .target_block = b_bb, .else_block = e_bb });
                                        self.cur_block = b_bb;
                                        const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
                                        var ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = sety, .a = sv, .b = ci });
                                        if (ety == .f64_t and sety == .i64_t) ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = ev });
                                        if (ety == .nanbox_t and sety != .nanbox_t) ev = try self.boxElement(ev, (try self.typeOf(hir_mod.spreadOf(self.hir, a).expression)).element());
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = recv, .b = ev });
                                        const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
                                        const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = slen });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = b_bb, .else_block = e_bb });
                                        self.cur_block = e_bb;
                                    } else {
                                        var pv = try self.lowerExpr(a);
                                        if (ety == .nanbox_t) pv = try self.boxElement(pv, try self.typeOf(a));
                                        if (ety == .f64_t and self.f.insts.items[pv].ty == .i64_t) {
                                            pv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = pv });
                                        }
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = recv, .b = pv });
                                    }
                                }
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
                            }
                        }
                    }
                    if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                        if (self.typedKindNamed(oname)) |kind| {
                            if (try self.lowerTypedArrayMaker(kind, mname, args_hir)) |arr| return arr;
                        }
                    }
                    // Zero-closure 2-arg `Array.from(sourceOrLengthObj, mapFn)` AND ES2024 `Map.groupBy(arr, keyFn)`!
                    if (args_hir.len >= 2 and (self.hir.kindOf(args_hir[1]) == .arrow_fn or self.hir.kindOf(args_hir[1]) == .fn_expr)) {
                        if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                            if (std.mem.eql(u8, oname, "Array") and std.mem.eql(u8, mname, "from")) {
                                return self.lowerArrayFromMapFn(args_hir[0], args_hir[1]);
                            }
                            if (std.mem.eql(u8, oname, "Map") and std.mem.eql(u8, mname, "groupBy")) {
                                return self.lowerMapGroupBy(args_hir[0], args_hir[1]);
                            }
                        }
                    }
                    if ((std.mem.eql(u8, mname, "sort") or std.mem.eql(u8, mname, "toSorted")) and args_hir.len == 1 and (cb_kind == .arrow_fn or cb_kind == .fn_expr)) {
                        if (detectSortDirection(self.hir, self.sint, args_hir[0])) |desc_flag| {
                            var recv = try self.lowerObject(mp.object);
                            if (self.f.insts.items[recv].ty == .js_array_t) {
                                const ety = self.array_elem_types.get(recv) orelse .i64_t;
                                if (std.mem.eql(u8, mname, "toSorted")) {
                                    const sp_cl = try self.f.emitCallArgs(&.{recv});
                                    recv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp_cl.start, .args_len = sp_cl.len });
                                }
                                const d_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (desc_flag) 1 else 0 });
                                const sp = try self.f.emitCallArgs(&.{ recv, d_v });
                                const sort_sym = if (ety == .js_string_t) "__home_rt_packed_arr_sort_str" else if (ety == .f64_t) "__home_rt_packed_arr_sort_f64" else "__home_rt_packed_arr_sort_i64";
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol(sort_sym), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, ety);
                                return res;
                            }
                        }
                    }
                }

                if (args_hir.len > 0 and self.hir.kindOf(cp.callee) == .member_access and (self.hir.kindOf(args_hir[0]) == .arrow_fn or self.hir.kindOf(args_hir[0]) == .fn_expr)) {
                    const mp = hir_mod.memberOf(self.hir, cp.callee);
                    const mname = self.sint.get(mp.name);
                    if (std.mem.eql(u8, mname, "sort") or std.mem.eql(u8, mname, "toSorted")) {
                        try self.ctx.types.?.expectElements(self.mod, args_hir[0], (try self.typeOf(mp.object)).element());
                    }
                }
                var lowered_args: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                defer lowered_args.deinit(self.allocator);
                for (args_hir) |a| {
                    if (self.hir.kindOf(a) == .spread) {
                        try lowered_args.append(self.allocator, try self.lowerExpr(hir_mod.spreadOf(self.hir, a).expression));
                    } else {
                        try lowered_args.append(self.allocator, try self.lowerExpr(a));
                    }
                }
                try self.plainArgs(cp.callee, args_hir, lowered_args.items);

                if (self.hir.kindOf(cp.callee) == .member_access) {
                    const mp = hir_mod.memberOf(self.hir, cp.callee);
                    const mname = self.sint.get(mp.name);
                    if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                        if (integer_array_users.has(oname)) for (lowered_args.items) |*v| {
                            v.* = try self.toIntArray(v.*);
                        };
                    }

                    if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                        // 1. `console.log(...)` / `console.info(...)` / `console.debug(...)` (single-line space-separated multi-arg matching Node.js!)
                        if (std.mem.eql(u8, oname, "console") and (std.mem.eql(u8, mname, "log") or std.mem.eql(u8, mname, "info") or std.mem.eql(u8, mname, "debug"))) {
                            if (lowered_args.items.len == 0) {
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .print_nl, .ty = .void_t });
                            } else {
                                for (lowered_args.items, 0..) |raw_av, ai| {
                                    if (ai > 0) {
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .print_space, .ty = .void_t });
                                    }
                                    const av = try self.printable(raw_av, if (ai < args_hir.len) try self.typeOf(args_hir[ai]) else .unknown);
                                    const is_last = (ai + 1 == lowered_args.items.len);
                                    const aty = self.f.insts.items[av].ty;
                                    if (self.bigint_vals.contains(av)) {
                                        const is_str = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = av });
                                        const n_sid = try self.ctx.module_ir.addString("n");
                                        const n_str = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = n_sid });
                                        const bi_str = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = is_str, .b = n_str });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = if (is_last) .print_str else .print_str_raw, .ty = .void_t, .a = bi_str });
                                    } else if (aty == .bool_t) {
                                        const bs = try self.f.emit(self.cur_block, .{ .id = 0, .op = .bool_to_str, .ty = .js_string_t, .a = av });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = if (is_last) .print_str else .print_str_raw, .ty = .void_t, .a = bs });
                                    } else if (aty == .js_array_t) {
                                        const kv = try self.constInt(self.elementKind(av).code());
                                        const nlv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (is_last) 1 else 0 });
                                        const sp = try self.f.emitCallArgs(&.{ av, kv, nlv });
                                        _ = try self.f.emit(self.cur_block, .{
                                            .id = 0,
                                            .op = .call_static,
                                            .ty = .void_t,
                                            .symbol = try self.f.internSymbol("__home_rt_console_print_packed_arr"),
                                            .args_start = sp.start,
                                            .args_len = sp.len,
                                        });
                                    } else {
                                        const pop: ir.Opcode = if (is_last) switch (aty) {
                                            .i64_t, .i32_t => .print_i64,
                                            .f64_t => .print_f64,
                                            .js_string_t => .print_str,
                                            else => .print_val,
                                        } else switch (aty) {
                                            .i64_t, .i32_t => .print_i64_raw,
                                            .f64_t => .print_f64_raw,
                                            .js_string_t => .print_str_raw,
                                            else => .print_val_raw,
                                        };
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = pop, .ty = .void_t, .a = av });
                                    }
                                }
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }

                        // 1b. `console.error(...)` / `console.warn(...)` -> stderr (`fd 2`)!
                        if (std.mem.eql(u8, oname, "console") and (std.mem.eql(u8, mname, "error") or std.mem.eql(u8, mname, "warn"))) {
                            if (lowered_args.items.len == 0) {
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_console_err_write_nl") });
                            } else {
                                for (lowered_args.items, 0..) |raw_av, ai| {
                                    if (ai > 0) {
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_console_err_write_space") });
                                    }
                                    var av = try self.printable(raw_av, if (ai < args_hir.len) try self.typeOf(args_hir[ai]) else .unknown);
                                    if (self.f.insts.items[av].ty == .js_array_t) av = try self.boxValue(av, .unknown);
                                    if (self.f.insts.items[av].ty == .nanbox_t) av = try self.callRuntime("__home_rt_inspect", .js_string_t, &.{av});
                                    const is_last = (ai + 1 == lowered_args.items.len);
                                    const aty = self.f.insts.items[av].ty;
                                    const arg_v = if (aty == .bool_t)
                                        try self.f.emit(self.cur_block, .{ .id = 0, .op = .bool_to_str, .ty = .js_string_t, .a = av })
                                    else
                                        av;
                                    const eff_ty = self.f.insts.items[arg_v].ty;
                                    const sym_name: []const u8 = if (is_last) switch (eff_ty) {
                                        .i64_t, .i32_t => "__home_rt_console_err_i64",
                                        .f64_t => "__home_rt_console_err_f64",
                                        else => "__home_rt_console_err_str",
                                    } else switch (eff_ty) {
                                        .i64_t, .i32_t => "__home_rt_console_err_write_i64",
                                        .f64_t => "__home_rt_console_err_write_f64",
                                        else => "__home_rt_console_err_write_str",
                                    };
                                    const sp = try self.f.emitCallArgs(&.{arg_v});
                                    _ = try self.f.emit(self.cur_block, .{
                                        .id = 0,
                                        .op = .call_static,
                                        .ty = .void_t,
                                        .symbol = try self.f.internSymbol(sym_name),
                                        .args_start = sp.start,
                                        .args_len = sp.len,
                                    });
                                }
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }

                        // 1c. `process.cwd()`, `process.exit(code)`, `crypto.randomUUID()`!
                        if (std.mem.eql(u8, oname, "process")) {
                            if (std.mem.eql(u8, mname, "cwd")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_process_cwd") });
                            }
                            if (std.mem.eql(u8, mname, "exit")) {
                                const code_v = if (lowered_args.items.len >= 1) blk_c: {
                                    const raw_c = lowered_args.items[0];
                                    break :blk_c if (self.f.insts.items[raw_c].ty == .f64_t)
                                        try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = raw_c })
                                    else
                                        raw_c;
                                } else try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const sp = try self.f.emitCallArgs(&.{code_v});
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_process_exit"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                        }
                        if (std.mem.eql(u8, oname, "http")) {
                            if (std.mem.eql(u8, mname, "createServer") and args_hir.len >= 1) {
                                const hnode = args_hir[0];
                                const hk = self.hir.kindOf(hnode);
                                const clo_v = if (hk == .arrow_fn or hk == .fn_expr)
                                    (try self.lowerClosureFunction(hnode, "http_handler")).closure_val
                                else
                                    try self.lowerExpr(hnode);
                                const sp = try self.f.emitCallArgs(&.{clo_v});
                                const srv = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .call_static,
                                    .ty = .raw_ptr_t,
                                    .symbol = try self.f.internSymbol("__home_rt_http_create_server"),
                                    .args_start = sp.start,
                                    .args_len = sp.len,
                                });
                                try self.http_server_vals.put(srv, {});
                                return srv;
                            }
                        }
                        if (std.mem.eql(u8, oname, "crypto")) {
                            if (std.mem.eql(u8, mname, "randomUUID")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_crypto_random_uuid") });
                            }
                            if (std.mem.eql(u8, mname, "getRandomValues") and lowered_args.items.len >= 1) {
                                const buf_v = lowered_args.items[0];
                                const sp = try self.f.emitCallArgs(&.{buf_v});
                                if (self.f.insts.items[buf_v].ty == .js_array_t) {
                                    const ety = self.array_elem_types.get(buf_v) orelse .i64_t;
                                    const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_crypto_get_random_values_arr"), .args_start = sp.start, .args_len = sp.len });
                                    try self.array_elem_types.put(res, ety);
                                    return res;
                                }
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_crypto_get_random_values"), .args_start = sp.start, .args_len = sp.len });
                                if (self.ab_vals.contains(buf_v)) try self.ab_vals.put(res, {});
                                if (self.dv_vals.contains(buf_v)) try self.dv_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "randomInt") and lowered_args.items.len >= 1) {
                                var min_v: ir.ValueId = undefined;
                                var max_v: ir.ValueId = undefined;
                                if (lowered_args.items.len >= 2) {
                                    min_v = lowered_args.items[0];
                                    max_v = lowered_args.items[1];
                                } else {
                                    min_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                    max_v = lowered_args.items[0];
                                }
                                if (self.f.insts.items[min_v].ty == .f64_t) {
                                    min_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = min_v });
                                }
                                if (self.f.insts.items[max_v].ty == .f64_t) {
                                    max_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = max_v });
                                }
                                const sp = try self.f.emitCallArgs(&.{ min_v, max_v });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_crypto_random_int"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "randomBytes") and lowered_args.items.len >= 1) {
                                var sz_v = lowered_args.items[0];
                                if (self.f.insts.items[sz_v].ty == .f64_t) {
                                    sz_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = sz_v });
                                }
                                const sp = try self.f.emitCallArgs(&.{sz_v});
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_crypto_random_bytes"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "pbkdf2Sync") and lowered_args.items.len >= 5) {
                                var iters_v = lowered_args.items[2];
                                if (self.f.insts.items[iters_v].ty == .f64_t) iters_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = iters_v });
                                var klen_v = lowered_args.items[3];
                                if (self.f.insts.items[klen_v].ty == .f64_t) klen_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = klen_v });
                                var alg_id: i64 = 0;
                                if (self.hir.kindOf(args_hir[4]) == .literal_string) {
                                    const a_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[4]).value);
                                    if (std.ascii.eqlIgnoreCase(a_s, "sha512") or std.ascii.eqlIgnoreCase(a_s, "sha-512")) alg_id = 1 else if (std.ascii.eqlIgnoreCase(a_s, "sha384") or std.ascii.eqlIgnoreCase(a_s, "sha-384")) alg_id = 2 else if (std.ascii.eqlIgnoreCase(a_s, "sha1") or std.ascii.eqlIgnoreCase(a_s, "sha-1")) alg_id = 3;
                                }
                                const alg_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = alg_id });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], lowered_args.items[1], iters_v, klen_v, alg_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_crypto_pbkdf2"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "hkdfSync") and lowered_args.items.len >= 5) {
                                var alg_id: i64 = 0;
                                if (self.hir.kindOf(args_hir[0]) == .literal_string) {
                                    const a_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value);
                                    if (std.ascii.eqlIgnoreCase(a_s, "sha512") or std.ascii.eqlIgnoreCase(a_s, "sha-512")) alg_id = 1 else if (std.ascii.eqlIgnoreCase(a_s, "sha384") or std.ascii.eqlIgnoreCase(a_s, "sha-384")) alg_id = 2 else if (std.ascii.eqlIgnoreCase(a_s, "sha1") or std.ascii.eqlIgnoreCase(a_s, "sha-1")) alg_id = 3;
                                }
                                var klen_v = lowered_args.items[4];
                                if (self.f.insts.items[klen_v].ty == .f64_t) klen_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = klen_v });
                                const alg_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = alg_id });
                                const sp = try self.f.emitCallArgs(&.{ alg_v, lowered_args.items[1], lowered_args.items[2], lowered_args.items[3], klen_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_crypto_hkdf"), .args_start = sp.start, .args_len = sp.len });
                                try self.ab_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "timingSafeEqual") and lowered_args.items.len >= 2) {
                                const av = lowered_args.items[0];
                                const bv = lowered_args.items[1];
                                const sp = try self.f.emitCallArgs(&.{ av, bv });
                                const sym = if (self.f.insts.items[av].ty == .js_array_t)
                                    "__home_rt_crypto_timing_safe_equal_arr"
                                else
                                    "__home_rt_crypto_timing_safe_equal_ab";
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "hash") and lowered_args.items.len >= 2) {
                                var alg_id: i64 = 0;
                                if (self.hir.kindOf(args_hir[0]) == .literal_string) {
                                    const a_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value);
                                    if (std.ascii.eqlIgnoreCase(a_s, "sha512") or std.ascii.eqlIgnoreCase(a_s, "sha-512")) alg_id = 1 else if (std.ascii.eqlIgnoreCase(a_s, "sha384") or std.ascii.eqlIgnoreCase(a_s, "sha-384")) alg_id = 2 else if (std.ascii.eqlIgnoreCase(a_s, "sha1") or std.ascii.eqlIgnoreCase(a_s, "sha-1")) alg_id = 3 else if (std.ascii.eqlIgnoreCase(a_s, "md5")) alg_id = 4;
                                }
                                const alg_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = alg_id });
                                const data_v = lowered_args.items[1];
                                const is_buf = (self.f.insts.items[data_v].ty == .js_array_t);
                                if (lowered_args.items.len >= 3) {
                                    var enc_id: i64 = 0;
                                    if (self.hir.kindOf(args_hir[2]) == .literal_string) {
                                        const e_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[2]).value);
                                        if (std.ascii.eqlIgnoreCase(e_s, "base64")) enc_id = 1 else if (std.ascii.eqlIgnoreCase(e_s, "base64url")) enc_id = 2;
                                    }
                                    const enc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = enc_id });
                                    const sp = try self.f.emitCallArgs(&.{ alg_v, enc_v, data_v });
                                    const sym = if (is_buf) "__home_rt_crypto_hash_fmt_buf" else "__home_rt_crypto_hash_fmt";
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                                }
                                const sp = try self.f.emitCallArgs(&.{ alg_v, data_v });
                                const sym = if (is_buf) "__home_rt_crypto_hash_raw_buf" else "__home_rt_crypto_hash_raw_str";
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "scryptSync") and lowered_args.items.len >= 3) {
                                var klen_v = lowered_args.items[2];
                                if (self.f.insts.items[klen_v].ty == .f64_t) klen_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = klen_v });
                                var n_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 16384 });
                                var r_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
                                var p_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                                if (args_hir.len >= 4 and self.hir.kindOf(args_hir[3]) == .object_literal) {
                                    const ol = hir_mod.objectLiteralOf(self.hir, args_hir[3]);
                                    for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                                        if (self.hir.kindOf(pid) != .object_property) continue;
                                        const op = hir_mod.objectPropertyOf(self.hir, pid);
                                        if (identText(self.hir, self.sint, op.key)) |kn| {
                                            if (std.mem.eql(u8, kn, "N") or std.mem.eql(u8, kn, "cost")) {
                                                var v = try self.lowerExpr(op.value);
                                                if (self.f.insts.items[v].ty == .f64_t) v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = v });
                                                n_v = v;
                                            } else if (std.mem.eql(u8, kn, "r") or std.mem.eql(u8, kn, "blockSize")) {
                                                var v = try self.lowerExpr(op.value);
                                                if (self.f.insts.items[v].ty == .f64_t) v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = v });
                                                r_v = v;
                                            } else if (std.mem.eql(u8, kn, "p") or std.mem.eql(u8, kn, "parallelization")) {
                                                var v = try self.lowerExpr(op.value);
                                                if (self.f.insts.items[v].ty == .f64_t) v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = v });
                                                p_v = v;
                                            }
                                        }
                                    }
                                }
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], lowered_args.items[1], klen_v, n_v, r_v, p_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_crypto_scrypt"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            if ((std.mem.eql(u8, mname, "createCipheriv") or std.mem.eql(u8, mname, "createDecipheriv")) and lowered_args.items.len >= 3) {
                                var alg_id: i64 = 0; // 0=aes-256-gcm, 1=aes-128-gcm, 2=chacha20-poly1305, 3=aes-256-cbc, 4=aes-128-cbc, 5=aes-256-ctr, 6=aes-128-ctr
                                if (self.hir.kindOf(args_hir[0]) == .literal_string) {
                                    const a_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value);
                                    if (std.ascii.eqlIgnoreCase(a_s, "aes-128-gcm"))
                                        alg_id = 1
                                    else if (std.ascii.eqlIgnoreCase(a_s, "chacha20-poly1305"))
                                        alg_id = 2
                                    else if (std.ascii.eqlIgnoreCase(a_s, "aes-256-cbc"))
                                        alg_id = 3
                                    else if (std.ascii.eqlIgnoreCase(a_s, "aes-128-cbc"))
                                        alg_id = 4
                                    else if (std.ascii.eqlIgnoreCase(a_s, "aes-256-ctr"))
                                        alg_id = 5
                                    else if (std.ascii.eqlIgnoreCase(a_s, "aes-128-ctr"))
                                        alg_id = 6;
                                }
                                const alg_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = alg_id });
                                const dec_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, mname, "createDecipheriv")) 1 else 0 });
                                const sp = try self.f.emitCallArgs(&.{ alg_v, dec_v, lowered_args.items[1], lowered_args.items[2] });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_crypto_aead_new"), .args_start = sp.start, .args_len = sp.len });
                                try self.aead_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "generateKeyPairSync") and lowered_args.items.len >= 1) {
                                const is_x25519 = self.hir.kindOf(args_hir[0]) == .literal_string and std.ascii.eqlIgnoreCase(self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value), "x25519");
                                if (is_x25519) {
                                    const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_crypto_x25519_keygen") });
                                    try self.x25519_vals.put(res, {});
                                    return res;
                                }
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_crypto_ed25519_keygen") });
                                try self.ed25519_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "diffieHellman") and args_hir.len >= 1 and self.hir.kindOf(args_hir[0]) == .object_literal) {
                                var priv_v: ?ir.ValueId = null;
                                var pub_v: ?ir.ValueId = null;
                                const ol = hir_mod.objectLiteralOf(self.hir, args_hir[0]);
                                for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                                    if (self.hir.kindOf(pid) != .object_property) continue;
                                    const op = hir_mod.objectPropertyOf(self.hir, pid);
                                    if (identText(self.hir, self.sint, op.key)) |kn| {
                                        const vn = if (op.value != hir_mod.none_node_id) op.value else op.key;
                                        if (std.mem.eql(u8, kn, "privateKey")) {
                                            priv_v = try self.lowerExpr(vn);
                                        } else if (std.mem.eql(u8, kn, "publicKey")) {
                                            pub_v = try self.lowerExpr(vn);
                                        }
                                    }
                                }
                                if (priv_v != null and pub_v != null) {
                                    const sp = try self.f.emitCallArgs(&.{ priv_v.?, pub_v.? });
                                    const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_crypto_x25519_dh"), .args_start = sp.start, .args_len = sp.len });
                                    try self.array_elem_types.put(res, .i64_t);
                                    try self.buf_vals.put(res, {});
                                    return res;
                                }
                            }
                            if (std.mem.eql(u8, mname, "createHash") and lowered_args.items.len >= 1) {
                                const alg_code: i64 = if (self.hir.kindOf(args_hir[0]) == .literal_string)
                                    parseHashAlgCode(self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value))
                                else
                                    0;
                                const alg_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = alg_code });
                                const sp = try self.f.emitCallArgs(&.{alg_v});
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_crypto_hash_new"), .args_start = sp.start, .args_len = sp.len });
                                try self.hash_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "createHmac") and lowered_args.items.len >= 2) {
                                const alg_code: i64 = if (self.hir.kindOf(args_hir[0]) == .literal_string)
                                    parseHashAlgCode(self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value))
                                else
                                    0;
                                const alg_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = alg_code });
                                const kv = lowered_args.items[1];
                                const sym = if (self.f.insts.items[kv].ty == .js_array_t) "__home_rt_crypto_hmac_new_buf" else "__home_rt_crypto_hmac_new_str";
                                const sp = try self.f.emitCallArgs(&.{ alg_v, kv });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                                try self.hash_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "sign") and lowered_args.items.len >= 3) {
                                const dv = lowered_args.items[1];
                                const kv = lowered_args.items[2];
                                const sym = if (self.f.insts.items[dv].ty == .js_array_t) "__home_rt_crypto_ed25519_sign_buf" else "__home_rt_crypto_ed25519_sign_str";
                                const sp = try self.f.emitCallArgs(&.{ kv, dv });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "verify") and lowered_args.items.len >= 4) {
                                const dv = lowered_args.items[1];
                                const kv = lowered_args.items[2];
                                const sv = lowered_args.items[3];
                                const sym = if (self.f.insts.items[dv].ty == .js_array_t) "__home_rt_crypto_ed25519_verify_buf" else "__home_rt_crypto_ed25519_verify_str";
                                const sp = try self.f.emitCallArgs(&.{ kv, dv, sv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                            }
                        }
                        if (std.mem.eql(u8, oname, "Error") and std.mem.eql(u8, mname, "isError") and lowered_args.items.len >= 1) {
                            var ok = false;
                            if (self.shapeOfValue(args_hir[0], lowered_args.items[0])) |obj_sid| {
                                if (self.ctx.getShape(obj_sid)) |sh| ok = isBuiltinErrorName(sh.name);
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (ok) 1 else 0 });
                        }
                        if (std.mem.eql(u8, oname, "BigInt") and lowered_args.items.len >= 2) {
                            const is_intn = std.mem.eql(u8, mname, "asIntN");
                            const is_uintn = std.mem.eql(u8, mname, "asUintN");
                            if (is_intn or is_uintn) {
                                var bits_v = lowered_args.items[0];
                                if (self.f.insts.items[bits_v].ty == .f64_t) {
                                    bits_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = bits_v });
                                }
                                var val_v = lowered_args.items[1];
                                if (self.f.insts.items[val_v].ty == .f64_t) {
                                    val_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = val_v });
                                }
                                const out_v: ir.ValueId = if (self.f.insts.items[bits_v].op == .const_i64) blk_c: {
                                    const b = self.f.insts.items[bits_v].imm_i64;
                                    if (b <= 0) {
                                        break :blk_c try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                    }
                                    if (b >= 64) break :blk_c val_v;
                                    if (is_intn) {
                                        const sh_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 64 - b });
                                        const sl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = val_v, .b = sh_v });
                                        break :blk_c try self.f.emit(self.cur_block, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = sl, .b = sh_v });
                                    } else {
                                        const mask_u: u64 = (@as(u64, 1) << @intCast(b)) - 1;
                                        const mv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @bitCast(mask_u) });
                                        break :blk_c try self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = val_v, .b = mv });
                                    }
                                } else blk_d: {
                                    const c0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                    const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                                    const c63 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 63 });
                                    const c64 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 64 });
                                    const le0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_le, .ty = .bool_t, .a = bits_v, .b = c0 });
                                    const ge64 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = bits_v, .b = c64 });
                                    const cl1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = ge64, .b = c63, .c = bits_v });
                                    const cl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = le0, .b = c1, .c = cl1 });
                                    const sh_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = c64, .b = cl });
                                    const sl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = val_v, .b = sh_v });
                                    const sr = try self.f.emit(self.cur_block, .{ .id = 0, .op = if (is_intn) .shr else .ushr, .ty = .i64_t, .a = sl, .b = sh_v });
                                    const r1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = ge64, .b = val_v, .c = sr });
                                    break :blk_d try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = le0, .b = c0, .c = r1 });
                                };
                                try self.bigint_vals.put(out_v, {});
                                return out_v;
                            }
                        }

                        // 2. Hardware `Math.*` and `Number.*` intrinsics!
                        if (std.mem.eql(u8, oname, "Math")) {
                            if (try self.lowerMathIntrinsic(mname, lowered_args.items)) |res| return res;
                        }
                        if (std.mem.eql(u8, oname, "Number") and lowered_args.items.len >= 1) {
                            const av = lowered_args.items[0];
                            const aty = self.f.insts.items[av].ty;
                            if (std.mem.eql(u8, mname, "parseInt")) {
                                const radix_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const as_str = if (aty == .js_string_t) av else try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = av });
                                const sp = try self.f.emitCallArgs(&.{ as_str, radix_v });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_parse_int"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "parseFloat")) {
                                const as_str = if (aty == .js_string_t) av else try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_str, .ty = .js_string_t, .a = try self.toF64(av) });
                                const sp = try self.f.emitCallArgs(&.{as_str});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_parse_float"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "isNaN")) {
                                if (aty == .f64_t) {
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = av, .b = av });
                                }
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                            }
                            if (std.mem.eql(u8, mname, "isFinite")) {
                                if (aty == .f64_t) {
                                    const abs_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = av });
                                    const inf_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.inf(f64) });
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = abs_v, .b = inf_v });
                                }
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (aty == .i64_t or aty == .i32_t) 1 else 0 });
                            }
                            if (std.mem.eql(u8, mname, "isInteger")) {
                                if (aty == .i64_t or aty == .i32_t) {
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
                                }
                                if (aty == .f64_t) {
                                    const abs_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = av });
                                    const inf_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.inf(f64) });
                                    const is_fin = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = abs_v, .b = inf_v });
                                    const tr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_trunc, .ty = .f64_t, .a = av });
                                    const eq_tr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = tr, .b = av });
                                    const f_val = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .bool_t, .a = is_fin, .b = eq_tr, .c = f_val });
                                }
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                            }
                            if (std.mem.eql(u8, mname, "isSafeInteger")) {
                                if (aty == .i64_t or aty == .i32_t) {
                                    const max_safe = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 9007199254740991 });
                                    const min_safe = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -9007199254740991 });
                                    const ge_min = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = av, .b = min_safe });
                                    const le_max = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_le, .ty = .bool_t, .a = av, .b = max_safe });
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_and, .ty = .bool_t, .a = ge_min, .b = le_max });
                                }
                                if (aty == .f64_t) {
                                    const abs_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = av });
                                    const max_f = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 9007199254740991.0 });
                                    const in_range = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_le, .ty = .bool_t, .a = abs_v, .b = max_f });
                                    const tr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_trunc, .ty = .f64_t, .a = av });
                                    const eq_tr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = tr, .b = av });
                                    const f_val = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .bool_t, .a = in_range, .b = eq_tr, .c = f_val });
                                }
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                            }
                        }
                        if (std.mem.eql(u8, oname, "String") and (std.mem.eql(u8, mname, "fromCharCode") or std.mem.eql(u8, mname, "fromCodePoint"))) {
                            if (lowered_args.items.len == 0) {
                                const esid = try self.ctx.module_ir.addString("");
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = esid });
                            }
                            const cc_sym = if (std.mem.eql(u8, mname, "fromCodePoint")) "__home_rt_str_from_code_point" else "__home_rt_str_from_char_code";
                            var acc_s: ?ir.ValueId = null;
                            for (lowered_args.items) |raw_c| {
                                var cv = raw_c;
                                if (self.f.insts.items[cv].ty == .f64_t) {
                                    cv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = cv });
                                }
                                const sp = try self.f.emitCallArgs(&.{cv});
                                const ch = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol(cc_sym), .args_start = sp.start, .args_len = sp.len });
                                acc_s = if (acc_s) |prev|
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = prev, .b = ch })
                                else
                                    ch;
                            }
                            return acc_s.?;
                        }
                        if (std.mem.eql(u8, oname, "Array")) {
                            if (std.mem.eql(u8, mname, "isArray") and lowered_args.items.len >= 1) {
                                const is_arr = self.f.insts.items[lowered_args.items[0]].ty == .js_array_t and self.typedKind(lowered_args.items[0]) == null;
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (is_arr) 1 else 0 });
                            }
                            if (std.mem.eql(u8, mname, "of")) {
                                var has_str = false;
                                var has_f64 = false;
                                for (lowered_args.items) |a| {
                                    const at = self.f.insts.items[a].ty;
                                    if (at == .js_string_t) has_str = true;
                                    if (at == .f64_t) has_f64 = true;
                                }
                                const ety: ir.ValType = if (has_str) .js_string_t else if (has_f64) .f64_t else .i64_t;
                                const arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = @intCast(@max(lowered_args.items.len, 8)) });
                                try self.array_elem_types.put(arr, ety);
                                for (lowered_args.items) |raw_a| {
                                    var av = raw_a;
                                    if (ety == .f64_t and self.f.insts.items[av].ty == .i64_t) {
                                        av = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = av });
                                    }
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = av });
                                }
                                return arr;
                            }
                            if (std.mem.eql(u8, mname, "from") and lowered_args.items.len >= 1) {
                                const src = lowered_args.items[0];
                                const sty = self.f.insts.items[src].ty;
                                if (sty == .js_array_t) {
                                    const ety = self.array_elem_types.get(src) orelse .i64_t;
                                    const sp = try self.f.emitCallArgs(&.{src});
                                    const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp.start, .args_len = sp.len });
                                    try self.array_elem_types.put(res, ety);
                                    return res;
                                }
                                if (sty == .js_string_t) {
                                    const empty_sid = try self.ctx.module_ir.addString("");
                                    const empty_s = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = empty_sid });
                                    const sp = try self.f.emitCallArgs(&.{ src, empty_s });
                                    const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_str_split"), .args_start = sp.start, .args_len = sp.len });
                                    try self.array_elem_types.put(res, .js_string_t);
                                    return res;
                                }
                                if (sty == .raw_ptr_t and self.map_val_types.contains(src)) {
                                    const kty = self.map_key_types.get(src) orelse .i64_t;
                                    const sp = try self.f.emitCallArgs(&.{src});
                                    const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp.start, .args_len = sp.len });
                                    try self.array_elem_types.put(res, kty);
                                    return res;
                                }
                            }
                        }
                        if (std.mem.eql(u8, oname, "ArrayBuffer") and std.mem.eql(u8, mname, "isView") and lowered_args.items.len >= 1) {
                            const av = lowered_args.items[0];
                            const is_v = self.dv_vals.contains(av) or self.f.insts.items[av].ty == .js_array_t;
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (is_v) 1 else 0 });
                        }
                        if (std.mem.eql(u8, oname, "Uint8Array") and lowered_args.items.len >= 1) {
                            if (std.mem.eql(u8, mname, "fromHex")) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_u8_from_hex"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "fromBase64")) {
                                var url_safe: i64 = 0;
                                if (args_hir.len >= 2 and self.hir.kindOf(args_hir[1]) == .object_literal) {
                                    const ol = hir_mod.objectLiteralOf(self.hir, args_hir[1]);
                                    for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                                        if (self.hir.kindOf(pid) != .object_property) continue;
                                        const op = hir_mod.objectPropertyOf(self.hir, pid);
                                        if (identText(self.hir, self.sint, op.key)) |kn| {
                                            if (std.mem.eql(u8, kn, "alphabet") and self.hir.kindOf(op.value) == .literal_string) {
                                                const av_s = self.sint.get(hir_mod.literalStringOf(self.hir, op.value).value);
                                                if (std.mem.eql(u8, av_s, "base64url")) url_safe = 1;
                                            }
                                        }
                                    }
                                }
                                const uv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = url_safe });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], uv });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_u8_from_base64"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                return res;
                            }
                        }
                        if (std.mem.eql(u8, oname, "URL") and lowered_args.items.len >= 1) {
                            if (std.mem.eql(u8, mname, "canParse")) {
                                const base_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], base_v });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_url_can_parse"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "parse")) {
                                const base_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], base_v });
                                const u_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_url_try_parse"), .args_start = sp.start, .args_len = sp.len });
                                try self.url_vals.put(u_v, {});
                                return u_v;
                            }
                        }
                        // Node.js `Buffer` static APIs (`from`, `alloc`, `allocUnsafe`, `byteLength`, `concat`, `compare`, `isBuffer`)!
                        if (std.mem.eql(u8, oname, "Buffer") and lowered_args.items.len >= 1) {
                            if (std.mem.eql(u8, mname, "compare") and lowered_args.items.len >= 2) {
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], lowered_args.items[1] });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_compare"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "isBuffer")) {
                                const is_b = self.buf_vals.contains(lowered_args.items[0]);
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (is_b) 1 else 0 });
                            }
                            if (std.mem.eql(u8, mname, "byteLength")) {
                                const av = lowered_args.items[0];
                                if (self.f.insts.items[av].ty == .js_string_t) {
                                    var enc_id: i64 = 0; // 0=utf8, 1=latin1/ascii, 2=utf16le/ucs2, 3=hex, 4=base64/base64url
                                    if (args_hir.len >= 2 and self.hir.kindOf(args_hir[1]) == .literal_string) {
                                        const e_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[1]).value);
                                        if (std.ascii.eqlIgnoreCase(e_s, "latin1") or std.ascii.eqlIgnoreCase(e_s, "ascii") or std.ascii.eqlIgnoreCase(e_s, "binary"))
                                            enc_id = 1
                                        else if (std.ascii.eqlIgnoreCase(e_s, "utf16le") or std.ascii.eqlIgnoreCase(e_s, "utf-16le") or std.ascii.eqlIgnoreCase(e_s, "ucs2") or std.ascii.eqlIgnoreCase(e_s, "ucs-2"))
                                            enc_id = 2
                                        else if (std.ascii.eqlIgnoreCase(e_s, "hex"))
                                            enc_id = 3
                                        else if (std.ascii.eqlIgnoreCase(e_s, "base64") or std.ascii.eqlIgnoreCase(e_s, "base64url"))
                                            enc_id = 4;
                                    }
                                    const enc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = enc_id });
                                    const sp = try self.f.emitCallArgs(&.{ av, enc_v });
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_byte_length"), .args_start = sp.start, .args_len = sp.len });
                                }
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = av });
                            }
                            if (std.mem.eql(u8, mname, "alloc") or std.mem.eql(u8, mname, "allocUnsafe") or std.mem.eql(u8, mname, "allocUnsafeSlow")) {
                                var len_v = lowered_args.items[0];
                                if (self.f.insts.items[len_v].ty == .f64_t) {
                                    len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = len_v });
                                }
                                var fill_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[fill_v].ty == .f64_t) {
                                    fill_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = fill_v });
                                }
                                const sp = try self.f.emitCallArgs(&.{ len_v, fill_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_buf_alloc"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "concat")) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_buf_concat"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "from")) {
                                const src_v = lowered_args.items[0];
                                const sty = self.f.insts.items[src_v].ty;
                                const res: ir.ValueId = if (sty == .js_string_t) blk_bf: {
                                    var enc_kind: u8 = 0; // 0=utf8, 1=hex, 2=base64, 3=base64url
                                    if (args_hir.len >= 2 and self.hir.kindOf(args_hir[1]) == .literal_string) {
                                        const enc_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[1]).value);
                                        if (std.ascii.eqlIgnoreCase(enc_s, "hex")) {
                                            enc_kind = 1;
                                        } else if (std.ascii.eqlIgnoreCase(enc_s, "base64")) {
                                            enc_kind = 2;
                                        } else if (std.ascii.eqlIgnoreCase(enc_s, "base64url")) {
                                            enc_kind = 3;
                                        }
                                    }
                                    if (enc_kind == 1) {
                                        const sp = try self.f.emitCallArgs(&.{src_v});
                                        break :blk_bf try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_u8_from_hex"), .args_start = sp.start, .args_len = sp.len });
                                    }
                                    if (enc_kind == 2 or enc_kind == 3) {
                                        const uv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (enc_kind == 3) 1 else 0 });
                                        const sp = try self.f.emitCallArgs(&.{ src_v, uv });
                                        break :blk_bf try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_u8_from_base64"), .args_start = sp.start, .args_len = sp.len });
                                    }
                                    const sp = try self.f.emitCallArgs(&.{src_v});
                                    break :blk_bf try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_utf8_encode"), .args_start = sp.start, .args_len = sp.len });
                                } else if (self.ab_vals.contains(src_v)) blk_ab: {
                                    const sp = try self.f.emitCallArgs(&.{src_v});
                                    break :blk_ab try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_buf_from_ab"), .args_start = sp.start, .args_len = sp.len });
                                } else blk_ba: {
                                    const sp = try self.f.emitCallArgs(&.{src_v});
                                    break :blk_ba try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp.start, .args_len = sp.len });
                                };
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                        }
                        if (std.mem.eql(u8, oname, "RegExp") and std.mem.eql(u8, mname, "escape") and lowered_args.items.len >= 1) {
                            const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_regex_escape"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, oname, "Date")) {
                            if (std.mem.eql(u8, mname, "now")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_date_now") });
                            }
                            if (std.mem.eql(u8, mname, "UTC") and lowered_args.items.len >= 1) {
                                return self.emitDateUtcCall(lowered_args.items);
                            }
                            if (std.mem.eql(u8, mname, "parse") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_date_parse"), .args_start = sp.start, .args_len = sp.len });
                            }
                        }
                        if (std.mem.eql(u8, oname, "path")) {
                            if (std.mem.eql(u8, mname, "join")) {
                                const cap_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(@max(lowered_args.items.len, 1)) });
                                const seg_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .a = cap_v });
                                for (lowered_args.items) |sv| {
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = seg_arr, .b = sv });
                                }
                                const sp = try self.f.emitCallArgs(&.{seg_arr});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_path_join"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "normalize") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_path_normalize"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "basename") and lowered_args.items.len >= 1) {
                                const ext_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], ext_v });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_path_basename"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "dirname") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_path_dirname"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "extname") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_path_extname"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "isAbsolute") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_path_is_absolute"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "resolve")) {
                                const cap_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(@max(lowered_args.items.len, 1)) });
                                const seg_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .a = cap_v });
                                for (lowered_args.items) |sv| {
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = seg_arr, .b = sv });
                                }
                                const sp = try self.f.emitCallArgs(&.{seg_arr});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_path_resolve"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "relative") and lowered_args.items.len >= 2) {
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], lowered_args.items[1] });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_path_relative"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "parse") and lowered_args.items.len >= 1) {
                                const sid: sema_mod.ShapeId = @intCast(self.sema.shapes.items.len + self.ctx.dyn_shapes.items.len + 1);
                                var shape = sema_mod.InferredShape{
                                    .id = sid,
                                    .name = try std.fmt.allocPrint(self.allocator, "__path_parsed_{d}", .{sid}),
                                    .module_id = self.mod.id,
                                    .is_class = false,
                                    .is_sealed = true,
                                };
                                errdefer shape.deinit(self.allocator);
                                const part_names = [_][]const u8{ "root", "dir", "base", "ext", "name" };
                                for (part_names, 0..) |pn, pi| {
                                    try shape.fields.append(self.allocator, .{
                                        .name = try self.allocator.dupe(u8, pn),
                                        .kind = .js_string,
                                        .slot_index = @intCast(pi),
                                    });
                                }
                                try self.ctx.dyn_shapes.append(self.allocator, shape);
                                const obj = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .alloc_aot_obj,
                                    .ty = .aot_obj_t,
                                    .shape_id = sid,
                                    .imm_i64 = 5,
                                });
                                try self.val_shapes.put(obj, sid);
                                for (0..5) |pi| {
                                    const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(pi) });
                                    const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], kv });
                                    const pv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_path_parse_part"), .args_start = sp.start, .args_len = sp.len });
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = obj, .b = pv, .shape_id = sid, .slot_index = @intCast(pi) });
                                }
                                return obj;
                            }
                            if (std.mem.eql(u8, mname, "format") and lowered_args.items.len >= 1) {
                                const obj_v = lowered_args.items[0];
                                const null_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                var parts = [5]ir.ValueId{ null_v, null_v, null_v, null_v, null_v };
                                const fnames = [_][]const u8{ "dir", "root", "base", "name", "ext" };
                                if (self.shapeOfValue(args_hir[0], obj_v)) |sid| {
                                    if (self.ctx.getShape(sid)) |sh| {
                                        for (fnames, 0..) |fnm, fi| {
                                            if (sh.findFieldSlot(fnm)) |slot| {
                                                parts[fi] = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_field, .ty = .js_string_t, .a = obj_v, .shape_id = sid, .slot_index = slot });
                                            }
                                        }
                                    }
                                }
                                const sp = try self.f.emitCallArgs(&parts);
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_path_format"), .args_start = sp.start, .args_len = sp.len });
                            }
                        }
                        if (std.mem.eql(u8, oname, "os")) {
                            if (std.mem.eql(u8, mname, "platform")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_process_platform") });
                            }
                            if (std.mem.eql(u8, mname, "arch")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_process_arch") });
                            }
                            if (std.mem.eql(u8, mname, "homedir")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_os_homedir") });
                            }
                            if (std.mem.eql(u8, mname, "tmpdir")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_os_tmpdir") });
                            }
                            if (std.mem.eql(u8, mname, "hostname")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_os_hostname") });
                            }
                            if (std.mem.eql(u8, mname, "availableParallelism")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_os_parallelism") });
                            }
                            if (std.mem.eql(u8, mname, "endianness")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_os_endianness") });
                            }
                            if (std.mem.eql(u8, mname, "type")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_os_type") });
                            }
                            if (std.mem.eql(u8, mname, "totalmem")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_os_totalmem") });
                            }
                            if (std.mem.eql(u8, mname, "freemem")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_os_freemem") });
                            }
                            if (std.mem.eql(u8, mname, "release")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_os_release") });
                            }
                            if (std.mem.eql(u8, mname, "machine")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_os_machine") });
                            }
                            if (std.mem.eql(u8, mname, "uptime")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_os_uptime") });
                            }
                            if (std.mem.eql(u8, mname, "version")) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_os_version") });
                            }
                            if (std.mem.eql(u8, mname, "loadavg")) {
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_os_loadavg") });
                                try self.array_elem_types.put(res, .f64_t);
                                return res;
                            }
                        }
                        if (std.mem.eql(u8, oname, "querystring") and lowered_args.items.len >= 1) {
                            if (std.mem.eql(u8, mname, "escape")) {
                                const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], c1 });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_uri_encode"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "unescape")) {
                                const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], c1 });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_uri_decode"), .args_start = sp.start, .args_len = sp.len });
                            }
                        }
                        if (std.mem.eql(u8, oname, "util") and std.mem.eql(u8, mname, "stripVTControlCharacters") and lowered_args.items.len >= 1) {
                            const sp_vt = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_util_strip_vt"), .args_start = sp_vt.start, .args_len = sp_vt.len });
                        }
                        if (std.mem.eql(u8, oname, "util") and std.mem.eql(u8, mname, "format") and lowered_args.items.len >= 1) {
                            const fmt_v = lowered_args.items[0];
                            const cap_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(@max(lowered_args.items.len - 1, 1)) });
                            const sp_n = try self.f.emitCallArgs(&.{cap_v});
                            const args_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_new"), .args_start = sp_n.start, .args_len = sp_n.len });
                            for (lowered_args.items[1..]) |av| {
                                const aty = self.f.insts.items[av].ty;
                                const sv: ir.ValueId = if (aty == .js_string_t)
                                    av
                                else blk_s: {
                                    const csym = if (aty == .f64_t) "__home_rt_f64_to_str" else if (aty == .bool_t) "__home_rt_bool_to_str" else "__home_rt_i64_to_str";
                                    const sp_c = try self.f.emitCallArgs(&.{av});
                                    break :blk_s try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol(csym), .args_start = sp_c.start, .args_len = sp_c.len });
                                };
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = args_arr, .b = sv });
                            }
                            const sp_f = try self.f.emitCallArgs(&.{ fmt_v, args_arr });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_util_format"), .args_start = sp_f.start, .args_len = sp_f.len });
                        }
                        if (std.mem.eql(u8, oname, "assert")) {
                            const is_eq = std.mem.eql(u8, mname, "strictEqual") or std.mem.eql(u8, mname, "equal");
                            const is_ne = std.mem.eql(u8, mname, "notStrictEqual") or std.mem.eql(u8, mname, "notEqual");
                            const is_ok = std.mem.eql(u8, mname, "ok");
                            if ((is_ok and lowered_args.items.len >= 1) or ((is_eq or is_ne) and lowered_args.items.len >= 2)) {
                                const passed: ir.ValueId = if (is_ok) blk_ok: {
                                    const av = lowered_args.items[0];
                                    const aty = self.f.insts.items[av].ty;
                                    if (aty == .bool_t) break :blk_ok av;
                                    if (aty == .f64_t) {
                                        const zf = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 });
                                        break :blk_ok try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = av, .b = zf });
                                    }
                                    if (aty == .js_string_t) {
                                        const sl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = av });
                                        const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                        break :blk_ok try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = sl, .b = z0 });
                                    }
                                    const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                    break :blk_ok try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = av, .b = z0 });
                                } else blk_eq: {
                                    var av = lowered_args.items[0];
                                    var bv = lowered_args.items[1];
                                    const aty = self.f.insts.items[av].ty;
                                    const bty = self.f.insts.items[bv].ty;
                                    if (aty == .js_string_t and bty == .js_string_t) {
                                        const eq_s = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = av, .b = bv });
                                        if (is_ne) {
                                            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                            break :blk_eq try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = eq_s, .b = z0 });
                                        }
                                        break :blk_eq eq_s;
                                    }
                                    if (aty == .f64_t and bty == .i64_t) bv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = bv });
                                    if (bty == .f64_t and aty == .i64_t) av = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = av });
                                    break :blk_eq try self.f.emit(self.cur_block, .{
                                        .id = 0,
                                        .op = if (is_ne) .cmp_ne else .cmp_eq,
                                        .ty = .bool_t,
                                        .a = av,
                                        .b = bv,
                                    });
                                };
                                const ok_bb = try self.f.addBlock();
                                const fail_bb = try self.f.addBlock();
                                self.f.blocks.items[fail_bb].is_cold = true;
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = passed, .target_block = ok_bb, .else_block = fail_bb });
                                self.cur_block = fail_bb;
                                const err_c = try self.f.emit(fail_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -3 });
                                const err_nb = try self.boxToNanbox(err_c);
                                _ = try self.f.emit(fail_bb, .{ .id = 0, .op = .throw_exc, .ty = .void_t, .a = err_nb, .catch_block = self.active_catch_block });
                                self.cur_block = ok_bb;
                                return self.f.emit(ok_bb, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                        }
                        if (std.mem.eql(u8, oname, "fs")) {
                            if (std.mem.eql(u8, mname, "existsSync") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_fs_exists"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if ((std.mem.eql(u8, mname, "writeFileSync") or std.mem.eql(u8, mname, "appendFileSync")) and lowered_args.items.len >= 2) {
                                const app_v = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .const_i64,
                                    .ty = .i64_t,
                                    .imm_i64 = if (std.mem.eql(u8, mname, "appendFileSync")) 1 else 0,
                                });
                                const data_v = lowered_args.items[1];
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], data_v, app_v });
                                const sym = if (self.f.insts.items[data_v].ty == .js_array_t) "__home_rt_fs_write_buf" else "__home_rt_fs_write_str";
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "readFileSync") and lowered_args.items.len >= 1) {
                                var want_str = false;
                                if (lowered_args.items.len >= 2 and self.f.insts.items[lowered_args.items[1]].ty == .js_string_t) {
                                    want_str = true;
                                } else if (args_hir.len >= 2 and self.hir.kindOf(args_hir[1]) == .object_literal) {
                                    const ol = hir_mod.objectLiteralOf(self.hir, args_hir[1]);
                                    for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                                        if (self.hir.kindOf(pid) != .object_property) continue;
                                        const op = hir_mod.objectPropertyOf(self.hir, pid);
                                        if (identText(self.hir, self.sint, op.key)) |kn| {
                                            if (std.mem.eql(u8, kn, "encoding") and self.hir.kindOf(op.value) == .literal_string) {
                                                want_str = true;
                                            }
                                        }
                                    }
                                }
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                if (want_str) {
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_fs_read_str"), .args_start = sp.start, .args_len = sp.len });
                                }
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_fs_read_buf"), .args_start = sp.start, .args_len = sp.len });
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "mkdirSync") and lowered_args.items.len >= 1) {
                                var rec_i: i64 = 0;
                                if (args_hir.len >= 2 and self.hir.kindOf(args_hir[1]) == .object_literal) {
                                    const ol = hir_mod.objectLiteralOf(self.hir, args_hir[1]);
                                    for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                                        if (self.hir.kindOf(pid) != .object_property) continue;
                                        const op = hir_mod.objectPropertyOf(self.hir, pid);
                                        if (identText(self.hir, self.sint, op.key)) |kn| {
                                            if (std.mem.eql(u8, kn, "recursive") and self.hir.kindOf(op.value) == .literal_bool) {
                                                if (hir_mod.literalBoolOf(self.hir, op.value)) rec_i = 1;
                                            }
                                        }
                                    }
                                }
                                const rv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = rec_i });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], rv });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_fs_mkdir"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "unlinkSync") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_fs_unlink"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "rmSync") and lowered_args.items.len >= 1) {
                                var rec = false;
                                if (args_hir.len >= 2 and self.hir.kindOf(args_hir[1]) == .object_literal) {
                                    const ol = hir_mod.objectLiteralOf(self.hir, args_hir[1]);
                                    for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                                        if (self.hir.kindOf(pid) != .object_property) continue;
                                        const op = hir_mod.objectPropertyOf(self.hir, pid);
                                        if (identText(self.hir, self.sint, op.key)) |kn| {
                                            if (std.mem.eql(u8, kn, "recursive") and self.hir.kindOf(op.value) == .literal_bool) {
                                                if (hir_mod.literalBoolOf(self.hir, op.value)) rec = true;
                                            }
                                        }
                                    }
                                }
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                const sym = if (rec) "__home_rt_fs_rm_recursive" else "__home_rt_fs_unlink";
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "rmdirSync") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_fs_rmdir"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if ((std.mem.eql(u8, mname, "statSync") or std.mem.eql(u8, mname, "lstatSync")) and lowered_args.items.len >= 1) {
                                const ls_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, mname, "lstatSync")) 1 else 0 });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], ls_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_fs_stat_obj"), .args_start = sp.start, .args_len = sp.len });
                                try self.stat_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "realpathSync") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_fs_realpath"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "mkdtempSync") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_fs_mkdtemp"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "renameSync") and lowered_args.items.len >= 2) {
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], lowered_args.items[1] });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_fs_rename"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "copyFileSync") and lowered_args.items.len >= 2) {
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], lowered_args.items[1] });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_fs_copy_file"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "readdirSync") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_fs_readdir"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .js_string_t);
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "symlinkSync") and lowered_args.items.len >= 2) {
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], lowered_args.items[1] });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_fs_symlink"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "readlinkSync") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_fs_readlink"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "chmodSync") and lowered_args.items.len >= 2) {
                                var mode_v = lowered_args.items[1];
                                if (self.f.insts.items[mode_v].ty == .f64_t) {
                                    mode_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = mode_v });
                                }
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], mode_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_fs_chmod"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "truncateSync") and lowered_args.items.len >= 1) {
                                var len_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[len_v].ty == .f64_t) {
                                    len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = len_v });
                                }
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], len_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_fs_truncate"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "accessSync") and lowered_args.items.len >= 1) {
                                var mode_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[mode_v].ty == .f64_t) {
                                    mode_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = mode_v });
                                }
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], mode_v });
                                const rc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_fs_access"), .args_start = sp.start, .args_len = sp.len });
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const is_err = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = rc, .b = z0 });
                                const err_bb = try self.f.addBlock();
                                self.f.blocks.items[err_bb].is_cold = true;
                                const ok_bb = try self.f.addBlock();
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = is_err, .target_block = err_bb, .else_block = ok_bb });
                                self.cur_block = err_bb;
                                const err_code = try self.f.emit(err_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -2 });
                                const err_nb = try self.boxToNanbox(err_code);
                                _ = try self.f.emit(err_bb, .{ .id = 0, .op = .throw_exc, .ty = .void_t, .a = err_nb, .catch_block = self.active_catch_block });
                                self.cur_block = ok_bb;
                                return self.f.emit(ok_bb, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "utimesSync") and lowered_args.items.len >= 3) {
                                const at_v = try self.toF64(lowered_args.items[1]);
                                const mt_v = try self.toF64(lowered_args.items[2]);
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], at_v, mt_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_fs_utimes"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                        }
                        if (std.mem.eql(u8, oname, "zlib") and lowered_args.items.len >= 1) {
                            if (std.mem.eql(u8, mname, "crc32")) {
                                const data_v = lowered_args.items[0];
                                const has_init: i64 = if (lowered_args.items.len >= 2) 1 else 0;
                                var init_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[init_v].ty == .f64_t) {
                                    init_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = init_v });
                                }
                                const hi_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = has_init });
                                const sym = if (self.f.insts.items[data_v].ty == .js_array_t) "__home_rt_zlib_crc32_buf" else "__home_rt_zlib_crc32_str";
                                const sp = try self.f.emitCallArgs(&.{ data_v, init_v, hi_v });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                            }
                            const comp_kind: ?i64 = if (std.mem.eql(u8, mname, "gzipSync"))
                                0
                            else if (std.mem.eql(u8, mname, "deflateSync"))
                                1
                            else if (std.mem.eql(u8, mname, "deflateRawSync"))
                                2
                            else
                                null;
                            if (comp_kind) |ck| {
                                const data_v = lowered_args.items[0];
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = ck });
                                const sym = if (self.f.insts.items[data_v].ty == .js_array_t) "__home_rt_zlib_compress_buf" else "__home_rt_zlib_compress_str";
                                const sp = try self.f.emitCallArgs(&.{ data_v, kv });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            const decomp_kind: ?i64 = if (std.mem.eql(u8, mname, "gunzipSync"))
                                0
                            else if (std.mem.eql(u8, mname, "inflateSync"))
                                1
                            else if (std.mem.eql(u8, mname, "inflateRawSync"))
                                2
                            else
                                null;
                            if (decomp_kind) |dk| {
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = dk });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], kv });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_zlib_decompress_buf"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                        }
                        if (std.mem.eql(u8, oname, "performance") and std.mem.eql(u8, mname, "now")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_perf_now") });
                        }
                        if (std.mem.eql(u8, oname, "Object")) {
                            if (std.mem.eql(u8, mname, "is") and lowered_args.items.len >= 2) {
                                const av = lowered_args.items[0];
                                const bv = lowered_args.items[1];
                                const aty = self.f.insts.items[av].ty;
                                const bty = self.f.insts.items[bv].ty;
                                if (aty == .f64_t or bty == .f64_t) {
                                    const fa = try self.toF64(av);
                                    const fb = try self.toF64(bv);
                                    const sp = try self.f.emitCallArgs(&.{ fa, fb });
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_object_is_f64"), .args_start = sp.start, .args_len = sp.len });
                                }
                                if (aty == .js_string_t and bty == .js_string_t) {
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_eq, .ty = .bool_t, .a = av, .b = bv });
                                }
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = av, .b = bv });
                            }
                            if (std.mem.eql(u8, mname, "hasOwn") and lowered_args.items.len >= 2) {
                                var has = false;
                                if (self.shapeOfValue(args_hir[0], lowered_args.items[0])) |sid| {
                                    if (self.ctx.getShape(sid)) |shape| {
                                        if (self.hir.kindOf(args_hir[1]) == .literal_string) {
                                            const raw_k = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[1]).value);
                                            const ck = try cookStringLiteral(self.allocator, raw_k);
                                            defer ck.deinit(self.allocator);
                                            has = shape.findFieldSlot(ck.text) != null;
                                        }
                                    }
                                }
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (has) 1 else 0 });
                            }
                            if (std.mem.eql(u8, mname, "freeze") and lowered_args.items.len >= 1) {
                                const av = lowered_args.items[0];
                                try self.frozen_vals.put(av, {});
                                try self.sealed_vals.put(av, {});
                                return av;
                            }
                            if ((std.mem.eql(u8, mname, "seal") or std.mem.eql(u8, mname, "preventExtensions")) and lowered_args.items.len >= 1) {
                                const av = lowered_args.items[0];
                                try self.sealed_vals.put(av, {});
                                return av;
                            }
                            if ((std.mem.eql(u8, mname, "isFrozen") or std.mem.eql(u8, mname, "isSealed") or std.mem.eql(u8, mname, "isExtensible")) and lowered_args.items.len >= 1) {
                                const av = lowered_args.items[0];
                                const aty = self.f.insts.items[av].ty;
                                const is_prim = (aty == .i64_t or aty == .i32_t or aty == .f64_t or aty == .bool_t or aty == .js_string_t);
                                const res_b: bool = if (std.mem.eql(u8, mname, "isFrozen"))
                                    (is_prim or self.frozen_vals.contains(av))
                                else if (std.mem.eql(u8, mname, "isSealed"))
                                    (is_prim or self.sealed_vals.contains(av) or self.frozen_vals.contains(av))
                                else
                                    (!is_prim and !self.sealed_vals.contains(av) and !self.frozen_vals.contains(av));
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (res_b) 1 else 0 });
                            }
                            if ((std.mem.eql(u8, mname, "keys") or std.mem.eql(u8, mname, "getOwnPropertyNames")) and lowered_args.items.len >= 1) {
                                return self.emitObjectKeys(args_hir[0], lowered_args.items[0]);
                            }
                            if (std.mem.eql(u8, mname, "values") and lowered_args.items.len >= 1) {
                                return self.emitObjectValues(args_hir[0], lowered_args.items[0]);
                            }
                            if (std.mem.eql(u8, mname, "entries") and lowered_args.items.len >= 1) {
                                return self.emitObjectEntries(args_hir[0], lowered_args.items[0]);
                            }
                            if (std.mem.eql(u8, mname, "fromEntries") and args_hir.len >= 1) {
                                // `Object.fromEntries([["a", 1], ["b", 2]])` -> sealed dynamic-shape AOT object!
                                if (self.hir.kindOf(args_hir[0]) == .array_literal) {
                                    const al = hir_mod.arrayLiteralOf(self.hir, args_hir[0]);
                                    const pairs = self.hir.childSlice(al.elements_start, al.elements_len);
                                    const sid: sema_mod.ShapeId = @intCast(self.sema.shapes.items.len + self.ctx.dyn_shapes.items.len + 1);
                                    var shape = sema_mod.InferredShape{
                                        .id = sid,
                                        .name = try std.fmt.allocPrint(self.allocator, "__fromentries_{d}", .{sid}),
                                        .module_id = self.mod.id,
                                        .is_class = false,
                                        .is_sealed = true,
                                    };
                                    errdefer shape.deinit(self.allocator);
                                    var vals_list: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                                    defer vals_list.deinit(self.allocator);
                                    for (pairs) |pair_node| {
                                        if (self.hir.kindOf(pair_node) != .array_literal) continue;
                                        const pal = hir_mod.arrayLiteralOf(self.hir, pair_node);
                                        const pelems = self.hir.childSlice(pal.elements_start, pal.elements_len);
                                        if (pelems.len < 2 or self.hir.kindOf(pelems[0]) != .literal_string) continue;
                                        const raw_k = self.sint.get(hir_mod.literalStringOf(self.hir, pelems[0]).value);
                                        const ck = try cookStringLiteral(self.allocator, raw_k);
                                        defer ck.deinit(self.allocator);
                                        const vv = try self.lowerExpr(pelems[1]);
                                        const vty = self.f.insts.items[vv].ty;
                                        const fkind: aot_rt.compiled_shape.FieldKind = switch (vty) {
                                            .f64_t => .f64_val,
                                            .bool_t => .bool_val,
                                            .js_string_t => .js_string,
                                            .js_array_t => .js_array,
                                            .aot_obj_t => .aot_obj,
                                            else => .i64_val,
                                        };
                                        const slot_i: u16 = @intCast(shape.fields.items.len);
                                        try shape.fields.append(self.allocator, .{
                                            .name = try self.allocator.dupe(u8, ck.text),
                                            .kind = fkind,
                                            .slot_index = slot_i,
                                        });
                                        try vals_list.append(self.allocator, vv);
                                    }
                                    try self.ctx.dyn_shapes.append(self.allocator, shape);
                                    const obj = try self.f.emit(self.cur_block, .{
                                        .id = 0,
                                        .op = .alloc_aot_obj,
                                        .ty = .aot_obj_t,
                                        .shape_id = sid,
                                        .imm_i64 = @intCast(@max(vals_list.items.len, 1)),
                                    });
                                    try self.val_shapes.put(obj, sid);
                                    for (vals_list.items, 0..) |vv, si| {
                                        _ = try self.f.emit(self.cur_block, .{
                                            .id = 0,
                                            .op = .store_field,
                                            .ty = .void_t,
                                            .a = obj,
                                            .b = vv,
                                            .shape_id = sid,
                                            .slot_index = @intCast(si),
                                        });
                                    }
                                    return obj;
                                }
                            }
                            if (std.mem.eql(u8, mname, "assign") and lowered_args.items.len >= 1) {
                                const dst = lowered_args.items[0];
                                if (self.shapeOfValue(args_hir[0], dst)) |dsid| {
                                    if (self.ctx.getShape(dsid)) |dshape| {
                                        for (1..lowered_args.items.len) |si| {
                                            const src = lowered_args.items[si];
                                            if (self.shapeOfValue(args_hir[si], src)) |ssid| {
                                                if (self.ctx.getShape(ssid)) |sshape| {
                                                    for (sshape.fields.items) |sf| {
                                                        if (dshape.findFieldSlot(sf.name)) |dslot| {
                                                            const fty = fieldKindToValType(sf.kind);
                                                            const fv = try self.f.emit(self.cur_block, .{
                                                                .id = 0,
                                                                .op = .load_field,
                                                                .ty = fty,
                                                                .a = src,
                                                                .shape_id = ssid,
                                                                .slot_index = sf.slot_index,
                                                            });
                                                            const store_v = try self.coerceToFieldKind(fv, dshape.findFieldKind(sf.name) orelse .i64_val);
                                                            _ = try self.f.emit(self.cur_block, .{
                                                                .id = 0,
                                                                .op = .store_field,
                                                                .ty = .void_t,
                                                                .a = dst,
                                                                .b = store_v,
                                                                .shape_id = dsid,
                                                                .slot_index = dslot,
                                                            });
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                                return dst;
                            }
                        }
                        if (std.mem.eql(u8, oname, "JSON") and std.mem.eql(u8, mname, "stringify") and lowered_args.items.len >= 1) {
                            const av = lowered_args.items[0];
                            if (self.f.insts.items[av].ty == .nanbox_t) {
                                return self.lowerJsonStringifyVal(try self.printable(av, try self.typeOf(args_hir[0])), null, null, 0);
                            }
                            return self.lowerJsonStringifyVal(av, self.shapeOfValue(args_hir[0], av), null, 0);
                        }
                        if (std.mem.eql(u8, oname, "JSON") and std.mem.eql(u8, mname, "parse") and lowered_args.items.len >= 1) {
                            const sv = lowered_args.items[0];
                            if (self.hir.kindOf(args_hir[0]) == .literal_string) {
                                const raw_j = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value);
                                const ck = try cookStringLiteral(self.allocator, raw_j);
                                defer ck.deinit(self.allocator);
                                const trimmed = std.mem.trim(u8, ck.text, " \t\n\r");
                                if (trimmed.len > 0 and trimmed[0] == '"') {
                                    const sp = try self.f.emitCallArgs(&.{sv});
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_json_parse_str"), .args_start = sp.start, .args_len = sp.len });
                                }
                                if (trimmed.len > 0 and trimmed[0] == '[') {
                                    const inner = std.mem.trimStart(u8, trimmed[1..], " \t\n\r");
                                    const is_str_arr = inner.len > 0 and inner[0] == '"';
                                    const is_flt_arr = !is_str_arr and (std.mem.indexOfAny(u8, trimmed, ".eE") != null);
                                    const sp = try self.f.emitCallArgs(&.{sv});
                                    const parse_sym = if (is_str_arr)
                                        "__home_rt_json_parse_arr_str"
                                    else if (is_flt_arr)
                                        "__home_rt_json_parse_arr_f64"
                                    else
                                        "__home_rt_json_parse_arr_i64";
                                    const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol(parse_sym), .args_start = sp.start, .args_len = sp.len });
                                    try self.array_elem_types.put(res, if (is_str_arr) .js_string_t else if (is_flt_arr) .f64_t else .i64_t);
                                    return res;
                                }
                                if (std.mem.eql(u8, trimmed, "true") or std.mem.eql(u8, trimmed, "false")) {
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (trimmed[0] == 't') 1 else 0 });
                                }
                            }
                            const sp = try self.f.emitCallArgs(&.{sv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .nanbox_t, .symbol = try self.f.internSymbol("__home_rt_json_parse_any"), .args_start = sp.start, .args_len = sp.len });
                        }
                        // Static class method call: `ClassName.method(...)`!
                        if (self.ctx.class_static_methods.count() > 0) {
                            const skey = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ oname, mname });
                            defer self.allocator.free(skey);
                            if (self.ctx.class_static_methods.get(skey)) |static_sym| {
                                try self.fillDefaults(static_sym, &lowered_args, args_hir, false);
                                try self.coerceCallArgs(static_sym, lowered_args.items);
                                const sp = try self.f.emitCallArgs(lowered_args.items);
                                const rty = self.ctx.fn_return_types.get(static_sym) orelse .i64_t;
                                const call_v = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .call_static,
                                    .ty = rty,
                                    .symbol = try self.f.internSymbol(static_sym),
                                    .args_start = sp.start,
                                    .args_len = sp.len,
                                    .catch_block = self.active_catch_block,
                                });
                                if (self.ctx.fn_return_shapes.get(static_sym)) |rsid| try self.val_shapes.put(call_v, rsid);
                                return call_v;
                            }
                        }
                        // 2b. `super.method(...)` dispatch to parent class method!
                        if (std.mem.eql(u8, oname, "super")) {
                            if (self.class_name) |cname| {
                                if (self.sema.class_to_shape.get(cname)) |sid| {
                                    if (sid > 0 and sid <= self.sema.shapes.items.len) {
                                        if (self.sema.shapes.items[sid - 1].parent_shape) |psid| {
                                            if (try self.resolveMethodSymbol(psid, mname)) |m_sym_owned| {
                                                defer self.allocator.free(m_sym_owned);
                                                const this_v = self.env.get("this") orelse try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                                var m_args: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                                                defer m_args.deinit(self.allocator);
                                                try m_args.append(self.allocator, this_v);
                                                try m_args.appendSlice(self.allocator, lowered_args.items);
                                                try self.fillDefaults(m_sym_owned, &m_args, args_hir, true);
                                                try self.coerceCallArgs(m_sym_owned, m_args.items);
                                                const m_span = try self.f.emitCallArgs(m_args.items);
                                                const m_sym = try self.f.internSymbol(m_sym_owned);
                                                const rty = self.ctx.fn_return_types.get(m_sym_owned) orelse .i64_t;
                                                const call_v = try self.f.emit(self.cur_block, .{
                                                    .id = 0,
                                                    .op = .call_static,
                                                    .ty = rty,
                                                    .symbol = m_sym,
                                                    .args_start = m_span.start,
                                                    .args_len = m_span.len,
                                                    .catch_block = self.active_catch_block,
                                                });
                                                if (self.ctx.fn_return_shapes.get(m_sym_owned)) |rsid| {
                                                    try self.val_shapes.put(call_v, rsid);
                                                }
                                                return call_v;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // `process.hrtime.bigint()` -> monotonic nanoseconds (`i64_t` BigInt)
                    if (std.mem.eql(u8, mname, "bigint") and self.hir.kindOf(mp.object) == .member_access) {
                        const omp = hir_mod.memberOf(self.hir, mp.object);
                        if (std.mem.eql(u8, self.sint.get(omp.name), "hrtime")) {
                            if (objBindingName(self.hir, self.sint, omp.object)) |oname| {
                                if (std.mem.eql(u8, oname, "process")) {
                                    const ns_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_process_hrtime_ns") });
                                    try self.bigint_vals.put(ns_v, {});
                                    return ns_v;
                                }
                            }
                        }
                    }
                    // `util.types.isUint8Array/isArrayBuffer/isDate/isMap/isSet/isRegExp`
                    if (lowered_args.items.len >= 1 and self.hir.kindOf(mp.object) == .member_access) {
                        const omp = hir_mod.memberOf(self.hir, mp.object);
                        if (std.mem.eql(u8, self.sint.get(omp.name), "types")) {
                            if (objBindingName(self.hir, self.sint, omp.object)) |oname| {
                                if (std.mem.eql(u8, oname, "util")) {
                                    const av = lowered_args.items[0];
                                    const hit: ?bool = if (std.mem.eql(u8, mname, "isUint8Array"))
                                        self.buf_vals.contains(av)
                                    else if (std.mem.eql(u8, mname, "isArrayBuffer"))
                                        self.ab_vals.contains(av)
                                    else if (std.mem.eql(u8, mname, "isDate"))
                                        self.date_vals.contains(av)
                                    else if (std.mem.eql(u8, mname, "isMap"))
                                        self.map_val_types.contains(av)
                                    else if (std.mem.eql(u8, mname, "isSet"))
                                        self.set_vals.contains(av)
                                    else if (std.mem.eql(u8, mname, "isRegExp"))
                                        self.regex_ids.contains(av)
                                    else
                                        null;
                                    if (hit) |ok| {
                                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (ok) 1 else 0 });
                                    }
                                }
                            }
                        }
                    }

                    // 3. Date, RegExp, Map/Set, Array, & String built-in methods
                    const recv = try self.lowerObject(mp.object);
                    const recv_ty = self.f.insts.items[recv].ty;
                    if (self.stat_vals.contains(recv)) {
                        const stat_fk: ?i64 = if (std.mem.eql(u8, mname, "isFile"))
                            1
                        else if (std.mem.eql(u8, mname, "isDirectory"))
                            2
                        else if (std.mem.eql(u8, mname, "isSymbolicLink"))
                            3
                        else
                            null;
                        if (stat_fk) |fk| {
                            const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = fk });
                            const sp = try self.f.emitCallArgs(&.{ recv, kv });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_fs_stat_i64"), .args_start = sp.start, .args_len = sp.len });
                        }
                    }
                    if (self.hash_vals.contains(recv)) {
                        if (std.mem.eql(u8, mname, "update") and lowered_args.items.len >= 1) {
                            const dv = lowered_args.items[0];
                            const dty = self.f.insts.items[dv].ty;
                            if (dty == .js_array_t) {
                                const sp = try self.f.emitCallArgs(&.{ recv, dv });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_crypto_hash_update_buf"), .args_start = sp.start, .args_len = sp.len });
                                try self.hash_vals.put(res, {});
                                return res;
                            }
                            const sv = switch (dty) {
                                .js_string_t => dv,
                                .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_str, .ty = .js_string_t, .a = dv }),
                                .bool_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .bool_to_str, .ty = .js_string_t, .a = dv }),
                                else => try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = dv }),
                            };
                            const sp = try self.f.emitCallArgs(&.{ recv, sv });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_crypto_hash_update_str"), .args_start = sp.start, .args_len = sp.len });
                            try self.hash_vals.put(res, {});
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "digest")) {
                            if (lowered_args.items.len == 0) {
                                const sp = try self.f.emitCallArgs(&.{recv});
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_crypto_hash_digest_buf"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            var enc_code: i64 = 0;
                            if (self.hir.kindOf(args_hir[0]) == .literal_string) {
                                const enc_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value);
                                if (std.ascii.eqlIgnoreCase(enc_s, "base64")) {
                                    enc_code = 1;
                                } else if (std.ascii.eqlIgnoreCase(enc_s, "base64url")) {
                                    enc_code = 2;
                                }
                            }
                            const enc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = enc_code });
                            const sp = try self.f.emitCallArgs(&.{ recv, enc_v });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_crypto_hash_digest_fmt"), .args_start = sp.start, .args_len = sp.len });
                        }
                    }
                    if (self.aead_vals.contains(recv)) {
                        if (std.mem.eql(u8, mname, "setAAD") and lowered_args.items.len >= 1) {
                            const av = lowered_args.items[0];
                            const sym = if (self.f.insts.items[av].ty == .js_array_t) "__home_rt_crypto_aead_set_aad_buf" else "__home_rt_crypto_aead_set_aad_str";
                            const sp = try self.f.emitCallArgs(&.{ recv, av });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                            try self.aead_vals.put(res, {});
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "setAuthTag") and lowered_args.items.len >= 1) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_crypto_aead_set_tag"), .args_start = sp.start, .args_len = sp.len });
                            try self.aead_vals.put(res, {});
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "update") and lowered_args.items.len >= 1) {
                            const dv = lowered_args.items[0];
                            const sym = if (self.f.insts.items[dv].ty == .js_array_t) "__home_rt_crypto_aead_update_buf" else "__home_rt_crypto_aead_update_str";
                            const sp = try self.f.emitCallArgs(&.{ recv, dv });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, .i64_t);
                            try self.buf_vals.put(res, {});
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "final")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            const out_buf = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_crypto_aead_final"), .args_start = sp.start, .args_len = sp.len });
                            const sp_f = try self.f.emitCallArgs(&.{recv});
                            const failed = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_crypto_aead_failed"), .args_start = sp_f.start, .args_len = sp_f.len });
                            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const is_bad = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = failed, .b = z0 });
                            const err_bb = try self.f.addBlock();
                            self.f.blocks.items[err_bb].is_cold = true;
                            const ok_bb = try self.f.addBlock();
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = is_bad, .target_block = err_bb, .else_block = ok_bb });
                            self.cur_block = err_bb;
                            const err_c = try self.f.emit(err_bb, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -4 });
                            const err_nb = try self.boxToNanbox(err_c);
                            _ = try self.f.emit(err_bb, .{ .id = 0, .op = .throw_exc, .ty = .void_t, .a = err_nb, .catch_block = self.active_catch_block });
                            self.cur_block = ok_bb;
                            try self.array_elem_types.put(out_buf, .i64_t);
                            try self.buf_vals.put(out_buf, {});
                            return out_buf;
                        }
                        if (std.mem.eql(u8, mname, "getAuthTag")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_crypto_aead_get_tag"), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, .i64_t);
                            try self.buf_vals.put(res, {});
                            return res;
                        }
                    }
                    if (self.url_vals.contains(recv)) {
                        if (std.mem.eql(u8, mname, "toString") or std.mem.eql(u8, mname, "toJSON")) {
                            const f10 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
                            const sp = try self.f.emitCallArgs(&.{ recv, f10 });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_url_part"), .args_start = sp.start, .args_len = sp.len });
                        }
                    }
                    if (self.usp_vals.contains(recv)) {
                        if (std.mem.eql(u8, mname, "get") and lowered_args.items.len >= 1) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_usp_get"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "getAll") and lowered_args.items.len >= 1) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_usp_get_all"), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, .js_string_t);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "has") and lowered_args.items.len >= 1) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_usp_has"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "set") and lowered_args.items.len >= 2) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0], lowered_args.items[1] });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_usp_set"), .args_start = sp.start, .args_len = sp.len });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }
                        if (std.mem.eql(u8, mname, "append") and lowered_args.items.len >= 2) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0], lowered_args.items[1] });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_usp_append"), .args_start = sp.start, .args_len = sp.len });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }
                        if (std.mem.eql(u8, mname, "delete") and lowered_args.items.len >= 1) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_usp_delete"), .args_start = sp.start, .args_len = sp.len });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }
                        if (std.mem.eql(u8, mname, "sort")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_usp_sort"), .args_start = sp.start, .args_len = sp.len });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }
                        if (std.mem.eql(u8, mname, "toString")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_usp_to_string"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "keys") or std.mem.eql(u8, mname, "values")) {
                            const sym = if (std.mem.eql(u8, mname, "keys")) "__home_rt_usp_keys" else "__home_rt_usp_values";
                            const sp = try self.f.emitCallArgs(&.{recv});
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, .js_string_t);
                            return res;
                        }
                    }
                    if (self.ab_vals.contains(recv) and std.mem.eql(u8, mname, "slice")) {
                        const start_v = if (lowered_args.items.len >= 1)
                            lowered_args.items[0]
                        else
                            try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                        const end_v = if (lowered_args.items.len >= 2)
                            lowered_args.items[1]
                        else blk_bl: {
                            const sp_bl = try self.f.emitCallArgs(&.{recv});
                            break :blk_bl try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_ab_byte_len"), .args_start = sp_bl.start, .args_len = sp_bl.len });
                        };
                        const sp = try self.f.emitCallArgs(&.{ recv, start_v, end_v });
                        const sl_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_ab_slice"), .args_start = sp.start, .args_len = sp.len });
                        try self.ab_vals.put(sl_v, {});
                        return sl_v;
                    }
                    if (self.dv_vals.contains(recv) and lowered_args.items.len >= 1) {
                        const off_v = lowered_args.items[0];
                        const is_bi64_get = std.mem.eql(u8, mname, "getBigInt64") or std.mem.eql(u8, mname, "getBigUint64");
                        const get_int_kind: ?i64 = if (std.mem.eql(u8, mname, "getInt8"))
                            0
                        else if (std.mem.eql(u8, mname, "getUint8"))
                            1
                        else if (std.mem.eql(u8, mname, "getInt16"))
                            2
                        else if (std.mem.eql(u8, mname, "getUint16"))
                            3
                        else if (std.mem.eql(u8, mname, "getInt32"))
                            4
                        else if (std.mem.eql(u8, mname, "getUint32"))
                            5
                        else if (is_bi64_get)
                            6
                        else
                            null;
                        if (get_int_kind) |ik| {
                            const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = ik });
                            const le_v = if (lowered_args.items.len >= 2) try self.toBranchCond(lowered_args.items[1]) else try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const sp = try self.f.emitCallArgs(&.{ recv, off_v, kv, le_v });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_ab_get_int"), .args_start = sp.start, .args_len = sp.len });
                            if (is_bi64_get) try self.bigint_vals.put(res, {});
                            return res;
                        }
                        if ((std.mem.eql(u8, mname, "getFloat32") or std.mem.eql(u8, mname, "getFloat64"))) {
                            const is64 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, mname, "getFloat64")) 1 else 0 });
                            const le_v = if (lowered_args.items.len >= 2) try self.toBranchCond(lowered_args.items[1]) else try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const sp = try self.f.emitCallArgs(&.{ recv, off_v, is64, le_v });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_ab_get_float"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (lowered_args.items.len >= 2) {
                            const set_int_kind: ?i64 = if (std.mem.eql(u8, mname, "setInt8"))
                                0
                            else if (std.mem.eql(u8, mname, "setUint8"))
                                1
                            else if (std.mem.eql(u8, mname, "setInt16"))
                                2
                            else if (std.mem.eql(u8, mname, "setUint16"))
                                3
                            else if (std.mem.eql(u8, mname, "setInt32"))
                                4
                            else if (std.mem.eql(u8, mname, "setUint32"))
                                5
                            else if (std.mem.eql(u8, mname, "setBigInt64") or std.mem.eql(u8, mname, "setBigUint64"))
                                6
                            else
                                null;
                            if (set_int_kind) |ik| {
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = ik });
                                var sv = lowered_args.items[1];
                                if (self.f.insts.items[sv].ty == .f64_t) sv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = sv });
                                const le_v = if (lowered_args.items.len >= 3) try self.toBranchCond(lowered_args.items[2]) else try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const sp = try self.f.emitCallArgs(&.{ recv, off_v, kv, sv, le_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_ab_set_int"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                            if (std.mem.eql(u8, mname, "setFloat32") or std.mem.eql(u8, mname, "setFloat64")) {
                                const is64 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, mname, "setFloat64")) 1 else 0 });
                                const fv = try self.toF64(lowered_args.items[1]);
                                const le_v = if (lowered_args.items.len >= 3) try self.toBranchCond(lowered_args.items[2]) else try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const sp = try self.f.emitCallArgs(&.{ recv, off_v, is64, fv, le_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_ab_set_float"), .args_start = sp.start, .args_len = sp.len });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                        }
                    }
                    if (self.text_encoder_vals.contains(recv)) {
                        if (std.mem.eql(u8, mname, "encode")) {
                            const src_s: ir.ValueId = if (lowered_args.items.len >= 1)
                                lowered_args.items[0]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try self.ctx.module_ir.addString("") });
                            const sp = try self.f.emitCallArgs(&.{src_s});
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_utf8_encode"), .args_start = sp.start, .args_len = sp.len });
                            try self.noteArray(res, .{ .typed = .uint8 });
                            return res;
                        }
                    }
                    if (self.text_decoder_vals.contains(recv)) {
                        if (std.mem.eql(u8, mname, "decode")) {
                            if (lowered_args.items.len == 0) {
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = try self.ctx.module_ir.addString("") });
                            }
                            const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_utf8_decode"), .args_start = sp.start, .args_len = sp.len });
                        }
                    }
                    if (self.date_vals.contains(recv)) {
                        if (std.mem.eql(u8, mname, "setTime") and lowered_args.items.len >= 1) {
                            var nv = lowered_args.items[0];
                            if (self.f.insts.items[nv].ty == .f64_t) nv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = nv });
                            try self.date_vals.put(nv, {});
                            if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                                if (self.mutable_locals.get(oname)) |slot| {
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = nv });
                                } else if (self.env.contains(oname)) {
                                    try self.env.put(oname, nv);
                                } else if (self.ctx.module_globals.get(oname)) |ginfo| {
                                    try self.emitGlobalStore(ginfo, nv);
                                }
                            }
                            return nv;
                        }
                        const date_set_field: ?i64 = if (std.mem.eql(u8, mname, "setUTCFullYear"))
                            0
                        else if (std.mem.eql(u8, mname, "setUTCMonth"))
                            1
                        else if (std.mem.eql(u8, mname, "setUTCDate"))
                            2
                        else if (std.mem.eql(u8, mname, "setUTCHours"))
                            4
                        else if (std.mem.eql(u8, mname, "setUTCMinutes"))
                            5
                        else if (std.mem.eql(u8, mname, "setUTCSeconds"))
                            6
                        else if (std.mem.eql(u8, mname, "setUTCMilliseconds"))
                            7
                        else
                            null;
                        if (date_set_field) |sfid| {
                            if (lowered_args.items.len >= 1) {
                                var sv = lowered_args.items[0];
                                if (self.f.insts.items[sv].ty == .f64_t) sv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = sv });
                                const fid_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = sfid });
                                const sp = try self.f.emitCallArgs(&.{ recv, fid_v, sv });
                                const nv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_date_set_utc_part"), .args_start = sp.start, .args_len = sp.len });
                                try self.date_vals.put(nv, {});
                                if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                                    if (self.mutable_locals.get(oname)) |slot| {
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = nv });
                                    } else if (self.env.contains(oname)) {
                                        try self.env.put(oname, nv);
                                    } else if (self.ctx.module_globals.get(oname)) |ginfo| {
                                        try self.emitGlobalStore(ginfo, nv);
                                    }
                                }
                                return nv;
                            }
                        }
                        if (std.mem.eql(u8, mname, "getTime") or std.mem.eql(u8, mname, "valueOf")) {
                            return recv;
                        }
                        if (std.mem.eql(u8, mname, "toISOString") or std.mem.eql(u8, mname, "toJSON")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_date_to_iso"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "toUTCString")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_date_to_utc_string"), .args_start = sp.start, .args_len = sp.len });
                        }
                        const date_field: ?i64 = if (std.mem.eql(u8, mname, "getUTCFullYear"))
                            0
                        else if (std.mem.eql(u8, mname, "getUTCMonth"))
                            1
                        else if (std.mem.eql(u8, mname, "getUTCDate"))
                            2
                        else if (std.mem.eql(u8, mname, "getUTCDay"))
                            3
                        else if (std.mem.eql(u8, mname, "getUTCHours"))
                            4
                        else if (std.mem.eql(u8, mname, "getUTCMinutes"))
                            5
                        else if (std.mem.eql(u8, mname, "getUTCSeconds"))
                            6
                        else if (std.mem.eql(u8, mname, "getUTCMilliseconds"))
                            7
                        else
                            null;
                        if (date_field) |fid| {
                            const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = fid });
                            const sp = try self.f.emitCallArgs(&.{ recv, fv });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_date_part"), .args_start = sp.start, .args_len = sp.len });
                        }
                    }
                    if (self.regex_ids.get(recv)) |rx_id| {
                        if (std.mem.eql(u8, mname, "toString")) {
                            const rx = &self.const_pool.regexes.items[rx_id];
                            var out_rx: std.ArrayListUnmanaged(u8) = .empty;
                            defer out_rx.deinit(self.allocator);
                            try out_rx.append(self.allocator, '/');
                            try out_rx.appendSlice(self.allocator, if (rx.pattern.len == 0) "(?:)" else rx.pattern);
                            try out_rx.append(self.allocator, '/');
                            if (rx.flags.global) try out_rx.append(self.allocator, 'g');
                            if (rx.flags.ignore_case) try out_rx.append(self.allocator, 'i');
                            if (rx.flags.multiline) try out_rx.append(self.allocator, 'm');
                            if (rx.flags.dot_all) try out_rx.append(self.allocator, 's');
                            if (rx.flags.unicode) try out_rx.append(self.allocator, 'u');
                            if (rx.flags.sticky) try out_rx.append(self.allocator, 'y');
                            const rsid = try self.ctx.module_ir.addString(out_rx.items);
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = rsid });
                        }
                        if ((std.mem.eql(u8, mname, "test") or std.mem.eql(u8, mname, "exec")) and lowered_args.items.len >= 1) {
                            const rx = &self.const_pool.regexes.items[rx_id];
                            var flags_bits: i64 = 0;
                            if (rx.flags.ignore_case) flags_bits |= 1;
                            if (rx.flags.multiline) flags_bits |= 2;
                            if (rx.flags.dot_all) flags_bits |= 4;
                            const anchored_zero: i64 = if (rx.anchored_start and !rx.flags.multiline) 1 else 0;
                            const fb_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = flags_bits });
                            const anc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = anchored_zero });
                            var input_v = lowered_args.items[0];
                            const ity = self.f.insts.items[input_v].ty;
                            if (ity != .js_string_t) {
                                const sp_c = try self.f.emitCallArgs(&.{input_v});
                                const csym = if (ity == .f64_t) "__home_rt_f64_to_str" else if (ity == .bool_t) "__home_rt_bool_to_str" else "__home_rt_i64_to_str";
                                input_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol(csym), .args_start = sp_c.start, .args_len = sp_c.len });
                            }
                            if (std.mem.eql(u8, mname, "exec")) {
                                var exec_flags = flags_bits;
                                if (rx.flags.global) exec_flags |= 8;
                                if (rx.flags.sticky) exec_flags |= 16;
                                const efb_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = exec_flags });
                                const rx_id_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(rx_id) });
                                const sp = try self.f.emitCallArgs(&.{ rx_id_v, recv, efb_v, anc_v, input_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .nanbox_t, .symbol = try self.f.internSymbol("__home_rt_regex_exec"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .js_string_t);
                                return res;
                            }
                            const sp = try self.f.emitCallArgs(&.{ recv, fb_v, anc_v, input_v });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_regex_test"), .args_start = sp.start, .args_len = sp.len });
                        }
                    }
                    if (self.http_server_vals.contains(recv)) {
                        if (std.mem.eql(u8, mname, "listen")) {
                            var port_v = if (lowered_args.items.len >= 1) lowered_args.items[0] else try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            if (self.f.insts.items[port_v].ty == .f64_t) {
                                port_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = port_v });
                            }
                            var host_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            var cb_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            for (lowered_args.items[1..]) |av| {
                                const aty = self.f.insts.items[av].ty;
                                if (aty == .js_string_t) {
                                    host_v = av;
                                } else if (aty == .js_closure_t) {
                                    cb_v = av;
                                }
                            }
                            const sp = try self.f.emitCallArgs(&.{ recv, port_v, host_v, cb_v });
                            const out_srv = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_static,
                                .ty = .raw_ptr_t,
                                .symbol = try self.f.internSymbol("__home_rt_http_server_listen"),
                                .args_start = sp.start,
                                .args_len = sp.len,
                            });
                            try self.http_server_vals.put(out_srv, {});
                            return out_srv;
                        }
                        if (std.mem.eql(u8, mname, "address")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            const port_v = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_static,
                                .ty = .i64_t,
                                .symbol = try self.f.internSymbol("__home_rt_http_server_address_port"),
                                .args_start = sp.start,
                                .args_len = sp.len,
                            });
                            // Allocate a tiny shaped `{ port: i64 }` object so `typeof addr === "object" && addr ? addr.port : ...` works natively!
                            const sid: sema_mod.ShapeId = @intCast(self.sema.shapes.items.len + self.ctx.dyn_shapes.items.len + 1);
                            var shape = sema_mod.InferredShape{
                                .id = sid,
                                .name = try std.fmt.allocPrint(self.allocator, "__http_addr_{d}", .{sid}),
                                .module_id = self.mod.id,
                                .is_class = false,
                                .is_sealed = true,
                            };
                            errdefer shape.deinit(self.allocator);
                            try shape.fields.append(self.allocator, .{
                                .name = try self.allocator.dupe(u8, "port"),
                                .kind = .i64_val,
                                .slot_index = 0,
                            });
                            try self.ctx.dyn_shapes.append(self.allocator, shape);
                            const obj = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .alloc_aot_obj,
                                .ty = .aot_obj_t,
                                .shape_id = sid,
                                .imm_i64 = 1,
                            });
                            try self.val_shapes.put(obj, sid);
                            _ = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .store_field,
                                .ty = .void_t,
                                .a = obj,
                                .b = port_v,
                                .shape_id = sid,
                                .slot_index = 0,
                            });
                            return obj;
                        }
                        if (std.mem.eql(u8, mname, "close")) {
                            const cb_v = if (lowered_args.items.len >= 1) lowered_args.items[0] else try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const sp = try self.f.emitCallArgs(&.{ recv, cb_v });
                            _ = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_static,
                                .ty = .void_t,
                                .symbol = try self.f.internSymbol("__home_rt_http_server_close"),
                                .args_start = sp.start,
                                .args_len = sp.len,
                            });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }
                    }
                    if (self.http_res_vals.contains(recv)) {
                        if (std.mem.eql(u8, mname, "writeHead") and lowered_args.items.len >= 1) {
                            var st_v = lowered_args.items[0];
                            if (self.f.insts.items[st_v].ty == .f64_t) {
                                st_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = st_v });
                            }
                            const hdr_v = if (lowered_args.items.len >= 2)
                                try self.boxValue(lowered_args.items[1], .unknown)
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            const sp = try self.f.emitCallArgs(&.{ recv, st_v, hdr_v });
                            const out_r = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_static,
                                .ty = .raw_ptr_t,
                                .symbol = try self.f.internSymbol("__home_rt_http_res_write_head"),
                                .args_start = sp.start,
                                .args_len = sp.len,
                            });
                            try self.http_res_vals.put(out_r, {});
                            return out_r;
                        }
                        if (std.mem.eql(u8, mname, "end")) {
                            const body_v = if (lowered_args.items.len >= 1)
                                (if (self.f.insts.items[lowered_args.items[0]].ty == .nanbox_t) try self.unboxPtr(lowered_args.items[0], .js_string_t) else lowered_args.items[0])
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const sp = try self.f.emitCallArgs(&.{ recv, body_v });
                            _ = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_static,
                                .ty = .void_t,
                                .symbol = try self.f.internSymbol("__home_rt_http_res_end"),
                                .args_start = sp.start,
                                .args_len = sp.len,
                            });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }
                    }
                    if (self.dyn_regex_vals.contains(recv) and std.mem.eql(u8, mname, "test") and lowered_args.items.len >= 1) {
                        var input_v = lowered_args.items[0];
                        const ity = self.f.insts.items[input_v].ty;
                        if (ity != .js_string_t) {
                            const sp_c = try self.f.emitCallArgs(&.{input_v});
                            const csym = if (ity == .f64_t) "__home_rt_f64_to_str" else if (ity == .bool_t) "__home_rt_bool_to_str" else "__home_rt_i64_to_str";
                            input_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol(csym), .args_start = sp_c.start, .args_len = sp_c.len });
                        }
                        const sp = try self.f.emitCallArgs(&.{ recv, input_v });
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_regex_test_dyn"), .args_start = sp.start, .args_len = sp.len });
                    }
                    if (recv_ty == .raw_ptr_t and self.map_val_types.contains(recv)) {
                        const takes_value = std.mem.eql(u8, mname, "set") or std.mem.eql(u8, mname, "getOrInsert");
                        const takes_key = takes_value or std.mem.eql(u8, mname, "add") or std.mem.eql(u8, mname, "get") or
                            std.mem.eql(u8, mname, "has") or std.mem.eql(u8, mname, "delete");
                        for (args_hir, lowered_args.items) |a, *v| {
                            if (self.hir.kindOf(a) != .spread) v.* = try self.plainValue(a, v.*, if (self.ctx.flow.?.float_arrays) .f64_t else .i64_t);
                        }
                        if (takes_key and lowered_args.items.len >= 1) {
                            const is_write = takes_value or std.mem.eql(u8, mname, "add");
                            lowered_args.items[0] = try self.mapNumber(&self.map_key_types, recv, lowered_args.items[0], is_write);
                        }
                        if (takes_value and lowered_args.items.len >= 2) {
                            lowered_args.items[1] = try self.mapNumber(&self.map_val_types, recv, lowered_args.items[1], true);
                            lowered_args.items[1] = try self.toBoxedArray(lowered_args.items[1], self.mapParts(recv)[1].present());
                        }
                        if (std.mem.eql(u8, mname, "set") and lowered_args.items.len >= 2) {
                            const k = lowered_args.items[0];
                            const v = lowered_args.items[1];
                            const kty = self.f.insts.items[k].ty;
                            const is_str_k = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (kty == .js_string_t) 1 else 0 });
                            if (kty == .js_string_t) try self.map_key_types.put(recv, .js_string_t);
                            const vty = self.f.insts.items[v].ty;
                            if (vty == .js_string_t or vty == .js_array_t or vty == .aot_obj_t) {
                                try self.map_val_types.put(recv, vty);
                            }
                            if (vty == .js_array_t and !self.map_types.contains(recv)) {
                                // An untyped map holds what is put in it first.
                                if (self.array_types.get(v)) |t| {
                                    const map_t = try self.ctx.types.?.mapOf(.unknown, t);
                                    try self.map_types.put(recv, map_t);
                                    if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                                        if (self.ctx.module_globals.getPtr(oname)) |gp| gp.map_type = map_t;
                                    }
                                }
                            }
                            if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                                if (self.ctx.module_globals.getPtr(oname)) |gp| {
                                    if (kty == .js_string_t or kty == .f64_t) gp.map_key_type = kty;
                                    if (vty == .js_string_t or vty == .js_array_t or vty == .aot_obj_t or vty == .f64_t) gp.map_val_type = vty;
                                }
                            }
                            const sp = try self.emitMapArgs(&.{ recv, k, v, is_str_k });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp.start, .args_len = sp.len });
                            try self.map_val_types.put(res, self.map_val_types.get(recv) orelse .i64_t);
                            try self.map_key_types.put(res, self.map_key_types.get(recv) orelse .i64_t);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "add") and lowered_args.items.len >= 1) {
                            const k = lowered_args.items[0];
                            const kty = self.f.insts.items[k].ty;
                            const one = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                            const is_str_k = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (kty == .js_string_t) 1 else 0 });
                            if (kty == .js_string_t) try self.map_key_types.put(recv, .js_string_t);
                            if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                                if (self.ctx.module_globals.getPtr(oname)) |gp| {
                                    if (kty == .js_string_t or kty == .f64_t) gp.map_key_type = kty;
                                }
                            }
                            const sp = try self.emitMapArgs(&.{ recv, k, one, is_str_k });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp.start, .args_len = sp.len });
                            try self.map_val_types.put(res, .i64_t);
                            try self.map_key_types.put(res, self.map_key_types.get(recv) orelse .i64_t);
                            try self.set_vals.put(res, {});
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "keys") or (std.mem.eql(u8, mname, "values") and self.set_vals.contains(recv))) {
                            const kty = self.map_key_types.get(recv) orelse .i64_t;
                            const sp = try self.f.emitCallArgs(&.{recv});
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, kty);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "values")) {
                            const vty = self.map_val_types.get(recv) orelse .i64_t;
                            const sp = try self.f.emitCallArgs(&.{recv});
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_values"), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, vty);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "getOrInsert") and lowered_args.items.len >= 2) {
                            const k = lowered_args.items[0];
                            const def_v = lowered_args.items[1];
                            const kty = self.f.insts.items[k].ty;
                            const dty = self.f.insts.items[def_v].ty;
                            const is_str_k = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (kty == .js_string_t) 1 else 0 });
                            if (kty == .js_string_t) try self.map_key_types.put(recv, .js_string_t);
                            if (dty == .js_string_t or dty == .js_array_t or dty == .aot_obj_t) {
                                try self.map_val_types.put(recv, dty);
                            }
                            const vty = self.map_val_types.get(recv) orelse dty;
                            const sp_h = try self.emitMapArgs(&.{ recv, k, is_str_k });
                            const has_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_map_has"), .args_start = sp_h.start, .args_len = sp_h.len });
                            const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = vty, .imm_i64 = 1 });
                            const hit_bb = try self.f.addBlock();
                            const miss_bb = try self.f.addBlock();
                            const done_bb = try self.f.addBlock();
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = has_v, .target_block = hit_bb, .else_block = miss_bb });
                            self.cur_block = hit_bb;
                            const sp_g = try self.emitMapArgs(&.{ recv, k, is_str_k });
                            const got_v = try self.emitMapGet(sp_g, vty);
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = got_v });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
                            self.cur_block = miss_bb;
                            const sp_s = try self.emitMapArgs(&.{ recv, k, def_v, is_str_k });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp_s.start, .args_len = sp_s.len });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = def_v });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
                            self.cur_block = done_bb;
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = vty, .a = res_slot });
                        }
                        if (std.mem.eql(u8, mname, "get") and lowered_args.items.len >= 1) {
                            const k = lowered_args.items[0];
                            const is_str_k = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (self.f.insts.items[k].ty == .js_string_t) 1 else 0 });
                            const vty = self.map_val_types.get(recv) orelse .i64_t;
                            const sp = try self.emitMapArgs(&.{ recv, k, is_str_k });
                            const res = try self.emitMapGet(sp, vty);
                            if (vty == .js_array_t) {
                                if (self.nested_array_elem_types.get(recv)) |nety| try self.array_elem_types.put(res, nety);
                            }
                            return self.noteMapValue(res, recv);
                        }
                        if (std.mem.eql(u8, mname, "has") and lowered_args.items.len >= 1) {
                            const k = lowered_args.items[0];
                            const is_str_k = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (self.f.insts.items[k].ty == .js_string_t) 1 else 0 });
                            const sp = try self.emitMapArgs(&.{ recv, k, is_str_k });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_map_has"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "delete") and lowered_args.items.len >= 1) {
                            const k = lowered_args.items[0];
                            const is_str_k = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (self.f.insts.items[k].ty == .js_string_t) 1 else 0 });
                            const sp = try self.emitMapArgs(&.{ recv, k, is_str_k });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_map_delete"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "clear")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_map_clear"), .args_start = sp.start, .args_len = sp.len });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                        }
                        // ES2025 Set mathematical methods: union, intersection, difference, symmetricDifference,
                        // isSubsetOf, isSupersetOf, isDisjointFrom (zero runtime bloat, inline native loops!).
                        if (self.set_vals.contains(recv) and lowered_args.items.len >= 1) {
                            if (try self.tryEmitSetAlgebraMethod(recv, lowered_args.items[0], mname)) |set_res| {
                                return set_res;
                            }
                        }
                    }
                    if (recv_ty == .js_array_t) {
                        if (std.mem.eql(u8, mname, "push") and lowered_args.items.len >= 1) {
                            var ety = self.array_elem_types.get(recv) orelse .i64_t;
                            for (lowered_args.items, 0..) |raw_pv, pi| {
                                var pv = raw_pv;
                                const pty = self.f.insts.items[pv].ty;
                                if (ety == .i64_t and (pty == .aot_obj_t or pty == .js_string_t or pty == .js_array_t or pty == .f64_t)) {
                                    ety = pty;
                                    try self.array_elem_types.put(recv, pty);
                                }
                                if (ety == .js_array_t and pty == .js_array_t and !self.nested_array_elem_types.contains(recv)) {
                                    try self.nested_array_elem_types.put(recv, self.array_elem_types.get(pv) orelse .i64_t);
                                }
                                if (pty == .aot_obj_t) {
                                    if (self.val_shapes.get(pv)) |psid| {
                                        if (!self.array_elem_shapes.contains(recv)) {
                                            try self.array_elem_shapes.put(recv, psid);
                                        }
                                    }
                                }
                                if (self.holdsBoxedElements(recv)) {
                                    pv = try self.boxElement(pv, if (pi < args_hir.len) try self.typeOf(args_hir[pi]) else .unknown);
                                } else if (ety == .f64_t and pty == .i64_t) {
                                    pv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = pv });
                                }
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = recv, .b = pv });
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
                        }
                        if (std.mem.eql(u8, mname, "pop")) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_pop, .ty = ety, .a = recv });
                        }
                        if (std.mem.eql(u8, mname, "fill") and lowered_args.items.len >= 1) {
                            var fv = lowered_args.items[0];
                            const holds_f64 = self.array_elem_types.get(recv) == .f64_t;
                            if (self.typedKind(recv)) |kind| {
                                fv = try self.wrapTyped(kind, fv);
                            } else if (self.holdsBoxedElements(recv)) {
                                fv = try self.boxElement(fv, try self.typeOf(args_hir[0]));
                            } else if ((holds_f64 or self.ctx.flow.?.float_arrays) and self.isNumberValue(fv)) fv = try self.toF64(fv);
                            const fty = self.f.insts.items[fv].ty;
                            const recv_type: StaticType = self.array_types.get(recv) orelse .unknown;
                            const is_new = recv_type.element() == .unknown and lowered_args.items.len == 1;
                            if (fty == .f64_t or (is_new and (fty == .js_string_t or fty == .bool_t or fty == .js_array_t or fty == .aot_obj_t or self.isEmptyConst(fv)))) {
                                try self.array_elem_types.put(recv, fty);
                                if (fty == .js_array_t) try self.nested_array_elem_types.put(recv, self.array_elem_types.get(fv) orelse .i64_t);
                            }
                            if (lowered_args.items.len >= 2) {
                                const start_v = lowered_args.items[1];
                                const end_v = if (lowered_args.items.len >= 3)
                                    lowered_args.items[2]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
                                const sp = try self.f.emitCallArgs(&.{ recv, if (self.f.insts.items[fv].ty == .f64_t) try self.boxToNanbox(fv) else fv, start_v, end_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_fill_range"), .args_start = sp.start, .args_len = sp.len });
                                if (self.array_elem_types.get(recv)) |ety| try self.array_elem_types.put(res, ety);
                                return res;
                            }
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_fill, .ty = .js_array_t, .a = recv, .b = fv });
                            if (self.array_elem_types.get(recv)) |ety| try self.array_elem_types.put(res, ety);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "copyWithin") and lowered_args.items.len >= 1) {
                            const target_v = lowered_args.items[0];
                            const start_v = if (lowered_args.items.len >= 2)
                                lowered_args.items[1]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const end_v = if (lowered_args.items.len >= 3)
                                lowered_args.items[2]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
                            const sp = try self.f.emitCallArgs(&.{ recv, target_v, start_v, end_v });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_copy_within"), .args_start = sp.start, .args_len = sp.len });
                            if (self.array_elem_types.get(recv)) |ety| try self.array_elem_types.put(res, ety);
                            return res;
                        }
                        if ((std.mem.eql(u8, mname, "indexOf") or std.mem.eql(u8, mname, "includes")) and self.buf_vals.contains(recv) and lowered_args.items.len >= 1) {
                            const needle_v = lowered_args.items[0];
                            var from_v = if (lowered_args.items.len >= 2)
                                lowered_args.items[1]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            if (self.f.insts.items[from_v].ty == .f64_t) {
                                from_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = from_v });
                            }
                            const nty = self.f.insts.items[needle_v].ty;
                            const sym = if (nty == .js_string_t)
                                "__home_rt_buf_index_of_str"
                            else if (nty == .js_array_t)
                                "__home_rt_buf_index_of_buf"
                            else
                                "__home_rt_buf_index_of_byte";
                            var nv = needle_v;
                            if (nty == .f64_t) {
                                nv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = nv });
                            }
                            const sp = try self.f.emitCallArgs(&.{ recv, nv, from_v });
                            const idx_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                            if (std.mem.eql(u8, mname, "includes")) {
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = idx_v, .b = z0 });
                            }
                            return idx_v;
                        }
                        if (std.mem.eql(u8, mname, "indexOf") and lowered_args.items.len >= 1) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            var target_v = lowered_args.items[0];
                            if (ety == .f64_t and self.f.insts.items[target_v].ty != .f64_t) {
                                target_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = target_v });
                            }
                            if (ety == .nanbox_t) target_v = try self.boxElement(target_v, try self.typeOf(args_hir[0]));
                            const kind_code = (ElementKind{ .leaf = switch (ety) {
                                .js_string_t => .string,
                                .f64_t => .float,
                                .nanbox_t => .boxed,
                                else => .int,
                            } }).code();
                            return self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .packed_array_index_of,
                                .ty = .i64_t,
                                .a = recv,
                                .b = target_v,
                                .imm_i64 = kind_code,
                            });
                        }
                        if (std.mem.eql(u8, mname, "includes") and lowered_args.items.len >= 1) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            var target_v = lowered_args.items[0];
                            if (ety == .f64_t and self.f.insts.items[target_v].ty != .f64_t) {
                                target_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = target_v });
                            }
                            if (ety == .nanbox_t) target_v = try self.boxElement(target_v, try self.typeOf(args_hir[0]));
                            const kind_code = (ElementKind{ .leaf = switch (ety) {
                                .js_string_t => .string,
                                .f64_t => .float,
                                .nanbox_t => .boxed,
                                else => .int,
                            } }).code();
                            const idx_v = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .packed_array_index_of,
                                .ty = .i64_t,
                                .a = recv,
                                .b = target_v,
                                .imm_i64 = kind_code,
                            });
                            const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = idx_v, .b = z });
                        }
                        if (std.mem.eql(u8, mname, "reverse")) {
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_reverse, .ty = .js_array_t, .a = recv });
                            if (self.array_elem_types.get(recv)) |ety| try self.array_elem_types.put(res, ety);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "slice") or std.mem.eql(u8, mname, "subarray")) {
                            const start_v = if (lowered_args.items.len >= 1)
                                lowered_args.items[0]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const end_v = if (lowered_args.items.len >= 2)
                                lowered_args.items[1]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
                            const res = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .packed_array_slice,
                                .ty = .js_array_t,
                                .a = recv,
                                .b = start_v,
                                .c = end_v,
                            });
                            if (self.array_elem_types.get(recv)) |ety| try self.array_elem_types.put(res, ety);
                            if (self.buf_vals.contains(recv)) try self.buf_vals.put(res, {});
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "toString") and !self.buf_vals.contains(recv)) return self.arrayToStr(recv);
                        if (std.mem.eql(u8, mname, "set") and lowered_args.items.len >= 1 and self.f.insts.items[lowered_args.items[0]].ty == .js_array_t) {
                            if (self.typedKind(recv)) |kind| {
                                const src = lowered_args.items[0];
                                const offset = if (lowered_args.items.len > 1) try self.coerceStore(lowered_args.items[1], .i64_t) else try self.constInt(0);
                                _ = try self.callRuntime("__home_rt_typed_arr_set", .void_t, &.{ recv, src, offset, try self.typedConversion(kind, src) });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                            }
                        }
                        if (std.mem.eql(u8, mname, "join")) {
                            const sep_v: ir.ValueId = if (lowered_args.items.len >= 1)
                                lowered_args.items[0]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const kind_code = self.elementKind(recv).code();
                            return self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .packed_array_join,
                                .ty = .js_string_t,
                                .a = recv,
                                .b = sep_v,
                                .imm_i64 = kind_code,
                            });
                        }
                        if (std.mem.eql(u8, mname, "sort")) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            if (lowered_args.items.len >= 1) {
                                const res = try self.sortWith(recv, lowered_args.items[0], ety, try self.typeOf(mp.object));
                                try self.array_elem_types.put(res, ety);
                                return res;
                            }
                            const d0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const sp = try self.f.emitCallArgs(&.{ recv, d0 });
                            const sort_sym = if (ety == .js_string_t) "__home_rt_packed_arr_sort_str" else if (ety == .f64_t) "__home_rt_packed_arr_sort_f64" else "__home_rt_packed_arr_sort_i64";
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol(sort_sym), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, ety);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "splice") and lowered_args.items.len >= 1) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            const start_v = lowered_args.items[0];
                            const del_v = if (lowered_args.items.len >= 2)
                                lowered_args.items[1]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
                            if (lowered_args.items.len >= 3) {
                                const ins_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = @intCast(@max(lowered_args.items.len - 2, 4)) });
                                for (lowered_args.items[2..], args_hir[2..]) |raw_iv, arg| {
                                    var iv = if (ety == .nanbox_t) try self.boxElement(raw_iv, try self.typeOf(arg)) else raw_iv;
                                    if (ety == .f64_t and self.f.insts.items[iv].ty == .i64_t) {
                                        iv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = iv });
                                    }
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = ins_arr, .b = iv });
                                }
                                const sp = try self.f.emitCallArgs(&.{ recv, start_v, del_v, ins_arr });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_splice_insert"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, ety);
                                return res;
                            }
                            const sp = try self.f.emitCallArgs(&.{ recv, start_v, del_v });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_splice"), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, ety);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "at") and lowered_args.items.len >= 1) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            const idx_raw = lowered_args.items[0];
                            const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
                            const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const is_neg = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = idx_raw, .b = z });
                            const from_end = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = idx_raw, .b = len_v });
                            const norm_idx = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = is_neg, .b = from_end, .c = idx_raw });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = ety, .a = recv, .b = norm_idx });
                        }
                        if (std.mem.eql(u8, mname, "isWellFormed")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_str_is_well_formed"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "toWellFormed")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_str_to_well_formed"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "concat")) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            if (ety == .nanbox_t) for (lowered_args.items, args_hir) |*arg_v, arg| {
                                arg_v.* = if (self.f.insts.items[arg_v.*].ty == .js_array_t)
                                    try self.toBoxedArray(arg_v.*, try self.ctx.types.?.arrayOf(.mixed))
                                else
                                    try self.boxElement(arg_v.*, try self.typeOf(arg));
                            };
                            if (lowered_args.items.len == 1 and self.f.insts.items[lowered_args.items[0]].ty == .js_array_t) {
                                const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_concat"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, ety);
                                return res;
                            }
                            const sp_cl = try self.f.emitCallArgs(&.{recv});
                            var acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp_cl.start, .args_len = sp_cl.len });
                            for (lowered_args.items) |arg_v| {
                                const aty = self.f.insts.items[arg_v].ty;
                                if (aty == .js_array_t) {
                                    const sp = try self.f.emitCallArgs(&.{ acc, arg_v });
                                    acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_concat"), .args_start = sp.start, .args_len = sp.len });
                                } else {
                                    var elem_v = arg_v;
                                    if (ety == .f64_t and aty == .i64_t) {
                                        elem_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = elem_v });
                                    }
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = acc, .b = elem_v });
                                }
                            }
                            try self.array_elem_types.put(acc, ety);
                            return acc;
                        }
                        if (std.mem.eql(u8, mname, "lastIndexOf") and self.buf_vals.contains(recv) and lowered_args.items.len >= 1) {
                            const needle_v = lowered_args.items[0];
                            const has_from: i64 = if (lowered_args.items.len >= 2) 1 else 0;
                            var from_v = if (lowered_args.items.len >= 2)
                                lowered_args.items[1]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            if (self.f.insts.items[from_v].ty == .f64_t) {
                                from_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = from_v });
                            }
                            const hf_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = has_from });
                            const nty = self.f.insts.items[needle_v].ty;
                            const sym = if (nty == .js_string_t)
                                "__home_rt_buf_last_index_of_str"
                            else if (nty == .js_array_t)
                                "__home_rt_buf_last_index_of_buf"
                            else
                                "__home_rt_buf_last_index_of_byte";
                            var nv = needle_v;
                            if (nty == .f64_t) nv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = nv });
                            const sp = try self.f.emitCallArgs(&.{ recv, nv, from_v, hf_v });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol(sym), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "lastIndexOf") and lowered_args.items.len >= 1) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            if (ety == .js_string_t) {
                                const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_last_index_of_str"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (ety == .f64_t) {
                                const tv = try self.toF64(lowered_args.items[0]);
                                const sp = try self.f.emitCallArgs(&.{ recv, tv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_last_index_of_f64"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (ety == .nanbox_t) {
                                const needle = try self.boxElement(lowered_args.items[0], try self.typeOf(args_hir[0]));
                                return self.callRuntime("__home_rt_packed_arr_last_index_of_boxed", .i64_t, &.{ recv, needle });
                            }
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_last_index_of_i64"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "shift")) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_static,
                                .ty = ety,
                                .symbol = try self.f.internSymbol(if (ety == .f64_t) "__home_rt_packed_arr_shift_f64" else "__home_rt_packed_arr_shift_i64"),
                                .args_start = sp.start,
                                .args_len = sp.len,
                            });
                        }
                        if (std.mem.eql(u8, mname, "flat")) {
                            var depth_count: usize = 1;
                            if (lowered_args.items.len >= 1) {
                                const d_inst = self.f.insts.items[lowered_args.items[0]];
                                if (d_inst.op == .const_i64) {
                                    depth_count = if (d_inst.imm_i64 <= 0) 0 else @min(@as(usize, @intCast(d_inst.imm_i64)), 8);
                                }
                            }
                            var cur_arr = recv;
                            for (0..depth_count) |_| {
                                const sp = try self.f.emitCallArgs(&.{cur_arr});
                                cur_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_flat"), .args_start = sp.start, .args_len = sp.len });
                            }
                            var flat_type = try self.typeOf(mp.object);
                            for (0..depth_count) |_| {
                                if (flat_type.element() == .array) flat_type = flat_type.element();
                            }
                            const holds_f64 = self.ctx.flow.?.float_arrays and flat_type.element() == .number;
                            const inner_ety = if (holds_f64) .f64_t else self.nested_array_elem_types.get(recv) orelse .i64_t;
                            try self.array_elem_types.put(cur_arr, inner_ety);
                            return cur_arr;
                        }
                        if (self.buf_vals.contains(recv)) {
                            if (std.mem.eql(u8, mname, "swap16") or std.mem.eql(u8, mname, "swap32") or std.mem.eql(u8, mname, "swap64")) {
                                const w: i64 = if (std.mem.eql(u8, mname, "swap16")) 2 else if (std.mem.eql(u8, mname, "swap32")) 4 else 8;
                                const wv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = w });
                                const sp = try self.f.emitCallArgs(&.{ recv, wv });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_buf_swap"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .i64_t);
                                try self.buf_vals.put(res, {});
                                return res;
                            }
                            if (std.mem.eql(u8, mname, "copy") and lowered_args.items.len >= 1) {
                                const dst_v = lowered_args.items[0];
                                var ds_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[ds_v].ty == .f64_t) ds_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = ds_v });
                                var ss_v = if (lowered_args.items.len >= 3)
                                    lowered_args.items[2]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[ss_v].ty == .f64_t) ss_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = ss_v });
                                var se_v = if (lowered_args.items.len >= 4)
                                    lowered_args.items[3]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
                                if (self.f.insts.items[se_v].ty == .f64_t) se_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = se_v });
                                const sp = try self.f.emitCallArgs(&.{ recv, dst_v, ds_v, ss_v, se_v });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_copy"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "write") and lowered_args.items.len >= 1) {
                                var off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                var len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
                                var enc_code: i64 = 0;
                                if (lowered_args.items.len == 2) {
                                    if (self.hir.kindOf(args_hir[1]) == .literal_string) {
                                        enc_code = parseBufWriteEnc(self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[1]).value));
                                    } else {
                                        off_v = lowered_args.items[1];
                                    }
                                } else if (lowered_args.items.len == 3) {
                                    off_v = lowered_args.items[1];
                                    if (self.hir.kindOf(args_hir[2]) == .literal_string) {
                                        enc_code = parseBufWriteEnc(self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[2]).value));
                                    } else {
                                        len_v = lowered_args.items[2];
                                    }
                                } else if (lowered_args.items.len >= 4) {
                                    off_v = lowered_args.items[1];
                                    len_v = lowered_args.items[2];
                                    if (self.hir.kindOf(args_hir[3]) == .literal_string) {
                                        enc_code = parseBufWriteEnc(self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[3]).value));
                                    }
                                }
                                if (self.f.insts.items[off_v].ty == .f64_t) off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = off_v });
                                if (self.f.insts.items[len_v].ty == .f64_t) len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = len_v });
                                const enc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = enc_code });
                                const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0], off_v, len_v, enc_v });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_write_enc"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "compare") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_compare"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "equals") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                                const cmp = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_compare"), .args_start = sp.start, .args_len = sp.len });
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = cmp, .b = z0 });
                            }
                            const buf_rd_kind: ?i64 = if (std.mem.eql(u8, mname, "readUInt8") or std.mem.eql(u8, mname, "readUint8"))
                                0
                            else if (std.mem.eql(u8, mname, "readInt8"))
                                1
                            else if (std.mem.eql(u8, mname, "readUInt16BE") or std.mem.eql(u8, mname, "readUint16BE"))
                                2
                            else if (std.mem.eql(u8, mname, "readUInt16LE") or std.mem.eql(u8, mname, "readUint16LE"))
                                3
                            else if (std.mem.eql(u8, mname, "readInt16BE"))
                                4
                            else if (std.mem.eql(u8, mname, "readInt16LE"))
                                5
                            else if (std.mem.eql(u8, mname, "readUInt32BE") or std.mem.eql(u8, mname, "readUint32BE"))
                                6
                            else if (std.mem.eql(u8, mname, "readUInt32LE") or std.mem.eql(u8, mname, "readUint32LE"))
                                7
                            else if (std.mem.eql(u8, mname, "readInt32BE"))
                                8
                            else if (std.mem.eql(u8, mname, "readInt32LE"))
                                9
                            else
                                null;
                            if (buf_rd_kind) |rk| {
                                var off_v = if (lowered_args.items.len >= 1)
                                    lowered_args.items[0]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[off_v].ty == .f64_t) {
                                    off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = off_v });
                                }
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = rk });
                                const sp = try self.f.emitCallArgs(&.{ recv, off_v, kv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_read_int"), .args_start = sp.start, .args_len = sp.len });
                            }
                            const buf_var_flags: ?i64 = if (std.mem.eql(u8, mname, "readUIntBE") or std.mem.eql(u8, mname, "readUintBE"))
                                0
                            else if (std.mem.eql(u8, mname, "readUIntLE") or std.mem.eql(u8, mname, "readUintLE"))
                                1
                            else if (std.mem.eql(u8, mname, "readIntBE"))
                                2
                            else if (std.mem.eql(u8, mname, "readIntLE"))
                                3
                            else
                                null;
                            if (buf_var_flags != null and lowered_args.items.len >= 2) {
                                var off_v = lowered_args.items[0];
                                if (self.f.insts.items[off_v].ty == .f64_t) off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = off_v });
                                var blen_v = lowered_args.items[1];
                                if (self.f.insts.items[blen_v].ty == .f64_t) blen_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = blen_v });
                                const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = buf_var_flags.? });
                                const sp = try self.f.emitCallArgs(&.{ recv, off_v, blen_v, fv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_read_var_int"), .args_start = sp.start, .args_len = sp.len });
                            }
                            const buf_wvar_flags: ?i64 = if (std.mem.eql(u8, mname, "writeUIntBE") or std.mem.eql(u8, mname, "writeUintBE") or std.mem.eql(u8, mname, "writeIntBE"))
                                0
                            else if (std.mem.eql(u8, mname, "writeUIntLE") or std.mem.eql(u8, mname, "writeUintLE") or std.mem.eql(u8, mname, "writeIntLE"))
                                1
                            else
                                null;
                            if (buf_wvar_flags != null and lowered_args.items.len >= 3) {
                                var val_v = lowered_args.items[0];
                                if (self.f.insts.items[val_v].ty == .f64_t) val_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = val_v });
                                var off_v = lowered_args.items[1];
                                if (self.f.insts.items[off_v].ty == .f64_t) off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = off_v });
                                var blen_v = lowered_args.items[2];
                                if (self.f.insts.items[blen_v].ty == .f64_t) blen_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = blen_v });
                                const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = buf_wvar_flags.? });
                                const sp = try self.f.emitCallArgs(&.{ recv, val_v, off_v, blen_v, fv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_write_var_int"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "compare") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_compare"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "equals") and lowered_args.items.len >= 1) {
                                const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                                const cmp = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_compare"), .args_start = sp.start, .args_len = sp.len });
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = cmp, .b = z0 });
                            }
                            const buf_wr_kind: ?i64 = if (std.mem.eql(u8, mname, "writeUInt8") or std.mem.eql(u8, mname, "writeUint8") or std.mem.eql(u8, mname, "writeInt8"))
                                0
                            else if (std.mem.eql(u8, mname, "writeUInt16BE") or std.mem.eql(u8, mname, "writeUint16BE") or std.mem.eql(u8, mname, "writeInt16BE"))
                                1
                            else if (std.mem.eql(u8, mname, "writeUInt16LE") or std.mem.eql(u8, mname, "writeUint16LE") or std.mem.eql(u8, mname, "writeInt16LE"))
                                2
                            else if (std.mem.eql(u8, mname, "writeUInt32BE") or std.mem.eql(u8, mname, "writeUint32BE") or std.mem.eql(u8, mname, "writeInt32BE"))
                                3
                            else if (std.mem.eql(u8, mname, "writeUInt32LE") or std.mem.eql(u8, mname, "writeUint32LE") or std.mem.eql(u8, mname, "writeInt32LE"))
                                4
                            else
                                null;
                            if (buf_wr_kind != null and lowered_args.items.len >= 1) {
                                var val_v = lowered_args.items[0];
                                if (self.f.insts.items[val_v].ty == .f64_t) {
                                    val_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = val_v });
                                }
                                var off_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[off_v].ty == .f64_t) {
                                    off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = off_v });
                                }
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = buf_wr_kind.? });
                                const sp = try self.f.emitCallArgs(&.{ recv, val_v, off_v, kv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_write_int"), .args_start = sp.start, .args_len = sp.len });
                            }
                            const buf_rdf_kind: ?i64 = if (std.mem.eql(u8, mname, "readFloatBE"))
                                0
                            else if (std.mem.eql(u8, mname, "readFloatLE"))
                                1
                            else if (std.mem.eql(u8, mname, "readDoubleBE"))
                                2
                            else if (std.mem.eql(u8, mname, "readDoubleLE"))
                                3
                            else
                                null;
                            if (buf_rdf_kind) |fk| {
                                var off_v = if (lowered_args.items.len >= 1)
                                    lowered_args.items[0]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[off_v].ty == .f64_t) {
                                    off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = off_v });
                                }
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = fk });
                                const sp = try self.f.emitCallArgs(&.{ recv, off_v, kv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_buf_read_f64"), .args_start = sp.start, .args_len = sp.len });
                            }
                            const buf_wrf_kind: ?i64 = if (std.mem.eql(u8, mname, "writeFloatBE"))
                                0
                            else if (std.mem.eql(u8, mname, "writeFloatLE"))
                                1
                            else if (std.mem.eql(u8, mname, "writeDoubleBE"))
                                2
                            else if (std.mem.eql(u8, mname, "writeDoubleLE"))
                                3
                            else
                                null;
                            if (buf_wrf_kind != null and lowered_args.items.len >= 1) {
                                const val_v = try self.toF64(lowered_args.items[0]);
                                var off_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[off_v].ty == .f64_t) {
                                    off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = off_v });
                                }
                                const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = buf_wrf_kind.? });
                                const sp = try self.f.emitCallArgs(&.{ recv, val_v, off_v, kv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_write_f64"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (std.mem.eql(u8, mname, "readBigInt64BE") or std.mem.eql(u8, mname, "readBigInt64LE") or std.mem.eql(u8, mname, "readBigUint64BE") or std.mem.eql(u8, mname, "readBigUint64LE")) {
                                var off_v = if (lowered_args.items.len >= 1)
                                    lowered_args.items[0]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[off_v].ty == .f64_t) {
                                    off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = off_v });
                                }
                                const le_v = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .const_i64,
                                    .ty = .i64_t,
                                    .imm_i64 = if (std.mem.endsWith(u8, mname, "LE")) 1 else 0,
                                });
                                const sp = try self.f.emitCallArgs(&.{ recv, off_v, le_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_read_i64"), .args_start = sp.start, .args_len = sp.len });
                                try self.bigint_vals.put(res, {});
                                return res;
                            }
                            if ((std.mem.eql(u8, mname, "writeBigInt64BE") or std.mem.eql(u8, mname, "writeBigInt64LE") or std.mem.eql(u8, mname, "writeBigUint64BE") or std.mem.eql(u8, mname, "writeBigUint64LE")) and lowered_args.items.len >= 1) {
                                const val_v = lowered_args.items[0];
                                var off_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                if (self.f.insts.items[off_v].ty == .f64_t) {
                                    off_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = off_v });
                                }
                                const le_v = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .const_i64,
                                    .ty = .i64_t,
                                    .imm_i64 = if (std.mem.endsWith(u8, mname, "LE")) 1 else 0,
                                });
                                const sp = try self.f.emitCallArgs(&.{ recv, val_v, off_v, le_v });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_buf_write_i64"), .args_start = sp.start, .args_len = sp.len });
                            }
                        }
                        if (std.mem.eql(u8, mname, "toString") and self.buf_vals.contains(recv)) {
                            var enc_kind: u8 = 0; // 0=utf8, 1=hex, 2=base64, 3=base64url
                            if (args_hir.len >= 1 and self.hir.kindOf(args_hir[0]) == .literal_string) {
                                const enc_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value);
                                if (std.ascii.eqlIgnoreCase(enc_s, "hex")) {
                                    enc_kind = 1;
                                } else if (std.ascii.eqlIgnoreCase(enc_s, "base64")) {
                                    enc_kind = 2;
                                } else if (std.ascii.eqlIgnoreCase(enc_s, "base64url")) {
                                    enc_kind = 3;
                                }
                            }
                            if (enc_kind == 1) {
                                const sp = try self.f.emitCallArgs(&.{recv});
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_u8_to_hex"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (enc_kind == 2 or enc_kind == 3) {
                                // Node.js `Buffer.toString("base64url")` omits padding (`flags = 3`).
                                const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (enc_kind == 3) 3 else 0 });
                                const sp = try self.f.emitCallArgs(&.{ recv, fv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_u8_to_base64"), .args_start = sp.start, .args_len = sp.len });
                            }
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_utf8_decode"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "toHex")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_u8_to_hex"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "toBase64")) {
                            var b64_flags: i64 = 0; // bit 0 = base64url, bit 1 = omitPadding
                            if (args_hir.len >= 1 and self.hir.kindOf(args_hir[0]) == .object_literal) {
                                const ol = hir_mod.objectLiteralOf(self.hir, args_hir[0]);
                                for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                                    if (self.hir.kindOf(pid) != .object_property) continue;
                                    const op = hir_mod.objectPropertyOf(self.hir, pid);
                                    if (identText(self.hir, self.sint, op.key)) |kn| {
                                        if (std.mem.eql(u8, kn, "alphabet") and self.hir.kindOf(op.value) == .literal_string) {
                                            const av_s = self.sint.get(hir_mod.literalStringOf(self.hir, op.value).value);
                                            if (std.mem.eql(u8, av_s, "base64url")) b64_flags |= 1;
                                        } else if (std.mem.eql(u8, kn, "omitPadding") and self.hir.kindOf(op.value) == .literal_bool) {
                                            if (hir_mod.literalBoolOf(self.hir, op.value)) b64_flags |= 2;
                                        }
                                    }
                                }
                            }
                            const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = b64_flags });
                            const sp = try self.f.emitCallArgs(&.{ recv, fv });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_u8_to_base64"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "with") and lowered_args.items.len >= 2) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            var idx_v = lowered_args.items[0];
                            if (self.f.insts.items[idx_v].ty == .f64_t) {
                                idx_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = idx_v });
                            }
                            var val_v = lowered_args.items[1];
                            if (self.typedKind(recv)) |kind| val_v = try self.wrapTyped(kind, val_v);
                            if (self.holdsBoxedElements(recv)) val_v = try self.boxElement(val_v, try self.typeOf(args_hir[1]));
                            if (ety == .f64_t or self.f.insts.items[val_v].ty == .f64_t) {
                                val_v = try self.toF64(val_v);
                                const sp_cl = try self.f.emitCallArgs(&.{recv});
                                const cloned = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp_cl.start, .args_len = sp_cl.len });
                                const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = cloned });
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const is_neg = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = idx_v, .b = z0 });
                                const add_len = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = len_v, .b = idx_v });
                                const norm_idx = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = is_neg, .b = add_len, .c = idx_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = cloned, .b = norm_idx, .c = val_v });
                                try self.array_elem_types.put(cloned, .f64_t);
                                return cloned;
                            }
                            const sp = try self.f.emitCallArgs(&.{ recv, idx_v, val_v });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_with"), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, ety);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "toReversed")) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            const sp_cl = try self.f.emitCallArgs(&.{recv});
                            const cloned = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp_cl.start, .args_len = sp_cl.len });
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_reverse, .ty = .js_array_t, .a = cloned });
                            try self.array_elem_types.put(res, ety);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "toSorted")) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            const sp_cl = try self.f.emitCallArgs(&.{recv});
                            const cloned = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp_cl.start, .args_len = sp_cl.len });
                            if (lowered_args.items.len >= 1) {
                                const res = try self.sortWith(cloned, lowered_args.items[0], ety, try self.typeOf(mp.object));
                                try self.array_elem_types.put(res, ety);
                                return res;
                            }
                            const d0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const sp = try self.f.emitCallArgs(&.{ cloned, d0 });
                            const sort_sym = if (ety == .js_string_t) "__home_rt_packed_arr_sort_str" else if (ety == .f64_t) "__home_rt_packed_arr_sort_f64" else "__home_rt_packed_arr_sort_i64";
                            const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol(sort_sym), .args_start = sp.start, .args_len = sp.len });
                            try self.array_elem_types.put(res, ety);
                            return res;
                        }
                        if (std.mem.eql(u8, mname, "toSpliced") and lowered_args.items.len >= 1) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            const sp_cl = try self.f.emitCallArgs(&.{recv});
                            const cloned = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp_cl.start, .args_len = sp_cl.len });
                            const start_v = lowered_args.items[0];
                            const del_v = if (lowered_args.items.len >= 2)
                                lowered_args.items[1]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = cloned });
                            if (lowered_args.items.len >= 3) {
                                const ins_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = @intCast(@max(lowered_args.items.len - 2, 4)) });
                                for (lowered_args.items[2..], args_hir[2..]) |raw_iv, arg| {
                                    var iv = if (ety == .nanbox_t) try self.boxElement(raw_iv, try self.typeOf(arg)) else raw_iv;
                                    if (ety == .f64_t and self.f.insts.items[iv].ty == .i64_t) {
                                        iv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = iv });
                                    }
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = ins_arr, .b = iv });
                                }
                                const sp = try self.f.emitCallArgs(&.{ cloned, start_v, del_v, ins_arr });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_splice_insert"), .args_start = sp.start, .args_len = sp.len });
                            } else {
                                const sp = try self.f.emitCallArgs(&.{ cloned, start_v, del_v });
                                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_splice"), .args_start = sp.start, .args_len = sp.len });
                            }
                            try self.array_elem_types.put(cloned, ety);
                            return cloned;
                        }
                        if (std.mem.eql(u8, mname, "with") and lowered_args.items.len >= 2) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            const sp_cl = try self.f.emitCallArgs(&.{recv});
                            const cloned = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp_cl.start, .args_len = sp_cl.len });
                            const idx_raw = lowered_args.items[0];
                            const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = cloned });
                            const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const is_neg = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = idx_raw, .b = z });
                            const from_end = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = idx_raw, .b = len_v });
                            const norm_idx = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = is_neg, .b = from_end, .c = idx_raw });
                            var nv = lowered_args.items[1];
                            if (ety == .f64_t and self.f.insts.items[nv].ty == .i64_t) {
                                nv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = nv });
                            }
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = cloned, .b = norm_idx, .c = nv });
                            try self.array_elem_types.put(cloned, ety);
                            return cloned;
                        }
                        if (std.mem.eql(u8, mname, "keys")) {
                            const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
                            const out_k = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array_sized, .ty = .js_array_t, .a = len_v });
                            try self.array_elem_types.put(out_k, .i64_t);
                            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                            const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
                            const b_bb = try self.f.addBlock();
                            const e_bb = try self.f.addBlock();
                            const g = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g, .target_block = b_bb, .else_block = e_bb });
                            self.cur_block = b_bb;
                            const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = out_k, .b = ci, .c = ci });
                            const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
                            const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = b_bb, .else_block = e_bb });
                            self.cur_block = e_bb;
                            return out_k;
                        }
                        if (std.mem.eql(u8, mname, "values")) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            const sp_cl = try self.f.emitCallArgs(&.{recv});
                            const cloned = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp_cl.start, .args_len = sp_cl.len });
                            try self.array_elem_types.put(cloned, ety);
                            return cloned;
                        }
                        if (std.mem.eql(u8, mname, "unshift") and lowered_args.items.len >= 1) {
                            const ety = self.array_elem_types.get(recv) orelse .i64_t;
                            var last_len: ir.ValueId = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
                            // Unshift in reverse order so `arr.unshift(a, b)` places `[a, b, ...]`!
                            var ui = lowered_args.items.len;
                            while (ui > 0) {
                                ui -= 1;
                                if (ety == .f64_t) {
                                    const fv = try self.toF64(lowered_args.items[ui]);
                                    const sp = try self.f.emitCallArgs(&.{ recv, fv });
                                    last_len = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_unshift_f64"), .args_start = sp.start, .args_len = sp.len });
                                } else {
                                    const uv = lowered_args.items[ui];
                                    const sp = try self.f.emitCallArgs(&.{ recv, if (ety == .nanbox_t) try self.boxElement(uv, try self.typeOf(args_hir[ui])) else uv });
                                    last_len = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_unshift_i64"), .args_start = sp.start, .args_len = sp.len });
                                }
                            }
                            return last_len;
                        }
                    } else if (recv_ty == .js_string_t) {
                        if (std.mem.eql(u8, mname, "charAt") and lowered_args.items.len >= 1) {
                            const idx_v = lowered_args.items[0];
                            const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                            const end_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = idx_v, .b = c1 });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_substring, .ty = .js_string_t, .a = recv, .b = idx_v, .c = end_v });
                        }
                        if (std.mem.eql(u8, mname, "charCodeAt") and lowered_args.items.len >= 1) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_char_code_at, .ty = .i64_t, .a = recv, .b = lowered_args.items[0] });
                        }
                        if (std.mem.eql(u8, mname, "codePointAt") and lowered_args.items.len >= 1) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_str_code_point_at"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "indexOf") and lowered_args.items.len >= 1) {
                            if (lowered_args.items.len >= 2) {
                                const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = recv });
                                const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const raw_p = lowered_args.items[1];
                                const p_lt0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = raw_p, .b = z });
                                const p_gtl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = raw_p, .b = len_v });
                                const p_hi = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = p_gtl, .b = len_v, .c = raw_p });
                                const pos_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = p_lt0, .b = z, .c = p_hi });
                                const sub = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_slice, .ty = .js_string_t, .a = recv, .b = pos_v, .c = len_v });
                                const rel = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = sub, .b = lowered_args.items[0] });
                                const found = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = rel, .b = z });
                                const abs_pos = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = rel, .b = pos_v });
                                const m1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = found, .b = abs_pos, .c = m1 });
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = recv, .b = lowered_args.items[0] });
                        }
                        if (std.mem.eql(u8, mname, "includes") and lowered_args.items.len >= 1) {
                            var target_str = recv;
                            if (lowered_args.items.len >= 2) {
                                const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = recv });
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const raw_p = lowered_args.items[1];
                                const p_lt0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = raw_p, .b = z0 });
                                const p_gtl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = raw_p, .b = len_v });
                                const p_hi = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = p_gtl, .b = len_v, .c = raw_p });
                                const pos_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = p_lt0, .b = z0, .c = p_hi });
                                target_str = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_slice, .ty = .js_string_t, .a = recv, .b = pos_v, .c = len_v });
                            }
                            const pos = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = target_str, .b = lowered_args.items[0] });
                            const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = pos, .b = z });
                        }
                        if (std.mem.eql(u8, mname, "startsWith") and lowered_args.items.len >= 1) {
                            var target_str = recv;
                            if (lowered_args.items.len >= 2) {
                                const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = recv });
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const raw_p = lowered_args.items[1];
                                const p_lt0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = raw_p, .b = z0 });
                                const p_gtl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = raw_p, .b = len_v });
                                const p_hi = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = p_gtl, .b = len_v, .c = raw_p });
                                const pos_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = p_lt0, .b = z0, .c = p_hi });
                                target_str = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_slice, .ty = .js_string_t, .a = recv, .b = pos_v, .c = len_v });
                            }
                            const pos = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = target_str, .b = lowered_args.items[0] });
                            const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = pos, .b = z });
                        }
                        if (std.mem.eql(u8, mname, "endsWith") and lowered_args.items.len >= 1) {
                            var target_str = recv;
                            if (lowered_args.items.len >= 2) {
                                const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = recv });
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const raw_end = lowered_args.items[1];
                                const e_lt0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = raw_end, .b = z0 });
                                const e_gtl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = raw_end, .b = len_v });
                                const e_hi = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = e_gtl, .b = len_v, .c = raw_end });
                                const end_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = e_lt0, .b = z0, .c = e_hi });
                                target_str = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_slice, .ty = .js_string_t, .a = recv, .b = z0, .c = end_v });
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_ends_with, .ty = .bool_t, .a = target_str, .b = lowered_args.items[0] });
                        }
                        if (std.mem.eql(u8, mname, "trim")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_trim, .ty = .js_string_t, .a = recv });
                        }
                        if (std.mem.eql(u8, mname, "toUpperCase")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_to_upper, .ty = .js_string_t, .a = recv });
                        }
                        if (std.mem.eql(u8, mname, "toLowerCase")) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_to_lower, .ty = .js_string_t, .a = recv });
                        }
                        if (std.mem.eql(u8, mname, "repeat") and lowered_args.items.len >= 1) {
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_repeat, .ty = .js_string_t, .a = recv, .b = lowered_args.items[0] });
                        }
                        if (std.mem.eql(u8, mname, "slice") and lowered_args.items.len >= 1) {
                            const start_v = lowered_args.items[0];
                            const end_v = if (lowered_args.items.len >= 2)
                                lowered_args.items[1]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = recv });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_slice, .ty = .js_string_t, .a = recv, .b = start_v, .c = end_v });
                        }
                        if (std.mem.eql(u8, mname, "substring") and lowered_args.items.len >= 1) {
                            const start_v = lowered_args.items[0];
                            const end_v = if (lowered_args.items.len >= 2)
                                lowered_args.items[1]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = recv });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_substring, .ty = .js_string_t, .a = recv, .b = start_v, .c = end_v });
                        }
                        if (std.mem.eql(u8, mname, "at") and lowered_args.items.len >= 1) {
                            const idx_raw = lowered_args.items[0];
                            const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = recv });
                            const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const is_neg = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = idx_raw, .b = z });
                            const from_end = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = idx_raw, .b = len_v });
                            const norm_idx = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = is_neg, .b = from_end, .c = idx_raw });
                            const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                            const end_idx = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = norm_idx, .b = c1 });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_substring, .ty = .js_string_t, .a = recv, .b = norm_idx, .c = end_idx });
                        }
                        if (std.mem.eql(u8, mname, "trimStart") or std.mem.eql(u8, mname, "trimLeft")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_str_trim_start"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "trimEnd") or std.mem.eql(u8, mname, "trimRight")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_str_trim_end"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "lastIndexOf") and lowered_args.items.len >= 1) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_str_last_index_of"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "localeCompare") and lowered_args.items.len >= 1) {
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0] });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_str_cmp"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "isWellFormed")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_str_is_well_formed"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "toWellFormed")) {
                            const sp = try self.f.emitCallArgs(&.{recv});
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_str_to_well_formed"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "substr") and lowered_args.items.len >= 1) {
                            const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = recv });
                            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const raw_s = lowered_args.items[0];
                            const s_neg = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = raw_s, .b = z0 });
                            const s_from_end = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = len_v, .b = raw_s });
                            const s_clamped_neg = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_max, .ty = .i64_t, .a = s_from_end, .b = z0 });
                            const start_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = s_neg, .b = s_clamped_neg, .c = raw_s });
                            const end_v = if (lowered_args.items.len >= 2) blk_sl: {
                                const cnt = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_max, .ty = .i64_t, .a = lowered_args.items[1], .b = z0 });
                                break :blk_sl try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = start_v, .b = cnt });
                            } else len_v;
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_slice, .ty = .js_string_t, .a = recv, .b = start_v, .c = end_v });
                        }
                        if (std.mem.eql(u8, mname, "concat")) {
                            var acc_s = recv;
                            for (lowered_args.items) |arg_s| {
                                acc_s = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = acc_s, .b = arg_s });
                            }
                            return acc_s;
                        }
                        if (std.mem.eql(u8, mname, "match") and lowered_args.items.len >= 1) {
                            if (self.regex_ids.get(lowered_args.items[0])) |rx_id| {
                                const rx = &self.const_pool.regexes.items[rx_id];
                                var flags_bits: i64 = 0;
                                if (rx.flags.ignore_case) flags_bits |= 1;
                                if (rx.flags.multiline) flags_bits |= 2;
                                if (rx.flags.dot_all) flags_bits |= 4;
                                const anchored_zero: i64 = if (rx.anchored_start and !rx.flags.multiline) 1 else 0;
                                const g_flag: i64 = if (rx.flags.global) 1 else 0;
                                const fb_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = flags_bits });
                                const anc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = anchored_zero });
                                const g_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = g_flag });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], fb_v, anc_v, recv, g_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_regex_match"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .js_string_t);
                                return res;
                            }
                            if (self.dyn_regex_vals.contains(lowered_args.items[0])) {
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], recv });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_regex_match_dyn"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .js_string_t);
                                return res;
                            }
                        }
                        if (std.mem.eql(u8, mname, "search") and lowered_args.items.len >= 1) {
                            if (self.regex_ids.get(lowered_args.items[0])) |rx_id| {
                                const rx = &self.const_pool.regexes.items[rx_id];
                                var flags_bits: i64 = 0;
                                if (rx.flags.ignore_case) flags_bits |= 1;
                                if (rx.flags.multiline) flags_bits |= 2;
                                if (rx.flags.dot_all) flags_bits |= 4;
                                const anchored_zero: i64 = if (rx.anchored_start and !rx.flags.multiline) 1 else 0;
                                const fb_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = flags_bits });
                                const anc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = anchored_zero });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], fb_v, anc_v, recv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_regex_search"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (self.dyn_regex_vals.contains(lowered_args.items[0])) {
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], recv });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_regex_search_dyn"), .args_start = sp.start, .args_len = sp.len });
                            }
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .str_index_of, .ty = .i64_t, .a = recv, .b = lowered_args.items[0] });
                        }
                        if ((std.mem.eql(u8, mname, "replace") or std.mem.eql(u8, mname, "replaceAll")) and lowered_args.items.len >= 2) {
                            if (self.regex_ids.get(lowered_args.items[0])) |rx_id| {
                                const rx = &self.const_pool.regexes.items[rx_id];
                                var flags_bits: i64 = 0;
                                if (rx.flags.ignore_case) flags_bits |= 1;
                                if (rx.flags.multiline) flags_bits |= 2;
                                if (rx.flags.dot_all) flags_bits |= 4;
                                const anchored_zero: i64 = if (rx.anchored_start and !rx.flags.multiline) 1 else 0;
                                const do_all: i64 = if (std.mem.eql(u8, mname, "replaceAll") or rx.flags.global) 1 else 0;
                                const fb_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = flags_bits });
                                const anc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = anchored_zero });
                                const all_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = do_all });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], fb_v, anc_v, recv, lowered_args.items[1], all_v });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_regex_replace"), .args_start = sp.start, .args_len = sp.len });
                            }
                            if (self.dyn_regex_vals.contains(lowered_args.items[0])) {
                                const force_all = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, mname, "replaceAll")) 1 else 0 });
                                const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], recv, lowered_args.items[1], force_all });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_regex_replace_dyn"), .args_start = sp.start, .args_len = sp.len });
                            }
                            const all_flag = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, mname, "replaceAll")) 1 else 0 });
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0], lowered_args.items[1], all_flag });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_str_replace"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "split") and lowered_args.items.len >= 1) {
                            const sep_v = lowered_args.items[0];
                            if (self.regex_ids.get(sep_v)) |rx_id| {
                                const rx = &self.const_pool.regexes.items[rx_id];
                                var flags_bits: i64 = 0;
                                if (rx.flags.ignore_case) flags_bits |= 1;
                                if (rx.flags.multiline) flags_bits |= 2;
                                if (rx.flags.dot_all) flags_bits |= 4;
                                const fb_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = flags_bits });
                                const lim_v = if (lowered_args.items.len >= 2)
                                    lowered_args.items[1]
                                else
                                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
                                const sp = try self.f.emitCallArgs(&.{ sep_v, fb_v, recv, lim_v });
                                const res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_regex_split"), .args_start = sp.start, .args_len = sp.len });
                                try self.array_elem_types.put(res, .js_string_t);
                                return res;
                            }
                            const sp = try self.f.emitCallArgs(&.{ recv, sep_v });
                            var res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_str_split"), .args_start = sp.start, .args_len = sp.len });
                            if (lowered_args.items.len >= 2) {
                                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_slice, .ty = .js_array_t, .a = res, .b = z0, .c = lowered_args.items[1] });
                            }
                            try self.array_elem_types.put(res, .js_string_t);
                            return res;
                        }
                        if ((std.mem.eql(u8, mname, "padStart") or std.mem.eql(u8, mname, "padEnd")) and lowered_args.items.len >= 1) {
                            const pad_v = if (lowered_args.items.len >= 2)
                                lowered_args.items[1]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const start_flag = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, mname, "padStart")) 1 else 0 });
                            const sp = try self.f.emitCallArgs(&.{ recv, lowered_args.items[0], pad_v, start_flag });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_str_pad"), .args_start = sp.start, .args_len = sp.len });
                        }
                    } else if (recv_ty == .i64_t or recv_ty == .i32_t or recv_ty == .f64_t) {
                        if (std.mem.eql(u8, mname, "toFixed")) {
                            const fv = try self.toF64(recv);
                            const dv = if (lowered_args.items.len >= 1)
                                lowered_args.items[0]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const sp = try self.f.emitCallArgs(&.{ fv, dv });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_f64_to_fixed"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "toExponential")) {
                            const fv = try self.toF64(recv);
                            const dv = if (lowered_args.items.len >= 1)
                                lowered_args.items[0]
                            else
                                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 6 });
                            const sp = try self.f.emitCallArgs(&.{ fv, dv });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_f64_to_exponential"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "toPrecision") and lowered_args.items.len >= 1) {
                            const fv = try self.toF64(recv);
                            const sp = try self.f.emitCallArgs(&.{ fv, lowered_args.items[0] });
                            return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_f64_to_precision"), .args_start = sp.start, .args_len = sp.len });
                        }
                        if (std.mem.eql(u8, mname, "toString")) {
                            if (lowered_args.items.len >= 1) {
                                var iv = recv;
                                if (recv_ty == .f64_t) {
                                    iv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = recv });
                                }
                                const sp = try self.f.emitCallArgs(&.{ iv, lowered_args.items[0] });
                                return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_i64_to_radix_str"), .args_start = sp.start, .args_len = sp.len });
                            }
                            return self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = if (recv_ty == .f64_t) .f64_to_str else .i64_to_str,
                                .ty = .js_string_t,
                                .a = recv,
                            });
                        }
                        if (std.mem.eql(u8, mname, "valueOf")) return recv;
                    }
                    if ((recv_ty == .bool_t or recv_ty == .js_string_t) and std.mem.eql(u8, mname, "valueOf")) {
                        return recv;
                    }

                    // 4. Closed-world devirtualized OR polymorphic method dispatch!
                    // When no subclass overrides `mname`, stays 100% zero-overhead direct `call_static`.
                    // When subclasses of `sid` override `mname`, dispatches dynamically on runtime `shape_id`!
                    if (self.shapeOfValue(mp.object, recv)) |sid| {
                        if (sid > 0 and sid <= self.sema.shapes.items.len) {
                            const base_sym_owned = (try self.resolveMethodSymbol(sid, mname)) orelse
                                try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ self.sema.shapes.items[sid - 1].name, mname });
                            defer self.allocator.free(base_sym_owned);
                            var m_args: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                            defer m_args.deinit(self.allocator);
                            try m_args.append(self.allocator, recv);
                            try m_args.appendSlice(self.allocator, lowered_args.items);
                            const rty = self.ctx.fn_return_types.get(base_sym_owned) orelse .i64_t;

                            if (self.sema.isMethodOverridden(sid, mname)) {
                                // Collect all descendant shapes of `sid` whose resolved method differs from `base_sym_owned`.
                                const DispatchEntry = struct { sub_sid: sema_mod.ShapeId, sym: []u8 };
                                var overrides: std.ArrayListUnmanaged(DispatchEntry) = .empty;
                                defer {
                                    for (overrides.items) |ov| self.allocator.free(ov.sym);
                                    overrides.deinit(self.allocator);
                                }
                                for (self.sema.shapes.items) |*sub_sh| {
                                    if (!sub_sh.is_class or sub_sh.id == sid) continue;
                                    var is_desc = false;
                                    var walk = sub_sh.parent_shape;
                                    var wsteps: usize = 0;
                                    while (walk != null and wsteps < 32) : (wsteps += 1) {
                                        if (walk.? == sid) {
                                            is_desc = true;
                                            break;
                                        }
                                        walk = if (walk.? > 0 and walk.? <= self.sema.shapes.items.len) self.sema.shapes.items[walk.? - 1].parent_shape else null;
                                    }
                                    if (!is_desc) continue;
                                    if (try self.resolveMethodSymbol(sub_sh.id, mname)) |sub_sym| {
                                        if (!std.mem.eql(u8, sub_sym, base_sym_owned)) {
                                            try overrides.append(self.allocator, .{ .sub_sid = sub_sh.id, .sym = sub_sym });
                                        } else {
                                            self.allocator.free(sub_sym);
                                        }
                                    }
                                }
                                if (overrides.items.len > 0) {
                                    const sp_sh = try self.f.emitCallArgs(&.{recv});
                                    const rt_sid = try self.f.emit(self.cur_block, .{
                                        .id = 0,
                                        .op = .call_static,
                                        .ty = .i64_t,
                                        .symbol = try self.f.internSymbol("__home_rt_obj_get_shape_id"),
                                        .args_start = sp_sh.start,
                                        .args_len = sp_sh.len,
                                    });
                                    // An integer base method may be overridden by one returning f64: use f64 for all of them.
                                    var res_ty = rty;
                                    if (rty == .i64_t) {
                                        for (overrides.items) |ov| {
                                            if (self.ctx.fn_return_types.get(ov.sym) == .f64_t) res_ty = .f64_t;
                                        }
                                    }
                                    const res_slot: ?ir.ValueId = if (rty != .void_t)
                                        try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = res_ty, .imm_i64 = 1 })
                                    else
                                        null;
                                    const done_bb = try self.f.addBlock();
                                    for (overrides.items) |ov| {
                                        const match_bb = try self.f.addBlock();
                                        const next_bb = try self.f.addBlock();
                                        const ov_id_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = ov.sub_sid });
                                        const eq_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = rt_sid, .b = ov_id_v });
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = eq_v, .target_block = match_bb, .else_block = next_bb });
                                        self.cur_block = match_bb;
                                        var ov_args = try m_args.clone(self.allocator);
                                        defer ov_args.deinit(self.allocator);
                                        try self.fillDefaults(ov.sym, &ov_args, args_hir, true);
                                        try self.coerceCallArgs(ov.sym, ov_args.items);
                                        const ov_span = try self.f.emitCallArgs(ov_args.items);
                                        const ov_rty = self.ctx.fn_return_types.get(ov.sym) orelse rty;
                                        var ov_v = try self.f.emit(self.cur_block, .{
                                            .id = 0,
                                            .op = .call_static,
                                            .ty = ov_rty,
                                            .symbol = try self.f.internSymbol(ov.sym),
                                            .args_start = ov_span.start,
                                            .args_len = ov_span.len,
                                            .catch_block = self.active_catch_block,
                                        });
                                        if (res_slot) |rs| {
                                            if (res_ty == .f64_t and ov_rty == .i64_t) {
                                                ov_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = ov_v });
                                            }
                                            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = rs, .b = ov_v });
                                        }
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
                                        self.cur_block = next_bb;
                                    }
                                    // Fallback to base class method implementation.
                                    try self.fillDefaults(base_sym_owned, &m_args, args_hir, true);
                                    try self.coerceCallArgs(base_sym_owned, m_args.items);
                                    const base_span = try self.f.emitCallArgs(m_args.items);
                                    var base_v = try self.f.emit(self.cur_block, .{
                                        .id = 0,
                                        .op = .call_static,
                                        .ty = rty,
                                        .symbol = try self.f.internSymbol(base_sym_owned),
                                        .args_start = base_span.start,
                                        .args_len = base_span.len,
                                        .catch_block = self.active_catch_block,
                                    });
                                    if (res_slot) |rs| {
                                        if (res_ty == .f64_t and rty == .i64_t) base_v = try self.toF64(base_v);
                                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = rs, .b = base_v });
                                    }
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done_bb });
                                    self.cur_block = done_bb;
                                    if (res_slot) |rs| {
                                        const loaded = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = res_ty, .a = rs });
                                        if (self.ctx.fn_return_shapes.get(base_sym_owned)) |rsid| try self.val_shapes.put(loaded, rsid);
                                        return loaded;
                                    }
                                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                                }
                            }

                            try self.fillDefaults(base_sym_owned, &m_args, args_hir, true);
                            try self.coerceCallArgs(base_sym_owned, m_args.items);
                            const m_span = try self.f.emitCallArgs(m_args.items);
                            const m_sym = try self.f.internSymbol(base_sym_owned);
                            const call_v = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_static,
                                .ty = rty,
                                .symbol = m_sym,
                                .args_start = m_span.start,
                                .args_len = m_span.len,
                                .catch_block = self.active_catch_block,
                            });
                            if (self.ctx.fn_return_shapes.get(base_sym_owned)) |rsid| {
                                try self.val_shapes.put(call_v, rsid);
                            }
                            return call_v;
                        }
                    }
                }

                if (identText(self.hir, self.sint, cp.callee)) |fname| {
                    // `super(...)` constructor call inside subclass constructor!
                    if (std.mem.eql(u8, fname, "super")) {
                        if (self.class_name) |cname| {
                            if (self.sema.class_to_shape.get(cname)) |sid| {
                                if (sid > 0 and sid <= self.sema.shapes.items.len) {
                                    if (self.sema.shapes.items[sid - 1].parent_shape) |psid| {
                                        if (psid > 0 and psid <= self.sema.shapes.items.len) {
                                            if (self.findInheritedCtorClass(self.sema.shapes.items[psid - 1].name)) |p_ctor_cls| {
                                                const this_v = self.env.get("this") orelse try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                                var c_args: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                                                defer c_args.deinit(self.allocator);
                                                try c_args.append(self.allocator, this_v);
                                                try c_args.appendSlice(self.allocator, lowered_args.items);
                                                const ctor_sym = try std.fmt.allocPrint(self.allocator, "{s}__ctor", .{p_ctor_cls});
                                                defer self.allocator.free(ctor_sym);
                                                try self.fillDefaults(ctor_sym, &c_args, args_hir, true);
                                                try self.coerceCallArgs(ctor_sym, c_args.items);
                                                const c_span = try self.f.emitCallArgs(c_args.items);
                                                const interned = try self.f.internSymbol(ctor_sym);
                                                _ = try self.f.emit(self.cur_block, .{
                                                    .id = 0,
                                                    .op = .call_static,
                                                    .ty = .void_t,
                                                    .symbol = interned,
                                                    .args_start = c_span.start,
                                                    .args_len = c_span.len,
                                                    .catch_block = self.active_catch_block,
                                                });
                                                return this_v;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                    }
                    if (try self.lowerTimerCall(fname, lowered_args.items)) |v| return v;
                    // Built-in global conversions & IEEE-754 predicates: String(), Number(), Boolean(), isNaN(), isFinite()!
                    if (try self.lowerConversion(fname, lowered_args.items)) |v| return v;
                    if (std.mem.eql(u8, fname, "BigInt") and lowered_args.items.len >= 1) {
                        const av = lowered_args.items[0];
                        const out_v: ir.ValueId = if (self.hir.kindOf(args_hir[0]) == .literal_string) blk_s: {
                            const raw_s = self.sint.get(hir_mod.literalStringOf(self.hir, args_hir[0]).value);
                            const ck = try cookStringLiteral(self.allocator, raw_s);
                            defer ck.deinit(self.allocator);
                            if (parseBigIntI64(ck.text)) |iv| {
                                break :blk_s try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = iv });
                            }
                            const c0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const sp = try self.f.emitCallArgs(&.{ av, c0 });
                            const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_parse_int"), .args_start = sp.start, .args_len = sp.len });
                            break :blk_s try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = fv });
                        } else switch (self.f.insts.items[av].ty) {
                            .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = av }),
                            .bool_t => blk_b: {
                                const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                break :blk_b try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = av, .b = z });
                            },
                            .js_string_t => blk_rs: {
                                const c0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                const sp = try self.f.emitCallArgs(&.{ av, c0 });
                                const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_parse_int"), .args_start = sp.start, .args_len = sp.len });
                                break :blk_rs try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = fv });
                            },
                            else => av,
                        };
                        try self.bigint_vals.put(out_v, {});
                        return out_v;
                    }
                    if (isBuiltinErrorName(fname)) {
                        const msg_v: ?ir.ValueId = if (lowered_args.items.len >= 1) lowered_args.items[0] else null;
                        return self.emitBuiltinError(fname, msg_v);
                    }
                    if ((std.mem.eql(u8, fname, "encodeURIComponent") or std.mem.eql(u8, fname, "encodeURI")) and lowered_args.items.len >= 1) {
                        const is_comp = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, fname, "encodeURIComponent")) 1 else 0 });
                        const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], is_comp });
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_uri_encode"), .args_start = sp.start, .args_len = sp.len });
                    }
                    if ((std.mem.eql(u8, fname, "decodeURIComponent") or std.mem.eql(u8, fname, "decodeURI")) and lowered_args.items.len >= 1) {
                        const is_comp = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (std.mem.eql(u8, fname, "decodeURIComponent")) 1 else 0 });
                        const sp = try self.f.emitCallArgs(&.{ lowered_args.items[0], is_comp });
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_uri_decode"), .args_start = sp.start, .args_len = sp.len });
                    }
                    if (std.mem.eql(u8, fname, "structuredClone") and lowered_args.items.len >= 1) {
                        return self.emitStructuredClone(args_hir[0], lowered_args.items[0], 0);
                    }
                    if (std.mem.eql(u8, fname, "btoa") and lowered_args.items.len >= 1) {
                        const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_b64_encode"), .args_start = sp.start, .args_len = sp.len });
                    }
                    if (std.mem.eql(u8, fname, "atob") and lowered_args.items.len >= 1) {
                        const sp = try self.f.emitCallArgs(&.{lowered_args.items[0]});
                        return self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_b64_decode"), .args_start = sp.start, .args_len = sp.len });
                    }
                    // Direct call to local arrow function alias -> zero indirect call overhead!
                    if (self.local_fn_aliases.get(fname)) |alias_sym| {
                        try self.fillDefaults(alias_sym, &lowered_args, args_hir, false);
                        try self.coerceCallArgs(alias_sym, lowered_args.items);
                        const arg_span = try self.f.emitCallArgs(lowered_args.items);
                        const sym = try self.f.internSymbol(alias_sym);
                        const rty = self.ctx.fn_return_types.get(alias_sym) orelse .i64_t;
                        return self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = rty,
                            .symbol = sym,
                            .args_start = arg_span.start,
                            .args_len = arg_span.len,
                            .catch_block = self.active_catch_block,
                        });
                    }
                    // Indirect call through a first-class function parameter / variable (`fn_cb(x)`)!
                    // Such a name hides a function of the program.
                    if (self.isVariable(fname)) {
                        const clo_v = try self.lowerExpr(cp.callee);
                        if (self.known_closures.get(clo_v)) |known| {
                            try self.fillDefaults(known.symbol, &lowered_args, args_hir, false);
                            try self.coerceCallArgs(known.symbol, lowered_args.items);
                            const span = try self.f.emitCallArgs(lowered_args.items);
                            return self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_closure,
                                .ty = self.ctx.fn_return_types.get(known.symbol) orelse .i64_t,
                                .a = known.direct,
                                .args_start = span.start,
                                .args_len = span.len,
                                .catch_block = self.active_catch_block,
                            });
                        }
                        return self.callUnknownAt(id, clo_v, lowered_args.items);
                    }
                    // Supply omitted trailing parameter default values (`function f(a, b = 10)`) and pack `...rest` parameters!
                    if (self.ctx.fn_decls.get(fname)) |fref| {
                        const params = hir_mod.fnParams(&fref.mod.hir, fref.node);
                        const has_rest = params.len > 0 and hir_mod.parameterOf(&fref.mod.hir, params[params.len - 1]).flags.is_rest;
                        if (has_rest) {
                            const rest_idx = params.len - 1;
                            const rest_pp = hir_mod.parameterOf(&fref.mod.hir, params[rest_idx]);
                            var rest_ety: ir.ValType = .i64_t;
                            if (rest_pp.type_annotation != hir_mod.none_node_id and fref.mod.hir.kindOf(rest_pp.type_annotation) == .array_type) {
                                const at = hir_mod.arrayTypeOf(&fref.mod.hir, rest_pp.type_annotation);
                                const et = typeFromHir(&fref.mod.hir, &fref.mod.sint, at.element, self.sema);
                                const holds_f64 = et == .f64_t or (self.ctx.flow.?.float_arrays and (try self.ctx.types.?.fromNode(fref.mod, rest_pp.type_annotation)).element() == .number);
                                rest_ety = if (holds_f64) .f64_t else if (et == .js_string_t) .js_string_t else .i64_t;
                            }
                            while (lowered_args.items.len < rest_idx) {
                                const pp = hir_mod.parameterOf(&fref.mod.hir, params[lowered_args.items.len]);
                                if (pp.default_value != hir_mod.none_node_id) {
                                    const dv: ?ir.ValueId = if (fref.mod == self.mod)
                                        try self.lowerExpr(pp.default_value)
                                    else
                                        try self.lowerCrossModConst(&fref.mod.hir, &fref.mod.sint, pp.default_value);
                                    if (dv) |v| try lowered_args.append(self.allocator, v) else break;
                                } else {
                                    try lowered_args.append(self.allocator, try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 }));
                                }
                            }
                            const trailing = lowered_args.items[rest_idx..];
                            const rest_arr = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .alloc_packed_array,
                                .ty = .js_array_t,
                                .imm_i64 = @intCast(@max(trailing.len, 4)),
                            });
                            try self.array_elem_types.put(rest_arr, rest_ety);
                            for (trailing, 0..) |raw_tv, ti| {
                                const orig_idx = rest_idx + ti;
                                if (orig_idx < args_hir.len and self.hir.kindOf(args_hir[orig_idx]) == .spread and self.f.insts.items[raw_tv].ty == .js_array_t) {
                                    const sety = self.array_elem_types.get(raw_tv) orelse .i64_t;
                                    const slen = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = raw_tv });
                                    const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                                    const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                                    const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
                                    const b_bb = try self.f.addBlock();
                                    const e_bb = try self.f.addBlock();
                                    const g = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = slen });
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g, .target_block = b_bb, .else_block = e_bb });
                                    self.cur_block = b_bb;
                                    const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
                                    var sev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = sety, .a = raw_tv, .b = ci });
                                    if (rest_ety == .f64_t and sety == .i64_t) sev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = sev });
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = rest_arr, .b = sev });
                                    const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
                                    const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = slen });
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = b_bb, .else_block = e_bb });
                                    self.cur_block = e_bb;
                                } else {
                                    var tv = raw_tv;
                                    if (rest_ety == .f64_t and self.f.insts.items[tv].ty == .i64_t) {
                                        tv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = tv });
                                    }
                                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = rest_arr, .b = tv });
                                }
                            }
                            lowered_args.shrinkRetainingCapacity(rest_idx);
                            try lowered_args.append(self.allocator, rest_arr);
                        } else {
                            try self.fillDefaults(fname, &lowered_args, args_hir, false);
                        }
                    }
                    try self.coerceCallArgs(fname, lowered_args.items);
                    const arg_span = try self.f.emitCallArgs(lowered_args.items);
                    const sym = try self.f.internSymbol(fname);
                    const rty = self.ctx.fn_return_types.get(fname) orelse .i64_t;
                    const call_v = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = rty,
                        .symbol = sym,
                        .args_start = arg_span.start,
                        .args_len = arg_span.len,
                        .catch_block = self.active_catch_block,
                    });
                    if (self.ctx.fn_return_shapes.get(fname)) |rsid| {
                        try self.val_shapes.put(call_v, rsid);
                    }
                    if (self.ctx.fn_return_arr_types.get(fname)) |aet| {
                        try self.array_elem_types.put(call_v, aet);
                    }
                    if (self.ctx.fn_return_arr_shapes.get(fname)) |asid| {
                        try self.array_elem_shapes.put(call_v, asid);
                    }
                    return call_v;
                }
                // Indirect call on expression callee (curried closure `makeAdder(5)(10)` or IIFE `((x) => x + 1)(41)`)!
                const callee_k = self.hir.kindOf(cp.callee);
                if (callee_k == .call_expr or callee_k == .arrow_fn or callee_k == .fn_expr or callee_k == .conditional) {
                    const clo_v = try self.lowerExpr(cp.callee);
                    return self.callUnknownAt(id, clo_v, lowered_args.items);
                }
                const arg_span = try self.f.emitCallArgs(lowered_args.items);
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

    fn lowerClosureFunction(self: *FnBuilder, fn_node: NodeId, tag: []const u8) !struct { sym_name: []const u8, closure_val: ir.ValueId, has_captures: bool } {
        const fp = hir_mod.fnDeclOf(self.hir, fn_node);
        const is_arrow = (self.hir.kindOf(fn_node) == .arrow_fn);
        // Collect parameter names to exclude from free-variable capture scan.
        var param_set = std.StringHashMap(void).init(self.allocator);
        defer param_set.deinit();
        for (hir_mod.fnParams(self.hir, fn_node)) |pid| {
            if (identText(self.hir, self.sint, hir_mod.parameterOf(self.hir, pid).name)) |pn| {
                try param_set.put(pn, {});
            }
        }
        var cap_names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer cap_names.deinit(self.allocator);
        var cap_seen = std.StringHashMap(void).init(self.allocator);
        defer cap_seen.deinit();
        try self.collectFreeCaptures(fp.body, &param_set, &cap_seen, &cap_names, is_arrow);

        var cap_specs: std.ArrayListUnmanaged(CaptureSpec) = .empty;
        defer cap_specs.deinit(self.allocator);
        var cap_vals: std.ArrayListUnmanaged(ir.ValueId) = .empty;
        defer cap_vals.deinit(self.allocator);

        for (cap_names.items) |cname| {
            // 1. Already boxed into a shared mutable cell -> pass the cell pointer directly!
            if (self.boxed_cells.get(cname)) |cell| {
                const cty = self.boxed_cell_types.get(cname) orelse .i64_t;
                try cap_specs.append(self.allocator, .{
                    .name = cname,
                    .ty = .aot_obj_t,
                    .is_cell = true,
                    .cell_ty = cty,
                    .notes = self.notesOf(cell),
                    .shape_id = self.local_shapes.get(cname),
                });
                try cap_vals.append(self.allocator, cell);
                continue;
            }
            // 2. Mutable outer local that is mutated inside the closure -> promote to a shared 1-slot cell!
            if (self.mutable_locals.get(cname)) |slot| {
                const slot_ty = self.f.insts.items[slot].ty;
                const cur_val = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = slot_ty, .a = slot });
                if (try self.isVarMutatedInHir(fp.body, cname)) {
                    const cell = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .alloc_aot_obj,
                        .ty = .aot_obj_t,
                        .imm_i64 = 1,
                    });
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .store_field,
                        .ty = .void_t,
                        .a = cell,
                        .b = cur_val,
                        .slot_index = 0,
                    });
                    try self.boxed_cells.put(cname, cell);
                    try self.boxed_cell_types.put(cname, slot_ty);
                    try self.cell_slots.put(cell, slot);
                    try self.copyNotes(slot, cell);
                    _ = self.mutable_locals.remove(cname);
                    try cap_specs.append(self.allocator, .{
                        .name = cname,
                        .ty = .aot_obj_t,
                        .is_cell = true,
                        .cell_ty = slot_ty,
                        .notes = self.notesOf(slot),
                        .shape_id = self.local_shapes.get(cname),
                    });
                    try cap_vals.append(self.allocator, cell);
                    continue;
                }
                const cshape = self.local_shapes.get(cname) orelse self.val_shapes.get(cur_val);
                try cap_specs.append(self.allocator, .{
                    .name = cname,
                    .ty = slot_ty,
                    .shape_id = cshape,
                    .notes = self.notesOf(slot),
                });
                try cap_vals.append(self.allocator, cur_val);
                continue;
            }
            const cval = self.env.get(cname) orelse continue;
            const cty = self.f.insts.items[cval].ty;
            const cshape = self.local_shapes.get(cname) orelse self.val_shapes.get(cval);
            try cap_specs.append(self.allocator, .{
                .name = cname,
                .ty = cty,
                .shape_id = cshape,
                .notes = self.notesOf(cval),
            });
            try cap_vals.append(self.allocator, cval);
        }

        const sym_owned = try std.fmt.allocPrint(self.allocator, "__fn_{s}_{d}", .{ tag, self.ctx.anon_fn_counter });
        self.ctx.anon_fn_counter += 1;
        try self.ctx.owned_keys.append(self.allocator, sym_owned);
        try self.ctx.declareClosure(self.mod, sym_owned, tag, fn_node, &self.scope());
        var anon_f = try self.ctx.lowerFunctionWithCaptures(self.mod, sym_owned, fn_node, null, cap_specs.items, &self.local_types);
        errdefer anon_f.deinit();
        try self.ctx.module_ir.functions.append(self.allocator, anon_f);

        var env_ptr: ir.ValueId = ir.NONE_VAL;
        if (cap_vals.items.len > 0) {
            env_ptr = try self.f.emit(self.cur_block, .{
                .id = 0,
                .op = .alloc_aot_obj,
                .ty = .aot_obj_t,
                .imm_i64 = @intCast(cap_vals.items.len),
            });
            for (cap_vals.items, 0..) |cv, ci| {
                _ = try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .store_field,
                    .ty = .void_t,
                    .a = env_ptr,
                    .b = cv,
                    .slot_index = @intCast(ci),
                });
            }
        }
        const clo = try self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .alloc_closure,
            .ty = .js_closure_t,
            .a = env_ptr,
            .symbol = try self.f.internSymbol(try self.ctx.callbackSymbol(sym_owned, env_ptr != ir.NONE_VAL)),
        });
        if (env_ptr != ir.NONE_VAL) {
            const direct = if (self.ctx.callback_adapters.contains(sym_owned))
                try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_closure, .ty = .js_closure_t, .a = env_ptr, .symbol = try self.f.internSymbol(sym_owned) })
            else
                clo;
            try self.known_closures.put(clo, .{ .symbol = sym_owned, .direct = direct });
        }
        return .{ .sym_name = sym_owned, .closure_val = clo, .has_captures = cap_vals.items.len > 0 };
    }

    fn isVarMutatedInHir(self: *FnBuilder, node: NodeId, target: []const u8) anyerror!bool {
        if (node == hir_mod.none_node_id) return false;
        const assigned_to: NodeId = switch (self.hir.kindOf(node)) {
            .assignment => hir_mod.assignmentOf(self.hir, node).target,
            .update_op => self.hir.update_payloads.items[self.hir.payloads.items[node]].operand,
            else => hir_mod.none_node_id,
        };
        if (identText(self.hir, self.sint, assigned_to)) |name| if (std.mem.eql(u8, name, target)) return true;
        var children: std.ArrayListUnmanaged(NodeId) = .empty;
        defer children.deinit(self.allocator);
        try appendChildren(self.allocator, self.hir, node, &children);
        for (children.items) |child| if (try self.isVarMutatedInHir(child, target)) return true;
        return false;
    }

    fn collectFreeCaptures(
        self: *FnBuilder,
        node: NodeId,
        bound: *std.StringHashMap(void),
        seen: *std.StringHashMap(void),
        out: *std.ArrayListUnmanaged([]const u8),
        capture_this: bool,
    ) anyerror!void {
        if (node == hir_mod.none_node_id) return;
        switch (self.hir.kindOf(node)) {
            .this_expr => {
                if (capture_this and !seen.contains("this") and self.env.contains("this")) {
                    try seen.put("this", {});
                    try out.append(self.allocator, "this");
                }
            },
            .identifier => {
                const name = identText(self.hir, self.sint, node) orelse return;
                if (bound.contains(name) or seen.contains(name)) return;
                if (self.env.contains(name) or self.mutable_locals.contains(name) or self.boxed_cells.contains(name)) {
                    try seen.put(name, {});
                    try out.append(self.allocator, name);
                }
            },
            .block_stmt => {
                var block_bound = try bound.clone();
                defer block_bound.deinit();
                for (hir_mod.blockStmts(self.hir, node)) |s| try self.collectFreeCaptures(s, &block_bound, seen, out, capture_this);
            },
            .let_decl, .const_decl, .var_decl => {
                const vp = hir_mod.varDeclOf(self.hir, node);
                try self.collectFreeCaptures(vp.init, bound, seen, out, capture_this);
                if (identText(self.hir, self.sint, vp.name)) |vn| try bound.put(vn, {});
            },
            .return_stmt => try self.collectFreeCaptures(hir_mod.returnOf(self.hir, node).value, bound, seen, out, capture_this),
            .throw_stmt => try self.collectFreeCaptures(hir_mod.throwOf(self.hir, node).value, bound, seen, out, capture_this),
            .binary_op => {
                const bp = hir_mod.binopOf(self.hir, node);
                try self.collectFreeCaptures(bp.lhs, bound, seen, out, capture_this);
                try self.collectFreeCaptures(bp.rhs, bound, seen, out, capture_this);
            },
            .logical_op => {
                const lp = hir_mod.logicalOf(self.hir, node);
                try self.collectFreeCaptures(lp.lhs, bound, seen, out, capture_this);
                try self.collectFreeCaptures(lp.rhs, bound, seen, out, capture_this);
            },
            .unary_op => try self.collectFreeCaptures(hir_mod.unaryOf(self.hir, node).operand, bound, seen, out, capture_this),
            .update_op => try self.collectFreeCaptures(self.hir.update_payloads.items[self.hir.payloads.items[node]].operand, bound, seen, out, capture_this),
            .as_expr, .satisfies_expr, .type_assertion, .non_null_expr => try self.collectFreeCaptures(hir_mod.asExpressionOf(self.hir, node).expr, bound, seen, out, capture_this),
            .spread => try self.collectFreeCaptures(hir_mod.spreadOf(self.hir, node).expression, bound, seen, out, capture_this),
            .conditional => {
                const cp = hir_mod.conditionalOf(self.hir, node);
                try self.collectFreeCaptures(cp.cond, bound, seen, out, capture_this);
                try self.collectFreeCaptures(cp.then_branch, bound, seen, out, capture_this);
                try self.collectFreeCaptures(cp.else_branch, bound, seen, out, capture_this);
            },
            .call_expr, .new_expr => {
                const cp = hir_mod.callOf(self.hir, node);
                try self.collectFreeCaptures(cp.callee, bound, seen, out, capture_this);
                for (hir_mod.callArgs(self.hir, node)) |a| try self.collectFreeCaptures(a, bound, seen, out, capture_this);
            },
            .member_access => try self.collectFreeCaptures(hir_mod.memberOf(self.hir, node).object, bound, seen, out, capture_this),
            .element_access => {
                const ep = hir_mod.elementOf(self.hir, node);
                try self.collectFreeCaptures(ep.object, bound, seen, out, capture_this);
                try self.collectFreeCaptures(ep.index, bound, seen, out, capture_this);
            },
            .assignment => {
                const ap = hir_mod.assignmentOf(self.hir, node);
                try self.collectFreeCaptures(ap.target, bound, seen, out, capture_this);
                try self.collectFreeCaptures(ap.value, bound, seen, out, capture_this);
            },
            .if_stmt => {
                const ip = hir_mod.ifOf(self.hir, node);
                try self.collectFreeCaptures(ip.cond, bound, seen, out, capture_this);
                try self.collectFreeCaptures(ip.then_branch, bound, seen, out, capture_this);
                try self.collectFreeCaptures(ip.else_branch, bound, seen, out, capture_this);
            },
            .while_stmt, .do_while_stmt => {
                const wp = hir_mod.whileOf(self.hir, node);
                try self.collectFreeCaptures(wp.cond, bound, seen, out, capture_this);
                try self.collectFreeCaptures(wp.body, bound, seen, out, capture_this);
            },
            .for_stmt => {
                var for_bound = try bound.clone();
                defer for_bound.deinit();
                const fp = hir_mod.forStmtOf(self.hir, node);
                try self.collectFreeCaptures(fp.init, &for_bound, seen, out, capture_this);
                try self.collectFreeCaptures(fp.cond, &for_bound, seen, out, capture_this);
                try self.collectFreeCaptures(fp.update, &for_bound, seen, out, capture_this);
                try self.collectFreeCaptures(fp.body, &for_bound, seen, out, capture_this);
            },
            .for_of_stmt, .for_in_stmt => {
                var for_bound = try bound.clone();
                defer for_bound.deinit();
                const fp = hir_mod.forInOf(self.hir, node);
                try self.collectFreeCaptures(fp.source, &for_bound, seen, out, capture_this);
                if (self.hir.kindOf(fp.target) == .let_decl or self.hir.kindOf(fp.target) == .const_decl or self.hir.kindOf(fp.target) == .var_decl) {
                    if (identText(self.hir, self.sint, hir_mod.varDeclOf(self.hir, fp.target).name)) |vn| try for_bound.put(vn, {});
                }
                try self.collectFreeCaptures(fp.body, &for_bound, seen, out, capture_this);
            },
            .try_stmt => {
                const tp = hir_mod.tryOf(self.hir, node);
                try self.collectFreeCaptures(tp.block, bound, seen, out, capture_this);
                var catch_bound = try bound.clone();
                defer catch_bound.deinit();
                if (identText(self.hir, self.sint, tp.catch_param)) |ep| try catch_bound.put(ep, {});
                try self.collectFreeCaptures(tp.catch_block, &catch_bound, seen, out, capture_this);
                try self.collectFreeCaptures(tp.finally_block, bound, seen, out, capture_this);
            },
            .switch_stmt => {
                const sp = hir_mod.switchOf(self.hir, node);
                try self.collectFreeCaptures(sp.discriminant, bound, seen, out, capture_this);
                for (self.hir.childSlice(sp.cases_start, sp.cases_len)) |cid| {
                    const cp = hir_mod.switchCaseOf(self.hir, cid);
                    try self.collectFreeCaptures(cp.value, bound, seen, out, capture_this);
                    for (self.hir.childSlice(cp.stmts_start, cp.stmts_len)) |st| {
                        try self.collectFreeCaptures(st, bound, seen, out, capture_this);
                    }
                }
            },
            .object_literal => {
                const ol = hir_mod.objectLiteralOf(self.hir, node);
                for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                    if (self.hir.kindOf(pid) == .object_property) {
                        const op = hir_mod.objectPropertyOf(self.hir, pid);
                        if (op.is_computed) try self.collectFreeCaptures(op.key, bound, seen, out, capture_this);
                        try self.collectFreeCaptures(op.value, bound, seen, out, capture_this);
                    } else if (self.hir.kindOf(pid) == .spread) {
                        try self.collectFreeCaptures(hir_mod.spreadOf(self.hir, pid).expression, bound, seen, out, capture_this);
                    }
                }
            },
            .template_literal => {
                for (hir_mod.templateLiteralExprs(self.hir, node)) |e| try self.collectFreeCaptures(e, bound, seen, out, capture_this);
            },
            .array_literal => {
                const al = hir_mod.arrayLiteralOf(self.hir, node);
                for (self.hir.childSlice(al.elements_start, al.elements_len)) |e| try self.collectFreeCaptures(e, bound, seen, out, capture_this);
            },
            .arrow_fn, .fn_expr, .fn_decl => {
                var inner_bound = try bound.clone();
                defer inner_bound.deinit();
                const inner_fp = hir_mod.fnDeclOf(self.hir, node);
                if (identText(self.hir, self.sint, inner_fp.name)) |fn_n| try inner_bound.put(fn_n, {});
                for (hir_mod.fnParams(self.hir, node)) |pid| {
                    if (identText(self.hir, self.sint, hir_mod.parameterOf(self.hir, pid).name)) |pn| try inner_bound.put(pn, {});
                }
                const inner_cap_this = capture_this and (self.hir.kindOf(node) == .arrow_fn);
                try self.collectFreeCaptures(inner_fp.body, &inner_bound, seen, out, inner_cap_this);
            },
            else => {},
        }
    }

    fn detectSortDirection(hir: *const Hir, sint: *const StringInterner, cb_node: NodeId) ?bool {
        const fp = hir_mod.fnDeclOf(hir, cb_node);
        const params = hir_mod.fnParams(hir, cb_node);
        if (params.len != 2 or fp.body == hir_mod.none_node_id) return null;
        const p0 = identText(hir, sint, hir_mod.parameterOf(hir, params[0]).name) orelse return null;
        const p1 = identText(hir, sint, hir_mod.parameterOf(hir, params[1]).name) orelse return null;
        if (hir.kindOf(fp.body) == .binary_op) {
            const bp = hir_mod.binopOf(hir, fp.body);
            if (bp.op == .sub) {
                const l = identText(hir, sint, bp.lhs) orelse return null;
                const r = identText(hir, sint, bp.rhs) orelse return null;
                if (std.mem.eql(u8, l, p0) and std.mem.eql(u8, r, p1)) return false; // ascending
                if (std.mem.eql(u8, l, p1) and std.mem.eql(u8, r, p0)) return true; // descending
            }
        }
        return null;
    }

    fn lowerArrayFromMapFn(self: *FnBuilder, src_node: NodeId, cb_node: NodeId) anyerror!ir.ValueId {
        // Fast path: `Array.from({ length: N }, (_, i) => expr)` -> zero-allocation counted loop!
        if (self.hir.kindOf(src_node) == .object_literal) {
            const ol = hir_mod.objectLiteralOf(self.hir, src_node);
            const props = self.hir.childSlice(ol.props_start, ol.props_len);
            var len_node: NodeId = hir_mod.none_node_id;
            for (props) |pid| {
                if (self.hir.kindOf(pid) != .object_property) continue;
                const op = hir_mod.objectPropertyOf(self.hir, pid);
                if (identText(self.hir, self.sint, op.key)) |kn| {
                    if (std.mem.eql(u8, kn, "length") and op.value != hir_mod.none_node_id) {
                        len_node = op.value;
                        break;
                    }
                }
            }
            if (len_node != hir_mod.none_node_id) {
                var len_v = try self.lowerExpr(len_node);
                if (self.f.insts.items[len_v].ty == .f64_t) {
                    len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = len_v });
                }
                const out_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = 16 });
                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
                const body_bb = try self.f.addBlock();
                const exit_bb = try self.f.addBlock();
                const g0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g0, .target_block = body_bb, .else_block = exit_bb });

                self.cur_block = body_bb;
                const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
                const undef_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
                const mapped = try self.evalCallback(cb_node, &.{ undef_v, ci }, &.{ .nothing, .number }, .i64_t);
                const mty = self.f.insts.items[mapped].ty;
                try self.array_elem_types.put(out_arr, mty);
                if (mty == .js_array_t) try self.nested_array_elem_types.put(out_arr, self.array_elem_types.get(mapped) orelse .i64_t);
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = out_arr, .b = mapped });
                const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
                const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = body_bb, .else_block = exit_bb });
                self.cur_block = exit_bb;
                return out_arr;
            }
        }
        // Iterable `Array.from(arrOrSetOrStr, mapFn)` -> convert to packed array + inline `.map`!
        var src = try self.lowerExpr(src_node);
        const sty = self.f.insts.items[src].ty;
        if (sty == .js_string_t) {
            const empty_sid = try self.ctx.module_ir.addString("");
            const empty_s = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = empty_sid });
            const sp = try self.f.emitCallArgs(&.{ src, empty_s });
            src = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_str_split"), .args_start = sp.start, .args_len = sp.len });
            try self.array_elem_types.put(src, .js_string_t);
        } else if (sty == .raw_ptr_t and self.map_val_types.contains(src)) {
            const kty = self.map_key_types.get(src) orelse .i64_t;
            const sp = try self.f.emitCallArgs(&.{src});
            src = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp.start, .args_len = sp.len });
            try self.array_elem_types.put(src, kty);
        }
        const cb_slice = [_]NodeId{cb_node};
        return self.lowerInlineArrayHof(src, try self.typeOf(src_node), "map", &cb_slice);
    }

    fn lowerMapGroupBy(self: *FnBuilder, src_node: NodeId, cb_node: NodeId) anyerror!ir.ValueId {
        var src = try self.lowerExpr(src_node);
        const sty = self.f.insts.items[src].ty;
        if (sty == .raw_ptr_t and self.map_val_types.contains(src)) {
            const kty = self.map_key_types.get(src) orelse .i64_t;
            const sp = try self.f.emitCallArgs(&.{src});
            src = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp.start, .args_len = sp.len });
            try self.array_elem_types.put(src, kty);
        }
        const ety = self.array_elem_types.get(src) orelse .i64_t;
        const out_map = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_new") });
        try self.map_val_types.put(out_map, .js_array_t);
        try self.nested_array_elem_types.put(out_map, ety);

        const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = src });
        const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });

        const body_bb = try self.f.addBlock();
        const hit_bb = try self.f.addBlock();
        const miss_bb = try self.f.addBlock();
        const push_bb = try self.f.addBlock();
        const exit_bb = try self.f.addBlock();

        const g0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g0, .target_block = body_bb, .else_block = exit_bb });

        self.cur_block = body_bb;
        const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
        const ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = ety, .a = src, .b = ci });
        const kv = try self.evalInlineCallback(cb_node, &.{ ev, ci }, &.{}, .i64_t);
        const kty = self.f.insts.items[kv].ty;
        try self.map_key_types.put(out_map, kty);
        const is_sk = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (kty == .js_string_t) 1 else 0 });
        const b_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .js_array_t, .imm_i64 = 1 });
        const sp_h = try self.emitMapArgs(&.{ out_map, kv, is_sk });
        const has_b = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_map_has"), .args_start = sp_h.start, .args_len = sp_h.len });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = has_b, .target_block = hit_bb, .else_block = miss_bb });

        self.cur_block = hit_bb;
        const sp_g = try self.emitMapArgs(&.{ out_map, kv, is_sk });
        const existing = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_get"), .args_start = sp_g.start, .args_len = sp_g.len });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = b_slot, .b = existing });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = push_bb });

        self.cur_block = miss_bb;
        const fresh = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = 4 });
        const sp_s = try self.emitMapArgs(&.{ out_map, kv, fresh, is_sk });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp_s.start, .args_len = sp_s.len });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = b_slot, .b = fresh });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = push_bb });

        self.cur_block = push_bb;
        const bucket = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .js_array_t, .a = b_slot });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = bucket, .b = ev });
        const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
        const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = body_bb, .else_block = exit_bb });

        self.cur_block = exit_bb;
        return out_map;
    }

    fn boxToNanbox(self: *FnBuilder, val: ir.ValueId) !ir.ValueId {
        return switch (self.f.insts.items[val].ty) {
            .nanbox_t => val,
            .i64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .box_i64, .ty = .nanbox_t, .a = val }),
            .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .box_f64, .ty = .nanbox_t, .a = val }),
            .bool_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .box_bool, .ty = .nanbox_t, .a = val }),
            else => val,
        };
    }

    /// Convert `val` to the representation a class or object field of `kind` is loaded back with.
    fn coerceToFieldKind(self: *FnBuilder, val: ir.ValueId, kind: aot_rt.compiled_shape.FieldKind) !ir.ValueId {
        const have = self.f.insts.items[val].ty;
        return switch (kind) {
            .f64_val => switch (have) {
                .i64_t, .i32_t, .bool_t, .nanbox_t => try self.toF64(val),
                else => val,
            },
            .i64_val, .i32_val => switch (have) {
                .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = val }),
                .nanbox_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_i64, .ty = .i64_t, .a = val }),
                else => val,
            },
            .bool_val => if (have == .nanbox_t)
                try self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_bool, .ty = .bool_t, .a = val })
            else
                val,
            .nanbox => try self.boxMixed(val),
            .js_string, .js_array, .aot_obj => if (have == .nanbox_t and !self.isEmptyConst(val)) try self.unboxPtr(val, fieldKindToValType(kind)) else val,
        };
    }

    fn evalInlineCallback(
        self: *FnBuilder,
        cb_node: NodeId,
        param_vals: []const ir.ValueId,
        given: []const StaticType,
        default_ret_ty: ir.ValType,
    ) anyerror!ir.ValueId {
        var snap = try self.saveScope();
        defer self.restoreScope(&snap);

        const fp = hir_mod.fnDeclOf(self.hir, cb_node);
        const params = hir_mod.fnParams(self.hir, cb_node);
        for (params, 0..) |pid, pi| {
            if (pi >= param_vals.len) break;
            const pp = hir_mod.parameterOf(self.hir, pid);
            const pnk = if (pp.name != hir_mod.none_node_id) self.hir.kindOf(pp.name) else .identifier;
            const ptype = try self.paramType(pp, if (pi < given.len) given[pi] else .unknown);
            const arg = try self.noteType(param_vals[pi], ptype);
            if (pnk == .array_pattern or pnk == .object_pattern) {
                try self.bindDestructurePattern(pp.name, arg, self.val_shapes.get(arg), ptype, true);
            } else if (identText(self.hir, self.sint, pp.name)) |pname| {
                try self.env.put(pname, arg);
                _ = self.mutable_locals.remove(pname);
                _ = self.boxed_cells.remove(pname);
                _ = self.local_fn_aliases.remove(pname);
                try self.local_types.put(pname, ptype);
                if (self.val_shapes.get(arg)) |sid| try self.local_shapes.put(pname, sid) else _ = self.local_shapes.remove(pname);
            }
        }

        if (fp.body == hir_mod.none_node_id) {
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        }
        if (self.hir.kindOf(fp.body) != .block_stmt) {
            return self.lowerExpr(fp.body);
        }

        const rslot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = default_ret_ty, .imm_i64 = 1 });
        // Always initialize `rslot` before entering the callback body so paths without an explicit
        // `return` never read uninitialized stack memory!
        const def_init: ir.ValueId = switch (default_ret_ty) {
            .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 }),
            .bool_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 }),
            .nanbox_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t }),
            else => try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 }),
        };
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = rslot, .b = def_init });
        const cb_done = try self.f.addBlock();
        const prev_slot = self.inline_return_slot;
        const prev_bb = self.inline_return_bb;
        const prev_fin_depth = self.inline_finally_depth;
        self.inline_return_slot = rslot;
        self.inline_return_bb = cb_done;
        self.inline_finally_depth = self.finally_stack.items.len;
        try self.lowerStmt(fp.body);
        self.inline_return_slot = prev_slot;
        self.inline_return_bb = prev_bb;
        self.inline_finally_depth = prev_fin_depth;

        if (!self.blockHasTerminator(self.cur_block)) {
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = cb_done });
        }
        self.cur_block = cb_done;
        const rty = self.f.insts.items[rslot].ty;
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = if (rty == .nanbox_t) .i64_t else rty, .a = rslot });
    }

    fn lowerInlineArrayHof(self: *FnBuilder, recv: ir.ValueId, recv_type: StaticType, mname: []const u8, args_hir: []const NodeId) anyerror!ir.ValueId {
        const cb_node = args_hir[0];
        const elem_type = recv_type.element();
        const ety = self.elemValType(recv, elem_type);
        const cb_types = [_]StaticType{ elem_type, .number, recv_type };
        const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = recv });
        const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });

        const is_reverse = std.mem.eql(u8, mname, "findLast") or std.mem.eql(u8, mname, "findLastIndex") or std.mem.eql(u8, mname, "reduceRight");
        const is_reduce = std.mem.eql(u8, mname, "reduce") or std.mem.eql(u8, mname, "reduceRight");
        const is_map = std.mem.eql(u8, mname, "map");
        const is_flat_map = std.mem.eql(u8, mname, "flatMap");
        const is_filter = std.mem.eql(u8, mname, "filter");
        const is_every = std.mem.eql(u8, mname, "every");
        const is_some = std.mem.eql(u8, mname, "some");
        const is_find = std.mem.eql(u8, mname, "find") or std.mem.eql(u8, mname, "findLast");
        const is_find_idx = std.mem.eql(u8, mname, "findIndex") or std.mem.eql(u8, mname, "findLastIndex");

        // Allocate output container or result accumulator slot.
        var out_arr: ir.ValueId = ir.NONE_VAL;
        var res_slot: ir.ValueId = ir.NONE_VAL;
        var start_idx: ir.ValueId = if (is_reverse)
            try self.f.emit(self.cur_block, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = len_v, .b = c1 })
        else
            z0;

        if (is_map or is_flat_map or is_filter) {
            out_arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = 8 });
            try self.array_elem_types.put(out_arr, if (ety == .aot_obj_t) .i64_t else ety);
        } else if (is_reduce) {
            if (args_hir.len >= 2) {
                var init_v = try self.lowerExpr(args_hir[1]);
                // Pre-promote integer initial accumulator to f64 if callback produces floats
                // so we never mutate `res_slot.ty` mid-loop and reinterpret int bits as f64!
                if (self.f.insts.items[init_v].ty == .i64_t and (ety == .f64_t or (try self.typeOf(args_hir[1]) == .number and self.callbackReturnsFloat(cb_node)))) {
                    init_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = init_v });
                }
                res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = self.f.insts.items[init_v].ty, .imm_i64 = 1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = init_v });
            } else {
                const seed_idx = if (is_reverse) start_idx else z0;
                const acc_ty: ir.ValType = if (ety == .i64_t and elem_type == .number and self.callbackReturnsFloat(cb_node)) .f64_t else ety;
                const init_z = if (acc_ty == .f64_t)
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 })
                else
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = acc_ty, .imm_i64 = 1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = init_z });
                // Guard empty array before reading `recv[seed_idx]`!
                const seed_bb = try self.f.addBlock();
                const after_seed_bb = try self.f.addBlock();
                const has_elem = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = len_v, .b = z0 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = has_elem, .target_block = seed_bb, .else_block = after_seed_bb });
                self.cur_block = seed_bb;
                const first_v = try emitNumberAs(self.f, self.cur_block, try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = ety, .a = recv, .b = seed_idx }), acc_ty);
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = first_v });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = after_seed_bb });
                self.cur_block = after_seed_bb;
                start_idx = if (is_reverse)
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = start_idx, .b = c1 })
                else
                    c1;
            }
        } else if (is_every or is_some) {
            const init_b = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = if (is_every) 1 else 0 });
            res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .bool_t, .imm_i64 = 1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = init_b });
        } else if (is_find) {
            const init_f = if (ety == .f64_t)
                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 })
            else
                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = ety, .imm_i64 = 1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = init_f });
        } else if (is_find_idx) {
            const m1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
            res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = m1 });
        }

        const idx_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx_slot, .b = start_idx });

        const body_bb = try self.f.addBlock();
        const exit_bb = try self.f.addBlock();
        const init_cond = if (is_reverse)
            try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = start_idx, .b = z0 })
        else
            try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = start_idx, .b = len_v });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = init_cond, .target_block = body_bb, .else_block = exit_bb });

        self.cur_block = body_bb;
        const cur_i = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = idx_slot });
        const elem_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = ety, .a = recv, .b = cur_i });

        if (is_reduce) {
            const acc_ty = self.f.insts.items[res_slot].ty;
            const acc_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = acc_ty, .a = res_slot });
            const acc_type = if (args_hir.len >= 2) try self.typeOf(args_hir[1]) else elem_type;
            var next_acc = try self.evalCallback(cb_node, &.{ acc_v, elem_v, cur_i, recv }, &.{ acc_type, elem_type, .number, recv_type }, acc_ty);
            if (acc_ty == .f64_t and self.f.insts.items[next_acc].ty == .i64_t) {
                next_acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = next_acc });
            } else if (acc_ty == .i64_t and self.f.insts.items[next_acc].ty == .f64_t) {
                self.f.insts.items[res_slot].ty = .f64_t;
            }
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = next_acc });
        } else if (is_map) {
            const result = try self.evalCallback(cb_node, &.{ elem_v, cur_i, recv }, &cb_types, .nanbox_t);
            const mapped = if (self.typedKind(recv)) |kind| try self.wrapTyped(kind, result) else result;
            const mty = self.f.insts.items[mapped].ty;
            const is_boxed = mty == .nanbox_t and !self.isEmptyConst(mapped) and self.isBoxed(mapped);
            try self.array_elem_types.put(out_arr, if (mty == .f64_t) .f64_t else if (mty == .js_string_t) .js_string_t else if (mty == .js_array_t) .js_array_t else if (is_boxed) .nanbox_t else .i64_t);
            if (mty == .js_array_t) {
                if (self.array_elem_types.get(mapped)) |nety| try self.nested_array_elem_types.put(out_arr, nety);
            }
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = out_arr, .b = mapped });
        } else if (is_flat_map) {
            const mapped = try self.evalCallback(cb_node, &.{ elem_v, cur_i, recv }, &cb_types, .nanbox_t);
            const mty = self.f.insts.items[mapped].ty;
            if (mty == .js_array_t) {
                const sub_ety = self.array_elem_types.get(mapped) orelse .i64_t;
                try self.array_elem_types.put(out_arr, sub_ety);
                const sub_len = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = mapped });
                const sub_i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = sub_i_slot, .b = z0 });
                const sb_bb = try self.f.addBlock();
                const se_bb = try self.f.addBlock();
                const sg = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = sub_len });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = sg, .target_block = sb_bb, .else_block = se_bb });
                self.cur_block = sb_bb;
                const si = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = sub_i_slot });
                const sev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = sub_ety, .a = mapped, .b = si });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = out_arr, .b = sev });
                const sni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = si, .b = c1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = sub_i_slot, .b = sni });
                const smore = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = sni, .b = sub_len });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = smore, .target_block = sb_bb, .else_block = se_bb });
                self.cur_block = se_bb;
            } else {
                try self.array_elem_types.put(out_arr, if (mty == .f64_t) .f64_t else if (mty == .js_string_t) .js_string_t else .i64_t);
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = out_arr, .b = mapped });
            }
        } else if (is_filter) {
            const pred = try self.toBranchCond(try self.evalCallback(cb_node, &.{ elem_v, cur_i, recv }, &cb_types, .bool_t));
            const push_bb = try self.f.addBlock();
            const cont_bb = try self.f.addBlock();
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = pred, .target_block = push_bb, .else_block = cont_bb });
            self.cur_block = push_bb;
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = out_arr, .b = elem_v });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = cont_bb });
            self.cur_block = cont_bb;
        } else if (is_every or is_some or is_find or is_find_idx) {
            const pred = try self.toBranchCond(try self.evalCallback(cb_node, &.{ elem_v, cur_i, recv }, &cb_types, .bool_t));
            const hit_bb = try self.f.addBlock();
            const cont_bb = try self.f.addBlock();
            if (is_every) {
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = pred, .target_block = cont_bb, .else_block = hit_bb });
                self.cur_block = hit_bb;
                const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = fv });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = exit_bb });
            } else {
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = pred, .target_block = hit_bb, .else_block = cont_bb });
                self.cur_block = hit_bb;
                const found_val: ir.ValueId = if (is_some)
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 })
                else if (is_find)
                    elem_v
                else
                    cur_i;
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = found_val });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = exit_bb });
            }
            self.cur_block = cont_bb;
        } else {
            // `forEach`
            _ = try self.evalCallback(cb_node, &.{ elem_v, cur_i, recv }, &cb_types, .i64_t);
        }

        const next_i = try self.f.emit(self.cur_block, .{
            .id = 0,
            .op = if (is_reverse) .sub_i64 else .add_i64,
            .ty = .i64_t,
            .a = cur_i,
            .b = c1,
        });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = idx_slot, .b = next_i });
        const back_cond = if (is_reverse)
            try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ge, .ty = .bool_t, .a = next_i, .b = z0 })
        else
            try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = next_i, .b = len_v });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = back_cond, .target_block = body_bb, .else_block = exit_bb });

        self.cur_block = exit_bb;
        if (is_map or is_flat_map or is_filter) return out_arr;
        if (res_slot != ir.NONE_VAL) {
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = self.f.insts.items[res_slot].ty, .a = res_slot });
        }
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
    }

    const EvaluatedTarget = union(enum) {
        ident: []const u8,
        elem: struct { arr: ir.ValueId, idx: ir.ValueId, ety: ir.ValType, typed: ?TypedKind },
        static_field: ModuleGlobalInfo,
        member: struct { obj: ir.ValueId, sid: ?sema_mod.ShapeId, fname: []const u8, type: StaticType },
        other: NodeId,
    };

    fn evalTargetOnce(self: *FnBuilder, target: NodeId) anyerror!EvaluatedTarget {
        if (self.hir.kindOf(target) == .identifier) {
            if (identText(self.hir, self.sint, target)) |vname| return .{ .ident = vname };
        }
        if (self.hir.kindOf(target) == .element_access) {
            const ep = hir_mod.elementOf(self.hir, target);
            const arr = try self.lowerObject(ep.object);
            const idx = try self.lowerExpr(ep.index);
            const ety = self.array_elem_types.get(arr) orelse .i64_t;
            return .{ .elem = .{ .arr = arr, .idx = idx, .ety = ety, .typed = self.typedKind(arr) } };
        }
        if (self.hir.kindOf(target) == .member_access) {
            const mp = hir_mod.memberOf(self.hir, target);
            const fname = self.sint.get(mp.name);
            if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                if (self.ctx.class_static_fields.count() > 0) {
                    var kbuf: [256]u8 = undefined;
                    const skey = std.fmt.bufPrint(&kbuf, "{s}.{s}", .{ oname, fname }) catch "";
                    if (skey.len > 0) {
                        if (self.ctx.class_static_fields.get(skey)) |ginfo| {
                            return .{ .static_field = ginfo };
                        }
                    }
                }
            }
            const obj = try self.lowerObject(mp.object);
            const sid = self.shapeOfValue(mp.object, obj);
            return .{ .member = .{ .obj = obj, .sid = sid, .fname = fname, .type = try self.typeOf(target) } };
        }
        return .{ .other = target };
    }

    fn readEvaluatedTarget(self: *FnBuilder, target: EvaluatedTarget, raw_node: NodeId) anyerror!ir.ValueId {
        switch (target) {
            .ident => |vname| {
                if (self.boxed_cells.get(vname)) |cell| {
                    const cty = self.boxed_cell_types.get(vname) orelse .i64_t;
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_field, .ty = cty, .a = cell, .slot_index = 0 });
                }
                if (self.mutable_locals.get(vname)) |slot| {
                    const sty = self.f.insts.items[slot].ty;
                    return self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = sty, .a = slot });
                }
                if (self.env.get(vname)) |v| return v;
                if (self.ctx.module_globals.get(vname)) |ginfo| return self.emitGlobalLoad(ginfo);
                return self.lowerExpr(raw_node);
            },
            .elem => |el| {
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = el.ety, .a = el.arr, .b = el.idx });
            },
            .static_field => |ginfo| return self.emitGlobalLoad(ginfo),
            .member => |mb| {
                if (mb.sid) |sid| {
                    if (try self.resolveAccessorSymbol(sid, mb.fname, false)) |get_sym| {
                        const rty = self.ctx.fn_return_types.get(get_sym) orelse .i64_t;
                        const sp = try self.f.emitCallArgs(&.{mb.obj});
                        return self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = rty,
                            .symbol = try self.f.internSymbol(get_sym),
                            .args_start = sp.start,
                            .args_len = sp.len,
                            .catch_block = self.active_catch_block,
                        });
                    }
                    if (self.ctx.getShape(sid)) |shape| {
                        if (shape.findFieldSlot(mb.fname)) |slot| {
                            const fty = fieldKindToValType(shape.findFieldKind(mb.fname) orelse .i64_val);
                            return self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .load_field,
                                .ty = fty,
                                .a = mb.obj,
                                .shape_id = sid,
                                .slot_index = slot,
                            });
                        }
                    }
                }
                return self.readProp(mb.obj, mb.fname, mb.type);
            },
            .other => |node| return self.lowerExpr(node),
        }
    }

    fn storeEvaluatedTarget(self: *FnBuilder, target: EvaluatedTarget, rhs: ir.ValueId) anyerror!void {
        switch (target) {
            .ident => |vname| {
                try self.storeVariable(vname, rhs);
            },
            .elem => |el| {
                var store_v = rhs;
                if (el.typed) |kind| {
                    store_v = try self.wrapTyped(kind, store_v);
                } else if (self.holdsBoxedElements(el.arr)) {
                    store_v = try self.boxElement(store_v, .unknown);
                } else if (self.f.insts.items[store_v].ty == .nanbox_t) {
                    store_v = try self.unboxElement(store_v, el.ety);
                } else if (el.ety == .f64_t and self.f.insts.items[store_v].ty == .i64_t) {
                    store_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = store_v });
                } else if (el.ety == .i64_t and self.f.insts.items[store_v].ty == .f64_t) {
                    store_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = store_v });
                }
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = el.arr, .b = el.idx, .c = store_v });
            },
            .static_field => |ginfo| try self.emitGlobalStore(ginfo, rhs),
            .member => |mb| {
                if (mb.sid) |sid| {
                    if (try self.resolveAccessorSymbol(sid, mb.fname, true)) |set_sym| {
                        var set_args = [_]ir.ValueId{ mb.obj, rhs };
                        try self.coerceCallArgs(set_sym, &set_args);
                        const sp = try self.f.emitCallArgs(&set_args);
                        _ = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = .void_t,
                            .symbol = try self.f.internSymbol(set_sym),
                            .args_start = sp.start,
                            .args_len = sp.len,
                            .catch_block = self.active_catch_block,
                        });
                        return;
                    }
                    if (self.ctx.getShape(sid)) |shape| {
                        if (shape.findFieldSlot(mb.fname)) |slot| {
                            const store_v = try self.coerceToFieldKind(rhs, shape.findFieldKind(mb.fname) orelse .i64_val);
                            _ = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .store_field,
                                .ty = .void_t,
                                .a = mb.obj,
                                .b = store_v,
                                .shape_id = sid,
                                .slot_index = slot,
                            });
                            return;
                        }
                    }
                }
                try self.writeProp(mb.obj, mb.fname, rhs, mb.type);
            },
            .other => |node| try self.storeAssignTarget(node, rhs),
        }
    }

    fn storeAssignTarget(self: *FnBuilder, target: NodeId, rhs: ir.ValueId) anyerror!void {
        if (self.hir.kindOf(target) == .identifier) {
            if (identText(self.hir, self.sint, target)) |vname| {
                try self.storeVariable(vname, rhs);
            }
            return;
        }
        if (self.hir.kindOf(target) == .element_access) {
            const ep = hir_mod.elementOf(self.hir, target);
            const arr = try self.lowerObject(ep.object);
            const idx = try self.lowerExpr(ep.index);
            const store_v = if (self.typedKind(arr)) |kind|
                try self.wrapTyped(kind, rhs)
            else if (self.holdsBoxedElements(arr))
                try self.boxElement(rhs, .unknown)
            else
                try self.unboxElement(rhs, self.array_elem_types.get(arr) orelse self.f.insts.items[rhs].ty);
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = idx, .c = store_v });
            return;
        }
        if (self.hir.kindOf(target) == .member_access) {
            const mp = hir_mod.memberOf(self.hir, target);
            const fname = self.sint.get(mp.name);
            if (objBindingName(self.hir, self.sint, mp.object)) |oname| {
                if (self.ctx.class_static_fields.count() > 0) {
                    const skey = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ oname, fname });
                    defer self.allocator.free(skey);
                    if (self.ctx.class_static_fields.get(skey)) |ginfo| {
                        try self.emitGlobalStore(ginfo, rhs);
                        return;
                    }
                }
            }
            const obj = try self.lowerObject(mp.object);
            if (std.mem.eql(u8, fname, "lastIndex")) {
                if (self.regex_ids.get(obj)) |rx_id| {
                    const rx_id_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(rx_id) });
                    const val_i64 = try self.coerceToFieldKind(rhs, .i64_val);
                    const sp_li = try self.f.emitCallArgs(&.{ rx_id_v, val_i64 });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .void_t, .symbol = try self.f.internSymbol("__home_rt_regex_set_last_index"), .args_start = sp_li.start, .args_len = sp_li.len });
                    return;
                }
            }
            if (self.shapeOfValue(mp.object, obj)) |sid| {
                // Dispatch class setters (`set prop(v)`) along inheritance chain!
                if (try self.resolveAccessorSymbol(sid, fname, true)) |set_sym| {
                    var set_args = [_]ir.ValueId{ obj, rhs };
                    try self.coerceCallArgs(set_sym, &set_args);
                    const sp = try self.f.emitCallArgs(&set_args);
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .void_t,
                        .symbol = try self.f.internSymbol(set_sym),
                        .args_start = sp.start,
                        .args_len = sp.len,
                        .catch_block = self.active_catch_block,
                    });
                    return;
                }
                if (self.ctx.getShape(sid)) |shape| {
                    if (shape.findFieldSlot(fname)) |slot| {
                        const store_v = try self.coerceToFieldKind(rhs, shape.findFieldKind(fname) orelse .i64_val);
                        const obj_ptr = if (self.f.insts.items[obj].ty == .nanbox_t) blk_sp: {
                            const mask = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x0000_FFFF_FFFF_FFFF });
                            break :blk_sp try self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_and, .ty = .aot_obj_t, .a = obj, .b = mask });
                        } else obj;
                        _ = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .store_field,
                            .ty = .void_t,
                            .a = obj_ptr,
                            .b = store_v,
                            .shape_id = sid,
                            .slot_index = slot,
                        });
                        return;
                    }
                }
            }
            try self.writeProp(obj, fname, rhs, try self.typeOf(target));
        }
    }

    fn tryLowerTypedJsonParse(self: *FnBuilder, expr_id: NodeId, type_node: NodeId) anyerror!?ir.ValueId {
        if (expr_id == hir_mod.none_node_id or type_node == hir_mod.none_node_id) return null;
        if (self.hir.kindOf(expr_id) != .call_expr) return null;
        const cp = hir_mod.callOf(self.hir, expr_id);
        if (self.hir.kindOf(cp.callee) != .member_access) return null;
        const mp = hir_mod.memberOf(self.hir, cp.callee);
        const oname = objBindingName(self.hir, self.sint, mp.object) orelse return null;
        if (!std.mem.eql(u8, oname, "JSON") or !std.mem.eql(u8, self.sint.get(mp.name), "parse")) return null;
        const args = hir_mod.callArgs(self.hir, expr_id);
        if (args.len < 1) return null;
        const sv = try self.lowerExpr(args[0]);
        const sp = try self.f.emitCallArgs(&.{sv});
        if (self.hir.kindOf(type_node) == .array_type) {
            const at = hir_mod.arrayTypeOf(self.hir, type_node);
            const ety = typeFromHir(self.hir, self.sint, at.element, self.sema);
            const is_str_arr = (ety == .js_string_t);
            const res = try self.f.emit(self.cur_block, .{
                .id = 0,
                .op = .call_static,
                .ty = .js_array_t,
                .symbol = try self.f.internSymbol(if (is_str_arr) "__home_rt_json_parse_arr_str" else "__home_rt_json_parse_arr_i64"),
                .args_start = sp.start,
                .args_len = sp.len,
            });
            try self.array_elem_types.put(res, if (is_str_arr) .js_string_t else .i64_t);
            return res;
        }
        const target_ty = typeFromHir(self.hir, self.sint, type_node, self.sema);
        return switch (target_ty) {
            .js_string_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_json_parse_str"), .args_start = sp.start, .args_len = sp.len }),
            .bool_t => blk: {
                const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_json_parse_f64"), .args_start = sp.start, .args_len = sp.len });
                const zf = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 });
                break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = fv, .b = zf });
            },
            .f64_t, .i64_t, .i32_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_json_parse_f64"), .args_start = sp.start, .args_len = sp.len }),
            else => null,
        };
    }

    fn emitObjectKeys(self: *FnBuilder, obj_node: NodeId, obj_v: ir.ValueId) anyerror!ir.ValueId {
        const arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = 8 });
        try self.array_elem_types.put(arr, .js_string_t);
        if (self.f.insts.items[obj_v].ty == .js_array_t) {
            // `Object.keys(arr)` / `for (const k in arr)` -> `["0", "1", ..., String(len - 1)]`!
            const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = obj_v });
            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
            const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
            const body_bb = try self.f.addBlock();
            const done_bb = try self.f.addBlock();
            const g = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g, .target_block = body_bb, .else_block = done_bb });
            self.cur_block = body_bb;
            const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
            const kstr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = ci });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = kstr });
            const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
            const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = body_bb, .else_block = done_bb });
            self.cur_block = done_bb;
            return arr;
        }
        if (self.shapeOfValue(obj_node, obj_v)) |sid| {
            if (self.ctx.getShape(sid)) |shape| {
                for (shape.fields.items) |fld| {
                    const ksid = try self.ctx.module_ir.addString(fld.name);
                    const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = ksid });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = kv });
                }
            }
        }
        return arr;
    }

    fn emitObjectValues(self: *FnBuilder, obj_node: NodeId, obj_v: ir.ValueId) anyerror!ir.ValueId {
        const arr = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = 8 });
        var elem_ty: ir.ValType = .i64_t;
        if (self.shapeOfValue(obj_node, obj_v)) |sid| {
            if (self.ctx.getShape(sid)) |shape| {
                var all_str = shape.fields.items.len > 0;
                var has_f64 = false;
                for (shape.fields.items) |fld| {
                    if (fld.kind != .js_string) all_str = false;
                    if (fld.kind == .f64_val) has_f64 = true;
                }
                elem_ty = if (all_str) .js_string_t else if (has_f64) .f64_t else .i64_t;
                for (shape.fields.items) |fld| {
                    const fty = fieldKindToValType(fld.kind);
                    var fv = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .load_field,
                        .ty = fty,
                        .a = obj_v,
                        .shape_id = sid,
                        .slot_index = fld.slot_index,
                    });
                    if (elem_ty == .f64_t and fty == .i64_t) {
                        fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = fv });
                    }
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = fv });
                }
            }
        }
        try self.array_elem_types.put(arr, elem_ty);
        return arr;
    }

    fn emitObjectEntries(self: *FnBuilder, obj_node: NodeId, obj_v: ir.ValueId) anyerror!ir.ValueId {
        const outer = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = 8 });
        try self.array_elem_types.put(outer, .js_array_t);
        try self.nested_array_elem_types.put(outer, .js_string_t);
        if (self.shapeOfValue(obj_node, obj_v)) |sid| {
            if (self.ctx.getShape(sid)) |shape| {
                var all_str = shape.fields.items.len > 0;
                var has_f64 = false;
                var all_bool = shape.fields.items.len > 0;
                for (shape.fields.items) |fld| {
                    if (fld.kind != .js_string) all_str = false;
                    if (fld.kind != .bool_val) all_bool = false;
                    if (fld.kind == .f64_val) has_f64 = true;
                }
                const val_ty: ir.ValType = if (all_str) .js_string_t else if (all_bool) .bool_t else if (has_f64) .f64_t else .i64_t;
                try self.entry_pair_val_types.put(outer, val_ty);
                for (shape.fields.items) |fld| {
                    const pair = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_packed_array, .ty = .js_array_t, .imm_i64 = 2 });
                    const ksid = try self.ctx.module_ir.addString(fld.name);
                    const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = ksid });
                    const fty = fieldKindToValType(fld.kind);
                    var fv = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .load_field,
                        .ty = fty,
                        .a = obj_v,
                        .shape_id = sid,
                        .slot_index = fld.slot_index,
                    });
                    if (val_ty == .f64_t and fty == .i64_t) {
                        fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = fv });
                    }
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = pair, .b = kv });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = pair, .b = fv });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = outer, .b = pair });
                }
            }
        }
        return outer;
    }

    fn lowerStringRaw(self: *FnBuilder, is_tagged: bool, args_hir: []const NodeId) anyerror!ir.ValueId {
        if (args_hir.len == 0) {
            const esid = try self.ctx.module_ir.addString("");
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = esid });
        }
        var subs: std.ArrayListUnmanaged(ir.ValueId) = .empty;
        defer subs.deinit(self.allocator);
        for (args_hir[1..]) |sa| {
            const sv = try self.lowerExpr(sa);
            const str_v = switch (self.f.insts.items[sv].ty) {
                .js_string_t => sv,
                .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_str, .ty = .js_string_t, .a = sv }),
                .bool_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .bool_to_str, .ty = .js_string_t, .a = sv }),
                else => try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = sv }),
            };
            try subs.append(self.allocator, str_v);
        }
        // Locate raw parts list: tagged template has `args_hir[0]` = array_literal of raw strings;
        // explicit call `String.raw({ raw: [...] }, ...)` has `args_hir[0]` = object_literal with `.raw`.
        var raw_node: NodeId = hir_mod.none_node_id;
        if (is_tagged) {
            raw_node = args_hir[0];
        } else if (self.hir.kindOf(args_hir[0]) == .object_literal) {
            const ol = hir_mod.objectLiteralOf(self.hir, args_hir[0]);
            for (self.hir.childSlice(ol.props_start, ol.props_len)) |pid| {
                if (self.hir.kindOf(pid) != .object_property) continue;
                const op = hir_mod.objectPropertyOf(self.hir, pid);
                if (identText(self.hir, self.sint, op.key)) |kn| {
                    if (std.mem.eql(u8, kn, "raw")) {
                        raw_node = op.value;
                        break;
                    }
                }
            }
        }
        if (raw_node != hir_mod.none_node_id and self.hir.kindOf(raw_node) == .array_literal) {
            const al = hir_mod.arrayLiteralOf(self.hir, raw_node);
            const raw_elems = self.hir.childSlice(al.elements_start, al.elements_len);
            if (raw_elems.len == 0) {
                const esid = try self.ctx.module_ir.addString("");
                return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = esid });
            }
            var acc: ?ir.ValueId = null;
            for (raw_elems, 0..) |re, ri| {
                const part_v: ir.ValueId = if (is_tagged and self.hir.kindOf(re) == .literal_string) blk_raw: {
                    const raw_s = self.sint.get(hir_mod.literalStringOf(self.hir, re).value);
                    const sid = try self.ctx.module_ir.addString(raw_s);
                    break :blk_raw try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                } else blk_ev: {
                    const lv = try self.lowerExpr(re);
                    break :blk_ev switch (self.f.insts.items[lv].ty) {
                        .js_string_t => lv,
                        .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_str, .ty = .js_string_t, .a = lv }),
                        .bool_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .bool_to_str, .ty = .js_string_t, .a = lv }),
                        else => try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = lv }),
                    };
                };
                acc = if (acc) |prev|
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = prev, .b = part_v })
                else
                    part_v;
                if (ri + 1 < raw_elems.len and ri < subs.items.len) {
                    acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = acc.?, .b = subs.items[ri] });
                }
            }
            if (acc) |res| return res;
        } else if (raw_node != hir_mod.none_node_id and self.hir.kindOf(raw_node) == .literal_string) {
            // `String.raw({ raw: "test" }, 0, 1, 2)` -> `"t0e1s2t"`!
            const raw_s = self.sint.get(hir_mod.literalStringOf(self.hir, raw_node).value);
            const ck = try cookStringLiteral(self.allocator, raw_s);
            defer ck.deinit(self.allocator);
            var acc: ?ir.ValueId = null;
            for (ck.text, 0..) |ch, ci| {
                const cbuf = [_]u8{ch};
                const sid = try self.ctx.module_ir.addString(&cbuf);
                const cv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
                acc = if (acc) |prev|
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = prev, .b = cv })
                else
                    cv;
                if (ci + 1 < ck.text.len and ci < subs.items.len) {
                    acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = acc.?, .b = subs.items[ci] });
                }
            }
            if (acc) |res| return res;
        }
        const esid = try self.ctx.module_ir.addString("");
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = esid });
    }

    fn lowerJsonStringifyVal(self: *FnBuilder, av: ir.ValueId, shape_opt: ?sema_mod.ShapeId, elements: ?ElementKind, depth: usize) anyerror!ir.ValueId {
        if (depth >= 16) {
            const sid = try self.ctx.module_ir.addString("null");
            return self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
        }
        const aty = self.f.insts.items[av].ty;
        return switch (aty) {
            .i64_t, .i32_t => self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = av }),
            .bool_t => self.f.emit(self.cur_block, .{ .id = 0, .op = .bool_to_str, .ty = .js_string_t, .a = av }),
            .f64_t => blk: {
                const sp = try self.f.emitCallArgs(&.{av});
                break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_json_stringify_f64"), .args_start = sp.start, .args_len = sp.len });
            },
            .nanbox_t => self.callRuntime("__home_rt_json_stringify_boxed", .js_string_t, &.{av}),
            .js_string_t => blk: {
                const sp = try self.f.emitCallArgs(&.{av});
                break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_json_stringify_str"), .args_start = sp.start, .args_len = sp.len });
            },
            .js_array_t => blk: {
                const kv = try self.constInt((elements orelse self.elementKind(av)).code());
                const sp = try self.f.emitCallArgs(&.{ av, kv });
                break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_json_stringify_arr"), .args_start = sp.start, .args_len = sp.len });
            },
            .aot_obj_t => blk: {
                const sid = shape_opt orelse self.val_shapes.get(av) orelse 0;
                const shape = self.ctx.getShape(sid) orelse {
                    const boxed = try self.boxValue(av, .unknown);
                    break :blk self.callRuntime("__home_rt_json_stringify_boxed", .js_string_t, &.{boxed});
                };
                if (shape.fields.items.len == 0) {
                    const esid = try self.ctx.module_ir.addString("{}");
                    break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = esid });
                }
                const open_sid = try self.ctx.module_ir.addString("{");
                var acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = open_sid });
                for (shape.fields.items, 0..) |fld, fi| {
                    const prefix = if (fi == 0)
                        try std.fmt.allocPrint(self.allocator, "{f}:", .{std.json.fmt(fld.name, .{})})
                    else
                        try std.fmt.allocPrint(self.allocator, ",{f}:", .{std.json.fmt(fld.name, .{})});
                    defer self.allocator.free(prefix);
                    const psid = try self.ctx.module_ir.addString(prefix);
                    const pv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = psid });
                    acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = acc, .b = pv });

                    const fty = fieldKindToValType(fld.kind);
                    const fv = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .load_field,
                        .ty = fty,
                        .a = av,
                        .shape_id = sid,
                        .slot_index = fld.slot_index,
                    });
                    const nsh = self.ctx.field_shapes.get(LowerContext.fieldMetaKey(sid, fld.slot_index));
                    const field_elements = if (fld.kind == .js_array) try self.ctx.fieldElements(sid, fld.name, fld.slot_index) else null;
                    const fstr = try self.lowerJsonStringifyVal(fv, nsh, field_elements, depth + 1);
                    acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = acc, .b = fstr });
                }
                const close_sid = try self.ctx.module_ir.addString("}");
                const close_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = close_sid });
                break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = acc, .b = close_v });
            },
            else => blk: {
                const sid = try self.ctx.module_ir.addString("null");
                break :blk self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
            },
        };
    }

    fn resolveAccessorSymbol(self: *FnBuilder, start_sid: sema_mod.ShapeId, prop_name: []const u8, is_setter: bool) !?[]const u8 {
        const table = if (is_setter) &self.ctx.class_setters else &self.ctx.class_getters;
        if (table.count() == 0) return null;
        var cur_sid: ?sema_mod.ShapeId = start_sid;
        var depth: usize = 0;
        while (cur_sid) |sid| : (depth += 1) {
            if (depth >= 32) break;
            const sh = self.ctx.getShape(sid) orelse break;
            const key = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ sh.name, prop_name });
            defer self.allocator.free(key);
            if (table.get(key)) |sym| return sym;
            cur_sid = sh.parent_shape;
        }
        return null;
    }

    fn emitBuiltinError(self: *FnBuilder, err_name: []const u8, msg_opt: ?ir.ValueId) !ir.ValueId {
        // Reuse existing Error shape for this error class name or register one once.
        var sid: sema_mod.ShapeId = 0;
        for (self.ctx.dyn_shapes.items) |*ds| {
            if (std.mem.eql(u8, ds.name, err_name) and ds.fields.items.len == 2 and
                std.mem.eql(u8, ds.fields.items[0].name, "name") and
                std.mem.eql(u8, ds.fields.items[1].name, "message"))
            {
                sid = ds.id;
                break;
            }
        }
        if (sid == 0) {
            sid = @intCast(self.sema.shapes.items.len + self.ctx.dyn_shapes.items.len + 1);
            var shape = sema_mod.InferredShape{
                .id = sid,
                .name = try self.allocator.dupe(u8, err_name),
                .module_id = self.mod.id,
                .is_class = true,
                .is_sealed = true,
            };
            errdefer shape.deinit(self.allocator);
            {
                const n0 = try self.allocator.dupe(u8, "name");
                errdefer self.allocator.free(n0);
                try shape.fields.append(self.allocator, .{ .name = n0, .kind = .js_string, .slot_index = 0 });
            }
            {
                const n1 = try self.allocator.dupe(u8, "message");
                errdefer self.allocator.free(n1);
                try shape.fields.append(self.allocator, .{ .name = n1, .kind = .js_string, .slot_index = 1 });
            }
            try self.ctx.dyn_shapes.append(self.allocator, shape);
        }
        const obj = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_aot_obj, .ty = .aot_obj_t, .shape_id = sid, .imm_i64 = 2 });
        try self.val_shapes.put(obj, sid);
        const nsid = try self.ctx.module_ir.addString(err_name);
        const name_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = nsid });
        const msg_v: ir.ValueId = if (msg_opt) |mv| blk: {
            const mty = self.f.insts.items[mv].ty;
            if (mty == .js_string_t) break :blk mv;
            if (mty == .nanbox_t) break :blk try self.nanboxToStr(mv);
            const csym = if (mty == .f64_t) "__home_rt_f64_to_str" else if (mty == .bool_t) "__home_rt_bool_to_str" else "__home_rt_i64_to_str";
            const sp = try self.f.emitCallArgs(&.{mv});
            break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol(csym), .args_start = sp.start, .args_len = sp.len });
        } else blk: {
            const esid = try self.ctx.module_ir.addString("");
            break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = esid });
        };
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = obj, .b = name_v, .shape_id = sid, .slot_index = 0 });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = obj, .b = msg_v, .shape_id = sid, .slot_index = 1 });
        return obj;
    }

    /// Bind `v`, of static type `t`, to a name or a pattern.
    fn bindTarget(self: *FnBuilder, target: NodeId, v: ir.ValueId, t: StaticType, is_mut: bool) anyerror!void {
        if (target == hir_mod.none_node_id) return;
        const kind = self.hir.kindOf(target);
        if (kind == .array_pattern or kind == .object_pattern) return self.bindDestructurePattern(target, v, self.val_shapes.get(v), t, is_mut);
        const name = identText(self.hir, self.sint, target) orelse return;
        try self.bindLocalValue(name, v, is_mut);
        try self.local_types.put(name, t);
    }

    fn bindDestructurePattern(
        self: *FnBuilder,
        pat_node: NodeId,
        rhs: ir.ValueId,
        rhs_sid: ?sema_mod.ShapeId,
        rhs_type: StaticType,
        is_mut: bool,
    ) anyerror!void {
        const pkind = self.hir.kindOf(pat_node);
        if (pkind == .array_pattern) {
            const rhs_ty = self.f.insts.items[rhs].ty;
            const ety = self.elemValType(rhs, rhs_type.element());
            const elems = hir_mod.patternElements(self.hir, pat_node);
            for (elems, 0..) |elem_id, ei| {
                const elem_type = rhs_type.at(ei);
                if (elem_id == hir_mod.none_node_id or self.hir.kindOf(elem_id) != .parameter) continue;
                const pp = hir_mod.parameterOf(self.hir, elem_id);
                const idx_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(ei) });
                if (pp.flags.is_rest) {
                    const ename = identText(self.hir, self.sint, pp.name) orelse continue;
                    const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = rhs });
                    const sliced = try self.f.emit(self.cur_block, .{ .id = 0, .op = .packed_array_slice, .ty = .js_array_t, .a = rhs, .b = idx_v, .c = len_v });
                    try self.array_elem_types.put(sliced, if (ety == .aot_obj_t) .i64_t else ety);
                    try self.bindLocalValue(ename, sliced, is_mut);
                    try self.local_types.put(ename, try self.ctx.types.?.withoutPositions(rhs_type));
                } else if (rhs_ty == .js_string_t) {
                    const ename = identText(self.hir, self.sint, pp.name) orelse continue;
                    const end_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(ei + 1) });
                    const ch = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_substring, .ty = .js_string_t, .a = rhs, .b = idx_v, .c = end_v });
                    try self.bindLocalValue(ename, ch, is_mut);
                } else {
                    var elem_ety: ir.ValType = if (self.pair_val_types.get(rhs)) |pvty|
                        (if (ei == 0) .js_string_t else pvty)
                    else
                        ety;
                    var ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = elem_ety, .a = rhs, .b = idx_v });
                    // Without a default value, the type says what is in the box.
                    if (elem_ety == .nanbox_t) {
                        ev = if (pp.default_value == hir_mod.none_node_id) try self.unboxRead(ev, elem_type) else ev;
                        elem_ety = self.f.insts.items[ev].ty;
                    }
                    ev = try self.noteType(ev, elem_type);
                    if (elem_ety == .js_array_t) {
                        if (self.nested_array_elem_types.get(rhs)) |nety| {
                            try self.array_elem_types.put(ev, nety);
                        }
                        if (self.entry_pair_val_types.get(rhs)) |pvty| {
                            try self.pair_val_types.put(ev, pvty);
                        }
                    }
                    if (pp.default_value != hir_mod.none_node_id) {
                        // Lazy default evaluation: only evaluate `pp.default_value` when OOB or `=== undefined`.
                        const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = rhs });
                        const in_bounds = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = idx_v, .b = len_v });
                        var use_ev = in_bounds;
                        if (elem_ety == .nanbox_t) {
                            const sp_u = try self.f.emitCallArgs(&.{ev});
                            const is_undef = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .call_static,
                                .ty = .bool_t,
                                .symbol = try self.f.internSymbol("__home_rt_is_undef_nanbox"),
                                .args_start = sp_u.start,
                                .args_len = sp_u.len,
                            });
                            const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                            const not_undef = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = is_undef, .b = z });
                            use_ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .bit_and, .ty = .bool_t, .a = in_bounds, .b = not_undef });
                        }
                        const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = elem_ety, .imm_i64 = 1 });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = ev });
                        const def_bb = try self.f.addBlock();
                        const merge_bb = try self.f.addBlock();
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = use_ev, .target_block = merge_bb, .else_block = def_bb });
                        self.cur_block = def_bb;
                        var def_v = try self.lowerExpr(pp.default_value);
                        if (elem_ety == .f64_t and self.f.insts.items[def_v].ty == .i64_t) {
                            def_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = def_v });
                        }
                        if (elem_ety == .nanbox_t and rhs_type.holdsMixed()) def_v = try self.boxElement(def_v, try self.typeOf(pp.default_value));
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = def_v });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                        self.cur_block = merge_bb;
                        ev = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = elem_ety, .a = res_slot });
                    }
                    const nk = if (pp.name != hir_mod.none_node_id) self.hir.kindOf(pp.name) else .identifier;
                    if (nk == .array_pattern or nk == .object_pattern) {
                        try self.bindDestructurePattern(pp.name, ev, self.val_shapes.get(ev), elem_type, is_mut);
                    } else if (identText(self.hir, self.sint, pp.name)) |ename| {
                        try self.bindLocalValue(ename, ev, is_mut);
                        try self.local_types.put(ename, elem_type);
                    }
                }
            }
            return;
        }
        if (pkind == .object_pattern) {
            const elems = hir_mod.patternElements(self.hir, pat_node);
            var extracted: std.ArrayListUnmanaged([]const u8) = .empty;
            defer extracted.deinit(self.allocator);
            var ei: usize = 0;
            while (ei < elems.len) : (ei += 1) {
                const elem_id = elems[ei];
                if (elem_id == hir_mod.none_node_id or self.hir.kindOf(elem_id) != .parameter) continue;
                const pp = hir_mod.parameterOf(self.hir, elem_id);

                // Object rest `{ a, ...rest } = obj`: project all remaining static shape fields into a new sealed object!
                if (pp.flags.is_rest) {
                    const rname = identText(self.hir, self.sint, pp.name) orelse continue;
                    if (rhs_sid) |sid| {
                        if (self.ctx.getShape(sid)) |shape| {
                            const new_sid: sema_mod.ShapeId = @intCast(self.sema.shapes.items.len + self.ctx.dyn_shapes.items.len + 1);
                            var new_shape = sema_mod.InferredShape{
                                .id = new_sid,
                                .name = try std.fmt.allocPrint(self.allocator, "__restobj_{d}", .{new_sid}),
                                .module_id = self.mod.id,
                                .is_class = false,
                                .is_sealed = true,
                            };
                            errdefer new_shape.deinit(self.allocator);
                            var kept_vals: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                            defer kept_vals.deinit(self.allocator);
                            for (shape.fields.items) |fld| {
                                var skip = false;
                                for (extracted.items) |ex| {
                                    if (std.mem.eql(u8, ex, fld.name)) {
                                        skip = true;
                                        break;
                                    }
                                }
                                if (skip) continue;
                                const fty = fieldKindToValType(fld.kind);
                                const fv = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .load_field,
                                    .ty = fty,
                                    .a = rhs,
                                    .shape_id = sid,
                                    .slot_index = fld.slot_index,
                                });
                                const nslot: u16 = @intCast(new_shape.fields.items.len);
                                try new_shape.fields.append(self.allocator, .{
                                    .name = try self.allocator.dupe(u8, fld.name),
                                    .kind = fld.kind,
                                    .slot_index = nslot,
                                });
                                if (self.ctx.field_shapes.get(LowerContext.fieldMetaKey(sid, fld.slot_index))) |fsid| {
                                    try self.ctx.field_shapes.put(LowerContext.fieldMetaKey(new_sid, nslot), fsid);
                                }
                                if (self.ctx.field_arr_types.get(LowerContext.fieldMetaKey(sid, fld.slot_index))) |faet| {
                                    try self.ctx.field_arr_types.put(LowerContext.fieldMetaKey(new_sid, nslot), faet);
                                }
                                if (fld.kind == .js_array) {
                                    if (try self.ctx.fieldElements(sid, fld.name, fld.slot_index)) |kind| {
                                        try self.ctx.field_elements.put(LowerContext.fieldMetaKey(new_sid, nslot), kind);
                                    }
                                }
                                try kept_vals.append(self.allocator, fv);
                            }
                            try self.ctx.dyn_shapes.append(self.allocator, new_shape);
                            const rest_obj = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .alloc_aot_obj,
                                .ty = .aot_obj_t,
                                .shape_id = new_sid,
                                .imm_i64 = @intCast(@max(kept_vals.items.len, 1)),
                            });
                            try self.val_shapes.put(rest_obj, new_sid);
                            for (kept_vals.items, 0..) |kv, ki| {
                                _ = try self.f.emit(self.cur_block, .{
                                    .id = 0,
                                    .op = .store_field,
                                    .ty = .void_t,
                                    .a = rest_obj,
                                    .b = kv,
                                    .shape_id = new_sid,
                                    .slot_index = @intCast(ki),
                                });
                            }
                            try self.bindLocalValue(rname, rest_obj, is_mut);
                            try self.local_shapes.put(rname, new_sid);
                            continue;
                        }
                    }
                    continue;
                }

                // Handle renamed keys (`{ x: alias, y: { z } }`): ts_parser emits synthetic key element with `is_rename_binding_key` followed by target!
                var prop_name_owned: ?[]u8 = null;
                defer if (prop_name_owned) |o| self.allocator.free(o);
                var prop_name: ?[]const u8 = null;
                var target_pp = pp;
                if (pp.flags.is_rename_binding_key) {
                    const key_node = if (pp.name != hir_mod.none_node_id) pp.name else pp.default_value;
                    if (key_node != hir_mod.none_node_id and self.hir.kindOf(key_node) == .literal_string) {
                        const raw_k = self.sint.get(hir_mod.literalStringOf(self.hir, key_node).value);
                        const ck = try cookStringLiteral(self.allocator, raw_k);
                        if (ck.owned) {
                            prop_name_owned = @constCast(ck.text);
                            prop_name = ck.text;
                        } else {
                            prop_name = ck.text;
                        }
                    } else {
                        prop_name = identText(self.hir, self.sint, key_node);
                    }
                    if (ei + 1 < elems.len and elems[ei + 1] != hir_mod.none_node_id and self.hir.kindOf(elems[ei + 1]) == .parameter) {
                        ei += 1;
                        target_pp = hir_mod.parameterOf(self.hir, elems[ei]);
                    } else continue;
                } else {
                    prop_name = identText(self.hir, self.sint, pp.name);
                }
                const pname = prop_name orelse continue;
                const prop_type = try self.ctx.types.?.member(rhs_type, pname);
                try extracted.append(self.allocator, pname);

                var loaded_val: ?ir.ValueId = null;
                var loaded_sid: ?sema_mod.ShapeId = null;
                if (rhs_sid) |sid| {
                    if (self.ctx.getShape(sid)) |shape| {
                        if (shape.findFieldSlot(pname)) |slot| {
                            const fty = fieldKindToValType(shape.findFieldKind(pname) orelse .i64_val);
                            const fv = try self.f.emit(self.cur_block, .{
                                .id = 0,
                                .op = .load_field,
                                .ty = fty,
                                .a = rhs,
                                .shape_id = sid,
                                .slot_index = slot,
                            });
                            if (self.ctx.field_shapes.get(LowerContext.fieldMetaKey(sid, slot))) |fsid| {
                                try self.val_shapes.put(fv, fsid);
                                loaded_sid = fsid;
                            }
                            if (self.ctx.field_arr_types.get(LowerContext.fieldMetaKey(sid, slot))) |faet| {
                                try self.array_elem_types.put(fv, faet);
                            }
                            loaded_val = fv;
                        }
                    }
                }
                if (loaded_val == null and (self.ed25519_vals.contains(rhs) or self.x25519_vals.contains(rhs)) and (std.mem.eql(u8, pname, "publicKey") or std.mem.eql(u8, pname, "privateKey"))) {
                    loaded_val = rhs;
                }
                const final_v: ir.ValueId = if (loaded_val) |lv| blk_lv: {
                    if (target_pp.default_value != hir_mod.none_node_id and self.f.insts.items[lv].ty == .nanbox_t) {
                        const sp_u = try self.f.emitCallArgs(&.{lv});
                        const is_undef = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .call_static,
                            .ty = .bool_t,
                            .symbol = try self.f.internSymbol("__home_rt_is_undef_nanbox"),
                            .args_start = sp_u.start,
                            .args_len = sp_u.len,
                        });
                        const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .nanbox_t, .imm_i64 = 1 });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = lv });
                        const def_bb = try self.f.addBlock();
                        const merge_bb = try self.f.addBlock();
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = is_undef, .target_block = def_bb, .else_block = merge_bb });
                        self.cur_block = def_bb;
                        const def_v = try self.lowerExpr(target_pp.default_value);
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = def_v });
                        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                        self.cur_block = merge_bb;
                        break :blk_lv try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .nanbox_t, .a = res_slot });
                    }
                    break :blk_lv lv;
                } else if (rhs_sid != null and target_pp.default_value != hir_mod.none_node_id)
                    // Static sealed shape definitely lacks `pname`: evaluate default directly.
                    try self.lowerExpr(target_pp.default_value)
                else blk_dyn: {
                    // Dynamic / unshaped object: always emit `get_prop_ic` first, then lazily fallback on `undefined`!
                    const str_id = try self.ctx.module_ir.addString(pname);
                    const dyn_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_prop_ic, .ty = .nanbox_t, .a = rhs, .imm_i64 = str_id });
                    if (target_pp.default_value == hir_mod.none_node_id) break :blk_dyn try self.unboxAs(dyn_v, prop_type);
                    const sp_u = try self.f.emitCallArgs(&.{dyn_v});
                    const is_undef = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .call_static,
                        .ty = .bool_t,
                        .symbol = try self.f.internSymbol("__home_rt_is_undef_nanbox"),
                        .args_start = sp_u.start,
                        .args_len = sp_u.len,
                    });
                    const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .nanbox_t, .imm_i64 = 1 });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = dyn_v });
                    const def_bb = try self.f.addBlock();
                    const merge_bb = try self.f.addBlock();
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = is_undef, .target_block = def_bb, .else_block = merge_bb });
                    self.cur_block = def_bb;
                    const def_type = try self.typeOf(target_pp.default_value);
                    const def_v = try self.boxValue(try self.lowerExpr(target_pp.default_value), def_type);
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = def_v });
                    _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = merge_bb });
                    self.cur_block = merge_bb;
                    // An optional property has no type of its own; its default value tells it.
                    const loaded = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .nanbox_t, .a = res_slot });
                    break :blk_dyn try self.unboxAs(loaded, if (prop_type == .unknown) def_type else prop_type);
                };

                const tnk = if (target_pp.name != hir_mod.none_node_id) self.hir.kindOf(target_pp.name) else .identifier;
                if (tnk == .object_pattern or tnk == .array_pattern) {
                    try self.bindDestructurePattern(target_pp.name, final_v, loaded_sid orelse self.val_shapes.get(final_v), prop_type, is_mut);
                } else if (identText(self.hir, self.sint, target_pp.name)) |bind_name| {
                    try self.bindLocalValue(bind_name, final_v, is_mut);
                    if (loaded_sid) |lsid| try self.local_shapes.put(bind_name, lsid);
                    try self.local_types.put(bind_name, if (target_pp.default_value == hir_mod.none_node_id) prop_type else .unknown);
                }
            }
        }
    }

    fn tryEmitSetAlgebraMethod(self: *FnBuilder, set_a: ir.ValueId, set_b: ir.ValueId, mname: []const u8) !?ir.ValueId {
        const OpKind = enum { union_, intersection, difference, sym_diff, is_subset, is_superset, is_disjoint };
        const kind: OpKind = if (std.mem.eql(u8, mname, "union"))
            .union_
        else if (std.mem.eql(u8, mname, "intersection"))
            .intersection
        else if (std.mem.eql(u8, mname, "difference"))
            .difference
        else if (std.mem.eql(u8, mname, "symmetricDifference"))
            .sym_diff
        else if (std.mem.eql(u8, mname, "isSubsetOf"))
            .is_subset
        else if (std.mem.eql(u8, mname, "isSupersetOf"))
            .is_superset
        else if (std.mem.eql(u8, mname, "isDisjointFrom"))
            .is_disjoint
        else
            return null;

        const kty = self.map_key_types.get(set_a) orelse self.map_key_types.get(set_b) orelse .i64_t;
        const is_sk = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (kty == .js_string_t) 1 else 0 });
        const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });

        if (kind == .is_subset or kind == .is_superset or kind == .is_disjoint) {
            const iter_set = if (kind == .is_superset) set_b else set_a;
            const probe_set = if (kind == .is_superset) set_a else set_b;
            const sp_k = try self.f.emitCallArgs(&.{iter_set});
            const keys_a = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp_k.start, .args_len = sp_k.len });
            const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = keys_a });
            const res_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .bool_t, .imm_i64 = 1 });
            const c_true = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
            const c_false = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = c_true });
            const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
            const body_bb = try self.f.addBlock();
            const fail_bb = try self.f.addBlock();
            const cont_bb = try self.f.addBlock();
            const exit_bb = try self.f.addBlock();
            const g0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g0, .target_block = body_bb, .else_block = exit_bb });

            self.cur_block = body_bb;
            const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
            const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = kty, .a = keys_a, .b = ci });
            const sp_h = try self.emitMapArgs(&.{ probe_set, kv, is_sk });
            const has_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_map_has"), .args_start = sp_h.start, .args_len = sp_h.len });
            if (kind == .is_disjoint) {
                // Disjoint fails if probe_set HAS kv.
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = has_v, .target_block = fail_bb, .else_block = cont_bb });
            } else {
                // Subset/superset fails if probe_set does NOT have kv.
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = has_v, .target_block = cont_bb, .else_block = fail_bb });
            }

            self.cur_block = fail_bb;
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = res_slot, .b = c_false });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = exit_bb });

            self.cur_block = cont_bb;
            const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
            const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = body_bb, .else_block = exit_bb });

            self.cur_block = exit_bb;
            return try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .bool_t, .a = res_slot });
        }

        // Constructing set operations (`union`, `intersection`, `difference`, `symmetricDifference`)
        const out_set = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_new") });
        try self.map_val_types.put(out_set, .i64_t);
        try self.map_key_types.put(out_set, kty);
        try self.set_vals.put(out_set, {});

        // Pass 1: iterate set_a (always insert for union; insert iff in B for intersection; insert iff NOT in B for difference/sym_diff)
        try self.emitSetFilteredCopy(out_set, set_a, if (kind == .union_) null else set_b, kind == .intersection, kty, is_sk, z0, c1);
        // Pass 2: iterate set_b (always insert for union; insert iff NOT in A for sym_diff)
        if (kind == .union_ or kind == .sym_diff) {
            try self.emitSetFilteredCopy(out_set, set_b, if (kind == .union_) null else set_a, false, kty, is_sk, z0, c1);
        }
        return out_set;
    }

    fn emitSetFilteredCopy(
        self: *FnBuilder,
        dst_set: ir.ValueId,
        src_set: ir.ValueId,
        filter_set: ?ir.ValueId,
        keep_if_present: bool,
        kty: ir.ValType,
        is_sk: ir.ValueId,
        z0: ir.ValueId,
        c1: ir.ValueId,
    ) !void {
        const sp_k = try self.f.emitCallArgs(&.{src_set});
        const keys_a = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp_k.start, .args_len = sp_k.len });
        const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = keys_a });
        const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
        const body_bb = try self.f.addBlock();
        const add_bb = try self.f.addBlock();
        const cont_bb = try self.f.addBlock();
        const exit_bb = try self.f.addBlock();
        const g0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g0, .target_block = body_bb, .else_block = exit_bb });

        self.cur_block = body_bb;
        const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
        const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = kty, .a = keys_a, .b = ci });
        if (filter_set) |fset| {
            const sp_h = try self.emitMapArgs(&.{ fset, kv, is_sk });
            const has_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .bool_t, .symbol = try self.f.internSymbol("__home_rt_map_has"), .args_start = sp_h.start, .args_len = sp_h.len });
            if (keep_if_present) {
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = has_v, .target_block = add_bb, .else_block = cont_bb });
            } else {
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = has_v, .target_block = cont_bb, .else_block = add_bb });
            }
        } else {
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = add_bb });
        }

        self.cur_block = add_bb;
        const sp_s = try self.emitMapArgs(&.{ dst_set, kv, c1, is_sk });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp_s.start, .args_len = sp_s.len });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = cont_bb });

        self.cur_block = cont_bb;
        const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
        const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
        _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = body_bb, .else_block = exit_bb });

        self.cur_block = exit_bb;
    }

    fn emitDateUtcCall(self: *FnBuilder, args: []const ir.ValueId) !ir.ValueId {
        var padded: [7]ir.ValueId = undefined;
        const defaults = [7]i64{ 1970, 0, 1, 0, 0, 0, 0 };
        for (0..7) |i| {
            if (i < args.len) {
                var av = args[i];
                if (self.f.insts.items[av].ty == .f64_t) {
                    av = try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = av });
                }
                padded[i] = av;
            } else {
                padded[i] = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = defaults[i] });
            }
        }
        const sp = try self.f.emitCallArgs(&padded);
        return self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .call_static,
            .ty = .i64_t,
            .symbol = try self.f.internSymbol("__home_rt_date_utc"),
            .args_start = sp.start,
            .args_len = sp.len,
        });
    }

    fn tryResolveStaticKeyName(self: *FnBuilder, key_node: NodeId) anyerror!?CookedStr {
        if (key_node == hir_mod.none_node_id) return null;
        return switch (self.hir.kindOf(key_node)) {
            .literal_string => try cookStringLiteral(self.allocator, self.sint.get(hir_mod.literalStringOf(self.hir, key_node).value)),
            .literal_number => blk: {
                const num = hir_mod.literalNumberOf(self.hir, key_node);
                const text = if (@floor(num) == num and num >= -9007199254740992.0 and num <= 9007199254740992.0)
                    try std.fmt.allocPrint(self.allocator, "{d}", .{@as(i64, @intFromFloat(num))})
                else
                    try std.fmt.allocPrint(self.allocator, "{d}", .{num});
                break :blk CookedStr{ .text = text, .owned = true };
            },
            .identifier => blk: {
                const nm = self.sint.get(hir_mod.identifierOf(self.hir, key_node).name);
                if (self.env.get(nm)) |v| {
                    const inst = self.f.insts.items[v];
                    if (inst.op == .const_str) {
                        const sid: usize = @intCast(inst.imm_i64);
                        if (sid < self.ctx.module_ir.strings.items.len) {
                            break :blk CookedStr{ .text = self.ctx.module_ir.strings.items[sid], .owned = false };
                        }
                    } else if (inst.op == .const_i64) {
                        const text = try std.fmt.allocPrint(self.allocator, "{d}", .{inst.imm_i64});
                        break :blk CookedStr{ .text = text, .owned = true };
                    }
                }
                break :blk null;
            },
            .binary_op => blk: {
                const bp = hir_mod.binopOf(self.hir, key_node);
                if (bp.op != .add) break :blk null;
                const lhs = (try self.tryResolveStaticKeyName(bp.lhs)) orelse break :blk null;
                defer lhs.deinit(self.allocator);
                const rhs = (try self.tryResolveStaticKeyName(bp.rhs)) orelse break :blk null;
                defer rhs.deinit(self.allocator);
                const joined = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ lhs.text, rhs.text });
                break :blk CookedStr{ .text = joined, .owned = true };
            },
            else => null,
        };
    }

    fn parseHashAlgCode(alg_raw: []const u8) i64 {
        if (std.ascii.eqlIgnoreCase(alg_raw, "sha512") or std.ascii.eqlIgnoreCase(alg_raw, "sha-512")) return 1;
        if (std.ascii.eqlIgnoreCase(alg_raw, "sha384") or std.ascii.eqlIgnoreCase(alg_raw, "sha-384")) return 2;
        if (std.ascii.eqlIgnoreCase(alg_raw, "sha1") or std.ascii.eqlIgnoreCase(alg_raw, "sha-1")) return 3;
        if (std.ascii.eqlIgnoreCase(alg_raw, "md5")) return 4;
        return 0;
    }

    fn parseBufWriteEnc(enc_raw: []const u8) i64 {
        if (std.ascii.eqlIgnoreCase(enc_raw, "hex")) return 2;
        if (std.ascii.eqlIgnoreCase(enc_raw, "base64")) return 3;
        if (std.ascii.eqlIgnoreCase(enc_raw, "base64url")) return 4;
        if (std.ascii.eqlIgnoreCase(enc_raw, "latin1") or std.ascii.eqlIgnoreCase(enc_raw, "binary") or std.ascii.eqlIgnoreCase(enc_raw, "ascii")) return 1;
        return 0;
    }

    fn emitStructuredClone(self: *FnBuilder, arg_node: NodeId, val: ir.ValueId, depth: usize) anyerror!ir.ValueId {
        if (depth >= 8) return val;
        if (self.ab_vals.contains(val)) {
            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            const sp_bl = try self.f.emitCallArgs(&.{val});
            const bl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try self.f.internSymbol("__home_rt_ab_byte_len"), .args_start = sp_bl.start, .args_len = sp_bl.len });
            const sp_sl = try self.f.emitCallArgs(&.{ val, z0, bl });
            const cl_ab = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_ab_slice"), .args_start = sp_sl.start, .args_len = sp_sl.len });
            try self.ab_vals.put(cl_ab, {});
            return cl_ab;
        }
        if (self.url_vals.contains(val)) {
            const f10 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
            const sp_h = try self.f.emitCallArgs(&.{ val, f10 });
            const href = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_url_part"), .args_start = sp_h.start, .args_len = sp_h.len });
            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            const sp_p = try self.f.emitCallArgs(&.{ href, z0 });
            const cl_u = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_url_parse"), .args_start = sp_p.start, .args_len = sp_p.len });
            try self.url_vals.put(cl_u, {});
            return cl_u;
        }
        if (self.usp_vals.contains(val)) {
            const sp_s = try self.f.emitCallArgs(&.{val});
            const qs = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_string_t, .symbol = try self.f.internSymbol("__home_rt_usp_to_string"), .args_start = sp_s.start, .args_len = sp_s.len });
            const sp_n = try self.f.emitCallArgs(&.{qs});
            const cl_usp = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_usp_new"), .args_start = sp_n.start, .args_len = sp_n.len });
            try self.usp_vals.put(cl_usp, {});
            return cl_usp;
        }
        if (self.date_vals.contains(val)) {
            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            const cl_d = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = val, .b = z0 });
            try self.date_vals.put(cl_d, {});
            return cl_d;
        }
        const ty = self.f.insts.items[val].ty;
        if (ty == .aot_obj_t) {
            if (self.shapeOfValue(arg_node, val)) |sid| {
                if (self.ctx.getShape(sid)) |shape| {
                    const cloned_obj = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .alloc_aot_obj,
                        .ty = .aot_obj_t,
                        .shape_id = sid,
                        .imm_i64 = @intCast(@max(shape.fields.items.len, 1)),
                    });
                    for (shape.fields.items) |sf| {
                        const fty = fieldKindToValType(sf.kind);
                        const fv = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .load_field,
                            .ty = fty,
                            .a = val,
                            .shape_id = sid,
                            .slot_index = sf.slot_index,
                        });
                        if (self.ctx.field_shapes.get(LowerContext.fieldMetaKey(sid, sf.slot_index))) |csid| {
                            try self.val_shapes.put(fv, csid);
                        }
                        if (self.ctx.field_arr_types.get(LowerContext.fieldMetaKey(sid, sf.slot_index))) |cety| {
                            try self.array_elem_types.put(fv, cety);
                        }
                        const cfv = try self.emitStructuredClone(hir_mod.none_node_id, fv, depth + 1);
                        _ = try self.f.emit(self.cur_block, .{
                            .id = 0,
                            .op = .store_field,
                            .ty = .void_t,
                            .a = cloned_obj,
                            .b = cfv,
                            .shape_id = sid,
                            .slot_index = sf.slot_index,
                        });
                    }
                    try self.val_shapes.put(cloned_obj, sid);
                    return cloned_obj;
                }
            }
            return val;
        }
        if (ty == .js_array_t) {
            const ety = self.array_elem_types.get(val) orelse .i64_t;
            const nety = self.nested_array_elem_types.get(val);
            const sp_cl = try self.f.emitCallArgs(&.{val});
            const cloned = try self.f.emit(self.cur_block, .{
                .id = 0,
                .op = .call_static,
                .ty = .js_array_t,
                .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"),
                .args_start = sp_cl.start,
                .args_len = sp_cl.len,
            });
            try self.array_elem_types.put(cloned, ety);
            if (nety) |nt| try self.nested_array_elem_types.put(cloned, nt);
            if (self.array_types.get(val)) |t| try self.array_types.put(cloned, t);
            // Deep-clone 2D arrays (`number[][]`, `string[][]`, etc.)
            if (ety == .js_array_t) {
                const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = cloned });
                const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
                const body_bb = try self.f.addBlock();
                const exit_bb = try self.f.addBlock();
                const g0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g0, .target_block = body_bb, .else_block = exit_bb });
                self.cur_block = body_bb;
                const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
                const inner = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = .js_array_t, .a = cloned, .b = ci });
                const sp_in = try self.f.emitCallArgs(&.{inner});
                const inner_cl = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_packed_arr_clone"), .args_start = sp_in.start, .args_len = sp_in.len });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = cloned, .b = ci, .c = inner_cl });
                const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
                const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
                _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = body_bb, .else_block = exit_bb });
                self.cur_block = exit_bb;
            }
            return cloned;
        }
        if (ty == .raw_ptr_t and self.map_val_types.contains(val)) {
            const kty = self.map_key_types.get(val) orelse .i64_t;
            const vty = self.map_val_types.get(val) orelse .i64_t;
            const is_set_v = self.set_vals.contains(val);
            const is_sk = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = if (kty == .js_string_t) 1 else 0 });
            const out_m = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_new") });
            try self.map_key_types.put(out_m, kty);
            try self.map_val_types.put(out_m, vty);
            if (is_set_v) try self.set_vals.put(out_m, {});
            const sp_k = try self.f.emitCallArgs(&.{val});
            const keys_a = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_keys"), .args_start = sp_k.start, .args_len = sp_k.len });
            const vals_a: ir.ValueId = if (is_set_v) keys_a else blk_v: {
                const sp_v = try self.f.emitCallArgs(&.{val});
                break :blk_v try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .js_array_t, .symbol = try self.f.internSymbol("__home_rt_map_values"), .args_start = sp_v.start, .args_len = sp_v.len });
            };
            const len_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .array_len, .ty = .i64_t, .a = keys_a });
            const z0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            const c1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
            const i_slot = try self.f.emit(self.cur_block, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = z0 });
            const body_bb = try self.f.addBlock();
            const exit_bb = try self.f.addBlock();
            const g0 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = z0, .b = len_v });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = g0, .target_block = body_bb, .else_block = exit_bb });
            self.cur_block = body_bb;
            const ci = try self.f.emit(self.cur_block, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = i_slot });
            const kv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = kty, .a = keys_a, .b = ci });
            const vv = if (is_set_v) c1 else try self.f.emit(self.cur_block, .{ .id = 0, .op = .get_packed_elem, .ty = vty, .a = vals_a, .b = ci });
            const sp_s = try self.emitMapArgs(&.{ out_m, kv, vv, is_sk });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .raw_ptr_t, .symbol = try self.f.internSymbol("__home_rt_map_set"), .args_start = sp_s.start, .args_len = sp_s.len });
            const ni = try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ci, .b = c1 });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = i_slot, .b = ni });
            const more = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = ni, .b = len_v });
            _ = try self.f.emit(self.cur_block, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = more, .target_block = body_bb, .else_block = exit_bb });
            self.cur_block = exit_bb;
            return out_m;
        }
        return val;
    }

    fn initClassFieldDefaults(self: *FnBuilder, obj: ir.ValueId, sid: sema_mod.ShapeId, depth: usize) anyerror!void {
        if (depth >= 32 or sid == 0 or sid > self.sema.shapes.items.len) return;
        const shape = &self.sema.shapes.items[sid - 1];
        if (shape.parent_shape) |psid| {
            try self.initClassFieldDefaults(obj, psid, depth + 1);
        }
        if (self.ctx.class_decls.get(shape.name)) |cref| {
            for (hir_mod.classMembers(&cref.mod.hir, cref.node)) |member| {
                if (cref.mod.hir.kindOf(member) != .object_property) continue;
                const op = hir_mod.objectPropertyOf(&cref.mod.hir, member);
                if (op.is_method or op.is_static or op.value == hir_mod.none_node_id) continue;
                const fname = identText(&cref.mod.hir, &cref.mod.sint, op.key) orelse continue;
                const slot = shape.findFieldSlot(fname) orelse continue;
                const init_v: ?ir.ValueId = if (cref.mod == self.mod)
                    try self.lowerExpr(op.value)
                else
                    try self.lowerCrossModConst(&cref.mod.hir, &cref.mod.sint, op.value);
                if (init_v) |iv| {
                    const store_v = try self.coerceToFieldKind(iv, shape.findFieldKind(fname) orelse .i64_val);
                    _ = try self.f.emit(self.cur_block, .{
                        .id = 0,
                        .op = .store_field,
                        .ty = .void_t,
                        .a = obj,
                        .b = store_v,
                        .shape_id = sid,
                        .slot_index = slot,
                    });
                }
            }
        }
    }

    fn findInheritedCtorClass(self: *FnBuilder, start_cname: []const u8) ?[]const u8 {
        var cur_name: []const u8 = start_cname;
        var depth: usize = 0;
        while (depth < 32) : (depth += 1) {
            if (self.ctx.class_has_ctor.contains(cur_name)) return cur_name;
            const sid = self.sema.class_to_shape.get(cur_name) orelse return null;
            if (sid == 0 or sid > self.sema.shapes.items.len) return null;
            const psid = self.sema.shapes.items[sid - 1].parent_shape orelse return null;
            if (psid == 0 or psid > self.sema.shapes.items.len) return null;
            cur_name = self.sema.shapes.items[psid - 1].name;
        }
        return null;
    }

    fn resolveMethodSymbol(self: *FnBuilder, start_sid: sema_mod.ShapeId, mname: []const u8) !?[]u8 {
        var cur_sid: ?sema_mod.ShapeId = start_sid;
        var depth: usize = 0;
        while (cur_sid != null and depth < 32) : (depth += 1) {
            const sid = cur_sid.?;
            if (sid == 0 or sid > self.sema.shapes.items.len) break;
            const shape = &self.sema.shapes.items[sid - 1];
            const cand = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ shape.name, mname });
            if (self.ctx.fn_return_types.contains(cand)) return cand;
            self.allocator.free(cand);
            cur_sid = shape.parent_shape;
        }
        return null;
    }

    fn coerceCallArgs(self: *FnBuilder, sym_name: []const u8, args: []ir.ValueId) !void {
        const ptys = self.ctx.fn_param_types.get(sym_name) orelse return;
        for (args, 0..) |*av, ai| {
            if (ai >= ptys.len) break;
            const want = ptys[ai];
            const inst = self.f.insts.items[av.*];
            const is_pointer = want == .js_string_t or want == .js_array_t;
            av.* = if (inst.ty == .nanbox_t and is_pointer and inst.op != .const_undef)
                try self.unboxPtr(av.*, want)
            else if (inst.ty == .nanbox_t and !self.isEmptyConst(av.*) and (want == .f64_t or ((want == .i64_t or want == .bool_t) and self.isBoxed(av.*))))
                try self.coerceStore(av.*, want)
            else
                try emitNumberAs(self.f, self.cur_block, av.*, want);
        }
        const decl = self.ctx.fn_nodes.get(sym_name) orelse return;
        const params = hir_mod.fnParams(&decl.mod.hir, decl.node);
        const has_this = @intFromBool(ptys.len > params.len);
        for (params, 0..) |pid, i| {
            if (i + has_this >= args.len) break;
            const annotation = hir_mod.parameterOf(&decl.mod.hir, pid).type_annotation;
            const pt = try self.ctx.types.?.fromNode(decl.mod, annotation);
            const arg = &args[i + has_this];
            // Only the value itself says which type of `string | number` it has.
            if (pt == .unknown and ptys[i + has_this] == .nanbox_t and self.ctx.types.?.isMixedUnion(decl.mod, annotation, 0)) {
                arg.* = try self.boxElement(arg.*, .unknown);
            }
            arg.* = try self.toNumberArray(arg.*, pt, false);
            arg.* = try self.toBoxedArray(arg.*, pt);
            if (pt == .maybe and holdsBoxed(pt.maybe.*) and ptys[i + has_this] == .nanbox_t) arg.* = try self.coerceStore(arg.*, .nanbox_t);
        }
    }

    fn nanboxToStr(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        if (self.f.insts.items[v].ty != .nanbox_t) return v;
        const sp = try self.f.emitCallArgs(&.{v});
        return self.f.emit(self.cur_block, .{
            .id = 0,
            .op = .call_static,
            .ty = .js_string_t,
            .symbol = try self.f.internSymbol("__home_rt_nanbox_to_str"),
            .args_start = sp.start,
            .args_len = sp.len,
        });
    }

    fn toF64(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        const ty = self.f.insts.items[v].ty;
        if (ty == .f64_t) return v;
        if (ty == .nanbox_t) return self.f.emit(self.cur_block, .{ .id = 0, .op = .unbox_f64, .ty = .f64_t, .a = v });
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = v });
    }

    fn lowerCrossModConst(self: *FnBuilder, ohir: *const Hir, osint: *const StringInterner, nid: NodeId) !?ir.ValueId {
        return switch (ohir.kindOf(nid)) {
            .literal_number => blk: {
                const fv = hir_mod.literalNumberOf(ohir, nid);
                if (@floor(fv) == fv and @abs(fv) < 9007199254740991.0) {
                    break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intFromFloat(fv) });
                }
                break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = fv });
            },
            .literal_bool => try self.f.emit(self.cur_block, .{
                .id = 0,
                .op = .const_bool,
                .ty = .bool_t,
                .imm_i64 = if (hir_mod.literalBoolOf(ohir, nid)) 1 else 0,
            }),
            .literal_string => blk: {
                const raw_s = osint.get(hir_mod.literalStringOf(ohir, nid).value);
                const cooked = try cookStringLiteral(self.allocator, raw_s);
                defer cooked.deinit(self.allocator);
                _ = try self.const_pool.internString(cooked.text);
                const sid = try self.ctx.module_ir.addString(cooked.text);
                break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
            },
            else => null,
        };
    }

    /// `setTimeout`, `clearTimeout` and `queueMicrotask`.
    fn lowerTimerCall(self: *FnBuilder, name: []const u8, args: []const ir.ValueId) !?ir.ValueId {
        const Fn = enum { setTimeout, clearTimeout, queueMicrotask };
        const which = std.meta.stringToEnum(Fn, name) orelse return null;
        if (args.len == 0 or !self.ctx.types.?.isGlobal(&self.scope(), name)) return null;
        if (which == .clearTimeout) {
            _ = try self.callRuntime("__home_rt_clear_timeout", .void_t, &.{try self.toI64(args[0])});
            return try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
        }
        const callback = if (self.f.insts.items[args[0]].ty == .nanbox_t) try self.unboxPtr(args[0], .js_closure_t) else args[0];
        if (which == .queueMicrotask) {
            _ = try self.callRuntime("__home_rt_queue_microtask", .void_t, &.{callback});
            return try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_undef, .ty = .nanbox_t });
        }
        // Leaving out the arguments for the callback would run it with the wrong ones.
        if (args.len > 2) return error.UnsupportedTimerArguments;
        const delay = if (args.len == 2) try self.toI64(args[1]) else try self.constInt(1);
        return try self.callRuntime("__home_rt_set_timeout", .i64_t, &.{ callback, delay });
    }

    fn toI64(self: *FnBuilder, v: ir.ValueId) !ir.ValueId {
        if (self.f.insts.items[v].ty == .i64_t) return v;
        return self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = try self.toF64(v) });
    }

    /// Call the global conversion function `name`; `null` when there is none of that name.
    fn lowerConversion(self: *FnBuilder, name: []const u8, args: []const ir.ValueId) anyerror!?ir.ValueId {
        if (args.len == 0 or !StaticTypes.conversions.has(name)) return null;
        const given = args[0];
        // `isNaN` and `isFinite` look at the number a boxed value stands for.
        const av = if (self.f.insts.items[given].ty == .nanbox_t and std.mem.startsWith(u8, name, "is")) try self.toF64(given) else given;
        if (std.mem.eql(u8, name, "String")) {
            return switch (self.f.insts.items[av].ty) {
                .js_string_t => av,
                .nanbox_t => try self.nanboxToStr(av),
                .js_array_t => try self.arrayToStr(av),
                .aot_obj_t => try self.nanboxToStr(try self.boxValue(av, .unknown)),
                .f64_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .f64_to_str, .ty = .js_string_t, .a = av }),
                .bool_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .bool_to_str, .ty = .js_string_t, .a = av }),
                else => try self.f.emit(self.cur_block, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = av }),
            };
        }
        if (std.mem.eql(u8, name, "Number")) {
            return switch (self.f.insts.items[av].ty) {
                .nanbox_t => try self.toF64(av),
                .js_string_t => try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_to_f64, .ty = .f64_t, .a = av }),
                .bool_t => blk: {
                    const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                    break :blk try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = av, .b = z });
                },
                else => av,
            };
        }
        if (std.mem.eql(u8, name, "Boolean")) {
            return try self.toBranchCond(av);
        }
        if (std.mem.eql(u8, name, "parseInt")) {
            const as_str = (try self.lowerConversion("String", args[0..1])).?;
            const radix_v = if (args.len >= 2)
                try emitNumberAs(self.f, self.cur_block, args[1], .i64_t)
            else
                try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
            const sp = try self.f.emitCallArgs(&.{ as_str, radix_v });
            return try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_parse_int"), .args_start = sp.start, .args_len = sp.len });
        }
        if (std.mem.eql(u8, name, "parseFloat")) {
            const as_str = (try self.lowerConversion("String", args[0..1])).?;
            const sp = try self.f.emitCallArgs(&.{as_str});
            return try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_parse_float"), .args_start = sp.start, .args_len = sp.len });
        }
        if (std.mem.eql(u8, name, "isNaN")) {
            const aty = self.f.insts.items[av].ty;
            if (aty == .f64_t) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = av, .b = av });
            }
            if (aty == .js_string_t) {
                const fv = try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_to_f64, .ty = .f64_t, .a = av });
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = fv, .b = fv });
            }
            return try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 0 });
        }
        if (std.mem.eql(u8, name, "isFinite")) {
            const aty = self.f.insts.items[av].ty;
            if (aty == .f64_t or aty == .js_string_t) {
                const fv = if (aty == .js_string_t)
                    try self.f.emit(self.cur_block, .{ .id = 0, .op = .str_to_f64, .ty = .f64_t, .a = av })
                else
                    av;
                const abs_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = fv });
                const inf_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.inf(f64) });
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = abs_v, .b = inf_v });
            }
            return try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_bool, .ty = .bool_t, .imm_i64 = 1 });
        }
        return null;
    }

    fn lowerMathIntrinsic(self: *FnBuilder, mname: []const u8, args: []const ir.ValueId) !?ir.ValueId {
        if (args.len == 0 and std.mem.eql(u8, mname, "random")) {
            return try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_math_random") });
        }
        if (args.len >= 1) {
            if (std.mem.eql(u8, mname, "sqrt")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_sqrt, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "abs")) {
                const ty = self.f.insts.items[args[0]].ty;
                return try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .math_abs,
                    .ty = if (ty == .f64_t) .f64_t else .i64_t,
                    .a = args[0],
                });
            }
            if (std.mem.eql(u8, mname, "floor")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_floor, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "ceil")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_ceil, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "trunc")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_trunc, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "round")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_round, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "sin")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_sin, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "cos")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_cos, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "tan")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_tan, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "exp")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_exp, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "log")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_log, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "log2")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_log2, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "log10")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_log10, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "fround")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_fround, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "cbrt")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_cbrt, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "expm1")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_expm1, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            if (std.mem.eql(u8, mname, "log1p")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_log1p, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
            const unary_libm: ?[]const u8 = if (std.mem.eql(u8, mname, "asin"))
                "__home_rt_math_asin"
            else if (std.mem.eql(u8, mname, "acos"))
                "__home_rt_math_acos"
            else if (std.mem.eql(u8, mname, "atan"))
                "__home_rt_math_atan"
            else if (std.mem.eql(u8, mname, "sinh"))
                "__home_rt_math_sinh"
            else if (std.mem.eql(u8, mname, "cosh"))
                "__home_rt_math_cosh"
            else if (std.mem.eql(u8, mname, "tanh"))
                "__home_rt_math_tanh"
            else if (std.mem.eql(u8, mname, "acosh"))
                "__home_rt_math_acosh"
            else if (std.mem.eql(u8, mname, "asinh"))
                "__home_rt_math_asinh"
            else if (std.mem.eql(u8, mname, "atanh"))
                "__home_rt_math_atanh"
            else if (std.mem.eql(u8, mname, "f16round"))
                "__home_rt_math_f16round"
            else
                null;
            if (unary_libm) |sym_name| {
                const fa = try self.toF64(args[0]);
                const sp = try self.f.emitCallArgs(&.{fa});
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol(sym_name), .args_start = sp.start, .args_len = sp.len });
            }
            if (std.mem.eql(u8, mname, "sign")) {
                const v = args[0];
                const is_fp = self.f.insts.items[v].ty == .f64_t;
                if (is_fp) {
                    // ECMA-262: `Math.sign(NaN) === NaN`, `Math.sign(-0) === -0`, `Math.sign(+0) === +0`, `Math.sign(x>0) === 1`, `Math.sign(x<0) === -1`.
                    const zf = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 });
                    const p1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 1.0 });
                    const m1 = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = -1.0 });
                    const is_neg = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = v, .b = zf });
                    // For 0.0, -0.0, and NaN, neither `< 0` nor `> 0` holds, so returning `v` itself preserves NaN, -0.0, and +0.0!
                    const neg_or_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .f64_t, .a = is_neg, .b = m1, .c = v });
                    const is_pos = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = v, .b = zf });
                    return try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .f64_t, .a = is_pos, .b = p1, .c = neg_or_v });
                }
                const z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
                const pos_one = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
                const neg_one = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
                const is_neg = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = v, .b = z });
                const neg_or_z = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = is_neg, .b = neg_one, .c = z });
                const is_pos = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = v, .b = z });
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .i64_t, .a = is_pos, .b = pos_one, .c = neg_or_z });
            }
            if (std.mem.eql(u8, mname, "clz32")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_clz32, .ty = .i64_t, .a = args[0] });
            }
            if (args.len == 1 and std.mem.eql(u8, mname, "hypot")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = try self.toF64(args[0]) });
            }
        }
        if (args.len == 0 and std.mem.eql(u8, mname, "hypot")) {
            return try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 });
        }
        if (args.len >= 2) {
            if (std.mem.eql(u8, mname, "min") or std.mem.eql(u8, mname, "max")) {
                var is_fp = false;
                for (args) |a| {
                    if (self.f.insts.items[a].ty == .f64_t) {
                        is_fp = true;
                        break;
                    }
                }
                const op: ir.Opcode = if (std.mem.eql(u8, mname, "min")) .math_min else .math_max;
                var acc = if (is_fp) try self.toF64(args[0]) else args[0];
                for (args[1..]) |arg| {
                    const rhs = if (is_fp) try self.toF64(arg) else arg;
                    acc = try self.f.emit(self.cur_block, .{ .id = 0, .op = op, .ty = if (is_fp) .f64_t else .i64_t, .a = acc, .b = rhs });
                }
                return acc;
            }
            if (std.mem.eql(u8, mname, "pow")) {
                return try self.f.emit(self.cur_block, .{
                    .id = 0,
                    .op = .math_pow,
                    .ty = .f64_t,
                    .a = try self.toF64(args[0]),
                    .b = try self.toF64(args[1]),
                });
            }
            if (std.mem.eql(u8, mname, "hypot")) {
                // Overflow- & underflow-safe hardware hypot: `max_abs * sqrt(sum((|a_i| / max_abs)^2))`!
                var abs_vals: std.ArrayListUnmanaged(ir.ValueId) = .empty;
                defer abs_vals.deinit(self.allocator);
                var max_abs: ir.ValueId = undefined;
                for (args, 0..) |arg, ai| {
                    const fa = try self.toF64(arg);
                    const av = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = fa });
                    try abs_vals.append(self.allocator, av);
                    max_abs = if (ai == 0) av else try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_max, .ty = .f64_t, .a = max_abs, .b = av });
                }
                const zf = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 });
                const inf_v = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.inf(f64) });
                const is_zero = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = max_abs, .b = zf });
                const is_inf = try self.f.emit(self.cur_block, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = max_abs, .b = inf_v });
                const one_f = try self.f.emit(self.cur_block, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 1.0 });
                const safe_m = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .f64_t, .a = is_zero, .b = one_f, .c = max_abs });
                var sum_sq: ?ir.ValueId = null;
                for (abs_vals.items) |av| {
                    const ratio = try self.f.emit(self.cur_block, .{ .id = 0, .op = .div_f64, .ty = .f64_t, .a = av, .b = safe_m });
                    const sq = try self.f.emit(self.cur_block, .{ .id = 0, .op = .mul_f64, .ty = .f64_t, .a = ratio, .b = ratio });
                    sum_sq = if (sum_sq) |prev|
                        try self.f.emit(self.cur_block, .{ .id = 0, .op = .add_f64, .ty = .f64_t, .a = prev, .b = sq })
                    else
                        sq;
                }
                const root = try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_sqrt, .ty = .f64_t, .a = sum_sq.? });
                const scaled = try self.f.emit(self.cur_block, .{ .id = 0, .op = .mul_f64, .ty = .f64_t, .a = max_abs, .b = root });
                const nz_res = try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .f64_t, .a = is_zero, .b = zf, .c = scaled });
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .select, .ty = .f64_t, .a = is_inf, .b = inf_v, .c = nz_res });
            }
            if (std.mem.eql(u8, mname, "imul")) {
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .math_imul, .ty = .i64_t, .a = args[0], .b = args[1] });
            }
            if (std.mem.eql(u8, mname, "atan2")) {
                const fy = try self.toF64(args[0]);
                const fx = try self.toF64(args[1]);
                const sp = try self.f.emitCallArgs(&.{ fy, fx });
                return try self.f.emit(self.cur_block, .{ .id = 0, .op = .call_static, .ty = .f64_t, .symbol = try self.f.internSymbol("__home_rt_math_atan2"), .args_start = sp.start, .args_len = sp.len });
            }
        }
        return null;
    }
};

fn isBuiltinErrorName(name: []const u8) bool {
    return std.mem.eql(u8, name, "Error") or
        std.mem.eql(u8, name, "TypeError") or
        std.mem.eql(u8, name, "RangeError") or
        std.mem.eql(u8, name, "SyntaxError") or
        std.mem.eql(u8, name, "ReferenceError") or
        std.mem.eql(u8, name, "URIError") or
        std.mem.eql(u8, name, "EvalError");
}

fn scanSourceIdentifiers(src: []const u8, out: *std.StringHashMap(void)) !void {
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (std.ascii.isAlphabetic(c) or c == '_' or c == '$') {
            const start = i;
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_' or src[i] == '$')) i += 1;
            try out.put(src[start..i], {});
        } else {
            i += 1;
        }
    }
}

fn inferModuleGlobalInfo(
    mod: *const mg.LoadedModule,
    vp: hir_mod.VarDeclPayload,
    sema: *const sema_mod.ProgramSema,
    fn_ret_types: *const std.StringHashMap(ir.ValType),
    fn_ret_shapes: *const std.StringHashMap(sema_mod.ShapeId),
    slot: i64,
) ModuleGlobalInfo {
    var info = ModuleGlobalInfo{ .slot = slot, .ty = .i64_t };
    const ann_ty = typeFromHir(&mod.hir, &mod.sint, vp.type_annotation, sema);
    if (ann_ty != .nanbox_t) info.ty = ann_ty;
    if (typeRefName(&mod.hir, &mod.sint, vp.type_annotation)) |tn| {
        if (sema.class_to_shape.get(tn)) |sid| {
            info.ty = .aot_obj_t;
            info.shape_id = sid;
        }
    }
    if (vp.init == hir_mod.none_node_id) return info;
    var init_id = vp.init;
    while (init_id != hir_mod.none_node_id) {
        const k = mod.hir.kindOf(init_id);
        if (k == .as_expr or k == .satisfies_expr or k == .type_assertion or k == .non_null_expr) {
            init_id = hir_mod.asExpressionOf(&mod.hir, init_id).expr;
        } else break;
    }
    switch (mod.hir.kindOf(init_id)) {
        .literal_number => {
            const fv = hir_mod.literalNumberOf(&mod.hir, init_id);
            if (info.ty != .f64_t) {
                info.ty = if (@floor(fv) == fv and @abs(fv) < 9007199254740991.0) .i64_t else .f64_t;
            }
        },
        .unary_op => {
            const up = hir_mod.unaryOf(&mod.hir, init_id);
            if (up.op == .neg and mod.hir.kindOf(up.operand) == .literal_number) {
                const fv = hir_mod.literalNumberOf(&mod.hir, up.operand);
                if (fv == 0.0) {
                    info.ty = .f64_t;
                } else if (info.ty != .f64_t) {
                    info.ty = if (@floor(fv) == fv and @abs(fv) < 9007199254740991.0) .i64_t else .f64_t;
                }
            }
        },
        .literal_bool => info.ty = .bool_t,
        .literal_string, .template_literal => info.ty = .js_string_t,
        .array_literal => {
            info.ty = .js_array_t;
            const al = hir_mod.arrayLiteralOf(&mod.hir, init_id);
            const elems = mod.hir.childSlice(al.elements_start, al.elements_len);
            var ety: ir.ValType = .i64_t;
            for (elems) |e| {
                const ek = mod.hir.kindOf(e);
                if (ek == .literal_string or ek == .template_literal) {
                    ety = .js_string_t;
                } else if (ek == .literal_number) {
                    const fv = hir_mod.literalNumberOf(&mod.hir, e);
                    if (@floor(fv) != fv and ety != .js_string_t) ety = .f64_t;
                }
            }
            info.array_elem_type = ety;
        },
        .object_literal => {
            info.ty = .aot_obj_t;
            if (sema.obj_lit_shapes.get(sema_mod.ProgramSema.objLitKey(mod.id, init_id))) |sid| {
                info.shape_id = sid;
            }
        },
        .new_expr => {
            const cp = hir_mod.callOf(&mod.hir, init_id);
            if (identText(&mod.hir, &mod.sint, cp.callee)) |cname| {
                if (std.mem.eql(u8, cname, "Map") or std.mem.eql(u8, cname, "Set")) {
                    info.ty = .raw_ptr_t;
                    info.map_val_type = .i64_t;
                    info.map_key_type = .i64_t;
                    info.is_set = std.mem.eql(u8, cname, "Set");
                } else if (std.mem.eql(u8, cname, "Date")) {
                    info.ty = .i64_t;
                    info.is_date = true;
                } else if (TypedKind.fromName(cname)) |kind| {
                    info.ty = .js_array_t;
                    info.array_elem_type = if (kind.isFloat()) .f64_t else .i64_t;
                } else if (std.mem.eql(u8, cname, "Array")) {
                    info.ty = .js_array_t;
                    info.array_elem_type = .i64_t;
                } else if (sema.class_to_shape.get(cname)) |sid| {
                    info.ty = .aot_obj_t;
                    info.shape_id = sid;
                }
            }
        },
        .call_expr => {
            const cp = hir_mod.callOf(&mod.hir, init_id);
            if (mod.hir.kindOf(cp.callee) == .member_access) {
                const mp = hir_mod.memberOf(&mod.hir, cp.callee);
                const mname = mod.sint.get(mp.name);
                if (isHttpServer(&mod.hir, &mod.sint, init_id)) {
                    info.ty = .raw_ptr_t;
                    info.is_http_server = true;
                    return info;
                }
                if (std.mem.eql(u8, mname, "fill") or std.mem.eql(u8, mname, "slice") or std.mem.eql(u8, mname, "copyWithin")) {
                    const sub_vp = hir_mod.VarDeclPayload{ .name = vp.name, .type_annotation = vp.type_annotation, .init = mp.object };
                    return inferModuleGlobalInfo(mod, sub_vp, sema, fn_ret_types, fn_ret_shapes, slot);
                }
            } else if (identText(&mod.hir, &mod.sint, cp.callee)) |fname| {
                if (fn_ret_types.get(fname)) |rt| {
                    info.ty = rt;
                } else if (std.mem.eql(u8, fname, "Array")) {
                    info.ty = .js_array_t;
                    info.array_elem_type = .i64_t;
                }
                if (fn_ret_shapes.get(fname)) |rs| info.shape_id = rs;
            }
        },
        else => {},
    }
    return info;
}

fn valTypeToFieldKind(ty: ir.ValType) aot_rt.compiled_shape.FieldKind {
    return switch (ty) {
        .i32_t => .i32_val,
        .i64_t => .i64_val,
        .f64_t => .f64_val,
        .bool_t => .bool_val,
        .js_string_t => .js_string,
        .js_array_t => .js_array,
        .aot_obj_t => .aot_obj,
        else => .nanbox,
    };
}

pub fn unwrapExport(hir: *const Hir, id: NodeId) NodeId {
    if (id == hir_mod.none_node_id) return id;
    if (hir.kindOf(id) == .export_decl) return hir_mod.exportOf(hir, id).decl;
    return id;
}

pub fn identText(hir: *const Hir, sint: *const StringInterner, id: NodeId) ?[]const u8 {
    if (id == hir_mod.none_node_id or hir.kindOf(id) != .identifier) return null;
    return sint.get(hir_mod.identifierOf(hir, id).name);
}

fn objBindingName(hir: *const Hir, sint: *const StringInterner, id: NodeId) ?[]const u8 {
    if (id == hir_mod.none_node_id) return null;
    if (hir.kindOf(id) == .this_expr) return "this";
    return identText(hir, sint, id);
}

fn typeRefName(hir: *const Hir, sint: *const StringInterner, id: NodeId) ?[]const u8 {
    if (id == hir_mod.none_node_id or hir.kindOf(id) != .type_ref) return null;
    return sint.get(hir_mod.typeRefOf(hir, id).name);
}

pub fn isNumberTypeAnnotation(hir: *const Hir, sint: *const StringInterner, tid: NodeId) bool {
    const name = typeRefName(hir, sint, tid) orelse return false;
    return std.mem.eql(u8, name, "number");
}

/// How a value of static type `t` is held when it is a pointer; `null` when it is not one.
fn pointerType(t: StaticType) ?ir.ValType {
    return switch (t) {
        .string => .js_string_t,
        .array, .typed, .tuple => .js_array_t,
        .class, .declared, .literal => .aot_obj_t,
        else => null,
    };
}

/// The representation of a parameter without an annotation, which its default value may tell.
fn untypedParamType(hir: *const Hir, sint: *const StringInterner, pp: hir_mod.ParameterPayload, default: StaticType, is_float: bool) ir.ValType {
    if (pointerType(default)) |ty| return ty;
    if (default == .boolean) return .bool_t;
    return if (is_float or subtreeHasFloat(hir, sint, pp.default_value)) .f64_t else .i64_t;
}

/// Bits of the parameters that are `number`, by annotation or default value. Constructors and setters take all of these as f64,
/// because `number` fields are stored that way.
pub fn numberParamMask(types: *StaticTypes, mod: *const mg.LoadedModule, fn_id: NodeId) !u64 {
    const hir = &mod.hir;
    var mask: u64 = 0;
    for (hir_mod.fnParams(hir, fn_id), 0..) |pid, i| {
        if (i >= 64) break;
        const pp = hir_mod.parameterOf(hir, pid);
        const is_number = if (pp.type_annotation != hir_mod.none_node_id)
            isNumberTypeAnnotation(hir, &mod.sint, pp.type_annotation)
        else
            try types.defaultType(mod, fn_id, i) == .number;
        if (is_number) mask |= @as(u64, 1) << @intCast(i);
    }
    return mask;
}

fn computeFnParamTypes(
    allocator: std.mem.Allocator,
    types: *StaticTypes,
    mod: *const mg.LoadedModule,
    fn_id: NodeId,
    has_this: bool,
    float_arg_mask: u64,
    param_hints: ?[]const ParamHint,
) ![]ir.ValType {
    const hir = &mod.hir;
    const sint = &mod.sint;
    const sema = types.sema;
    const fp = hir_mod.fnDeclOf(hir, fn_id);
    const body_uses_floats = subtreeHasFloat(hir, sint, fp.body);
    const params = hir_mod.fnParams(hir, fn_id);
    const total = params.len + @as(usize, if (has_this) 1 else 0);
    const out = try allocator.alloc(ir.ValType, total);
    var oi: usize = 0;
    if (has_this) {
        out[0] = .aot_obj_t;
        oi = 1;
    }
    for (params, 0..) |pid, user_pi| {
        const pp = hir_mod.parameterOf(hir, pid);
        const pnk = if (pp.name != hir_mod.none_node_id) hir.kindOf(pp.name) else .identifier;
        const is_pat_param = (pnk == .array_pattern or pnk == .object_pattern);
        var pty = if (pp.flags.is_rest or pnk == .array_pattern)
            ir.ValType.js_array_t
        else if (pnk == .object_pattern)
            ir.ValType.aot_obj_t
        else
            typeFromHir(hir, sint, pp.type_annotation, sema);
        const has_float_call_arg = user_pi < 64 and ((float_arg_mask >> @intCast(user_pi)) & 1) != 0;
        if (!pp.flags.is_rest and !is_pat_param and pp.type_annotation == hir_mod.none_node_id and pty == .nanbox_t) {
            if (param_hints) |hs| {
                if (user_pi < hs.len) {
                    if (hs[user_pi].ty) |hty| {
                        pty = hty;
                    } else {
                        pty = untypedParamType(hir, sint, pp, try types.defaultType(mod, fn_id, user_pi), body_uses_floats or has_float_call_arg);
                    }
                } else {
                    pty = untypedParamType(hir, sint, pp, try types.defaultType(mod, fn_id, user_pi), body_uses_floats or has_float_call_arg);
                }
            } else {
                pty = untypedParamType(hir, sint, pp, try types.defaultType(mod, fn_id, user_pi), body_uses_floats or has_float_call_arg);
            }
        } else if (!pp.flags.is_rest and !is_pat_param and pty == .i64_t and has_float_call_arg and isNumberTypeAnnotation(hir, sint, pp.type_annotation)) {
            pty = .f64_t;
        }
        if (!is_pat_param) {
            if (types.http_params.get(mod.id, fn_id, user_pi)) |http_param| pty = http_param.valType();
        }
        out[oi] = pty;
        oi += 1;
    }
    return out;
}

const array_hint_methods = std.StaticStringMap(void).initComptime(.{
    .{"length"}, .{"push"},   .{"pop"},     .{"slice"},  .{"fill"},   .{"map"},
    .{"filter"}, .{"reduce"}, .{"forEach"}, .{"join"},   .{"concat"}, .{"indexOf"},
    .{"includes"},
});

fn scanParamBodyUsage(
    allocator: std.mem.Allocator,
    hir: *const Hir,
    sint: *const StringInterner,
    node: NodeId,
    pname: []const u8,
    hint: *ParamHint,
) anyerror!void {
    if (node == hir_mod.none_node_id) return;
    switch (hir.kindOf(node)) {
        .element_access => {
            const ep = hir_mod.elementOf(hir, node);
            if (identText(hir, sint, ep.object)) |used| {
                if (std.mem.eql(u8, used, pname)) {
                    hint.ty = .js_array_t;
                }
            }
        },
        .member_access => {
            const mp = hir_mod.memberOf(hir, node);
            const mname = sint.get(mp.name);
            if (identText(hir, sint, mp.object)) |used| {
                if (std.mem.eql(u8, used, pname)) {
                    if (array_hint_methods.has(mname)) {
                        if (hint.ty == null) hint.ty = .js_array_t;
                    } else if (!number_methods.has(mname)) {
                        hint.ty = .aot_obj_t;
                    }
                }
            } else if (hir.kindOf(mp.object) == .element_access) {
                const ep = hir_mod.elementOf(hir, mp.object);
                if (identText(hir, sint, ep.object)) |used| {
                    if (std.mem.eql(u8, used, pname)) {
                        hint.ty = .js_array_t;
                        if (!number_methods.has(mname)) hint.arr_elem_ty = .aot_obj_t;
                    }
                }
            }
        },
        .fn_decl, .fn_expr, .arrow_fn => {
            for (hir_mod.fnParams(hir, node)) |pid| {
                if (identText(hir, sint, hir_mod.parameterOf(hir, pid).name)) |inner_n| {
                    if (std.mem.eql(u8, inner_n, pname)) return;
                }
            }
        },
        else => {},
    }
    var children: std.ArrayListUnmanaged(NodeId) = .empty;
    defer children.deinit(allocator);
    try appendChildren(allocator, hir, node, &children);
    for (children.items) |child| try scanParamBodyUsage(allocator, hir, sint, child, pname, hint);
}

fn inferExprHint(hir: *const Hir, sint: *const StringInterner, id: NodeId, var_hints: *const std.StringHashMap(ParamHint)) ParamHint {
    if (id == hir_mod.none_node_id) return .{};
    return switch (hir.kindOf(id)) {
        .identifier => if (identText(hir, sint, id)) |vn| (var_hints.get(vn) orelse .{}) else .{},
        .array_literal => .{ .ty = .js_array_t },
        .object_literal => .{ .ty = .aot_obj_t },
        .new_expr => blk_new: {
            const cp = hir_mod.callOf(hir, id);
            if (identText(hir, sint, cp.callee)) |cname| {
                if (TypedKind.fromName(cname)) |kind| {
                    break :blk_new .{ .ty = .js_array_t, .arr_elem_ty = if (kind.isFloat()) .f64_t else .i64_t };
                }
                if (std.mem.eql(u8, cname, "Array")) {
                    break :blk_new .{ .ty = .js_array_t, .arr_elem_ty = .i64_t };
                }
            }
            break :blk_new .{};
        },
        .call_expr => blk_call: {
            const cp = hir_mod.callOf(hir, id);
            if (hir.kindOf(cp.callee) == .member_access) {
                const mp = hir_mod.memberOf(hir, cp.callee);
                const mname = sint.get(mp.name);
                if (std.mem.eql(u8, mname, "fill") or std.mem.eql(u8, mname, "slice") or std.mem.eql(u8, mname, "copyWithin")) {
                    break :blk_call inferExprHint(hir, sint, mp.object, var_hints);
                }
            } else if (identText(hir, sint, cp.callee)) |fname| {
                break :blk_call .{ .arr_elem_source_fn = fname, .obj_source_fn = fname };
            }
            break :blk_call .{};
        },
        else => .{},
    };
}

fn mergeParamHint(dst: *ParamHint, src: ParamHint) bool {
    var changed = false;
    if (dst.ty == null and src.ty != null) {
        dst.ty = src.ty;
        changed = true;
    }
    if (dst.arr_elem_ty == null and src.arr_elem_ty != null) {
        dst.arr_elem_ty = src.arr_elem_ty;
        changed = true;
    }
    if (dst.arr_elem_source_fn == null and src.arr_elem_source_fn != null) {
        dst.arr_elem_source_fn = src.arr_elem_source_fn;
        changed = true;
    }
    if (dst.obj_source_fn == null and src.obj_source_fn != null) {
        dst.obj_source_fn = src.obj_source_fn;
        changed = true;
    }
    return changed;
}

fn propagateCallHints(
    allocator: std.mem.Allocator,
    hir: *const Hir,
    sint: *const StringInterner,
    node: NodeId,
    enclosing_fn: ?[]const u8,
    enclosing_params: []const []const u8,
    var_hints: *const std.StringHashMap(ParamHint),
    hints: *std.StringHashMap([]ParamHint),
) anyerror!bool {
    if (node == hir_mod.none_node_id) return false;
    var changed = false;
    if (hir.kindOf(node) == .call_expr) {
        const cp = hir_mod.callOf(hir, node);
        const args = hir_mod.callArgs(hir, node);
        if (identText(hir, sint, cp.callee)) |callee_name| {
            if (hints.get(callee_name)) |callee_hints| {
                for (args, 0..) |a, ai| {
                    if (ai >= callee_hints.len) break;
                    // Check if `a` is one of the enclosing function's parameters
                    var matched_caller_pi: ?usize = null;
                    if (enclosing_fn != null) {
                        if (identText(hir, sint, a)) |aname| {
                            for (enclosing_params, 0..) |epn, epi| {
                                if (std.mem.eql(u8, epn, aname)) {
                                    matched_caller_pi = epi;
                                    break;
                                }
                            }
                        }
                    }
                    if (matched_caller_pi) |epi| {
                        if (hints.get(enclosing_fn.?)) |caller_hints| {
                            if (epi < caller_hints.len) {
                                if (mergeParamHint(&callee_hints[ai], caller_hints[epi])) changed = true;
                                if (mergeParamHint(&caller_hints[epi], callee_hints[ai])) changed = true;
                            }
                        }
                    } else {
                        const eh = inferExprHint(hir, sint, a, var_hints);
                        if (eh.ty != null or eh.arr_elem_ty != null or eh.arr_elem_source_fn != null or eh.obj_source_fn != null) {
                            var filtered = eh;
                            if (filtered.ty == null and callee_hints[ai].ty != .js_array_t) {
                                filtered.arr_elem_source_fn = null;
                            }
                            if (filtered.ty == null and callee_hints[ai].ty != .aot_obj_t) {
                                filtered.obj_source_fn = null;
                            }
                            if (mergeParamHint(&callee_hints[ai], filtered)) changed = true;
                        }
                    }
                }
            }
        }
    }
    var children: std.ArrayListUnmanaged(NodeId) = .empty;
    defer children.deinit(allocator);
    try appendChildren(allocator, hir, node, &children);
    for (children.items) |child| {
        if (try propagateCallHints(allocator, hir, sint, child, enclosing_fn, enclosing_params, var_hints, hints)) {
            changed = true;
        }
    }
    return changed;
}

fn collectUntypedParamHints(
    allocator: std.mem.Allocator,
    graph: *const mg.ModuleGraph,
    hints: *std.StringHashMap([]ParamHint),
) !void {
    var var_hints = std.StringHashMap(ParamHint).init(allocator);
    defer var_hints.deinit();

    // 1. Direct body usage for all top-level functions + top-level var initializers.
    for (graph.init_order.items) |mod_id| {
        const mod = &graph.modules.items[mod_id];
        if (mod.kind == .json or mod.root == hir_mod.none_node_id or mod.hir.kindOf(mod.root) != .block_stmt) continue;
        for (hir_mod.blockStmts(&mod.hir, mod.root)) |raw_s| {
            const s = unwrapExport(&mod.hir, raw_s);
            if (s == hir_mod.none_node_id) continue;
            switch (mod.hir.kindOf(s)) {
                .fn_decl => {
                    const fp = hir_mod.fnDeclOf(&mod.hir, s);
                    const fname = identText(&mod.hir, &mod.sint, fp.name) orelse continue;
                    const params = hir_mod.fnParams(&mod.hir, s);
                    if (params.len == 0 or hints.contains(fname)) continue;
                    const sl = try allocator.alloc(ParamHint, params.len);
                    @memset(sl, .{});
                    for (params, 0..) |pid, pi| {
                        const pp = hir_mod.parameterOf(&mod.hir, pid);
                        if (pp.flags.is_rest or pp.type_annotation != hir_mod.none_node_id or pp.default_value != hir_mod.none_node_id) continue;
                        const pname = identText(&mod.hir, &mod.sint, pp.name) orelse continue;
                        try scanParamBodyUsage(allocator, &mod.hir, &mod.sint, fp.body, pname, &sl[pi]);
                    }
                    try hints.put(fname, sl);
                },
                .let_decl, .const_decl, .var_decl => {
                    const vp = hir_mod.varDeclOf(&mod.hir, s);
                    const vname = identText(&mod.hir, &mod.sint, vp.name) orelse continue;
                    const eh = inferExprHint(&mod.hir, &mod.sint, vp.init, &var_hints);
                    if (eh.ty != null or eh.arr_elem_ty != null or eh.arr_elem_source_fn != null) {
                        try var_hints.put(vname, eh);
                    }
                },
                else => {},
            }
        }
    }

    // 2. Fixed-point call-site propagation (handles transitive wrappers like `atau(u, v, w)` -> `au(u, w)`).
    var iter: usize = 0;
    while (iter < 4) : (iter += 1) {
        var any_changed = false;
        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == hir_mod.none_node_id or mod.hir.kindOf(mod.root) != .block_stmt) continue;
            for (hir_mod.blockStmts(&mod.hir, mod.root)) |raw_s| {
                const s = unwrapExport(&mod.hir, raw_s);
                if (s == hir_mod.none_node_id) continue;
                if (mod.hir.kindOf(s) == .fn_decl) {
                    const fp = hir_mod.fnDeclOf(&mod.hir, s);
                    const fname = identText(&mod.hir, &mod.sint, fp.name) orelse continue;
                    const params = hir_mod.fnParams(&mod.hir, s);
                    var pnames: std.ArrayListUnmanaged([]const u8) = .empty;
                    defer pnames.deinit(allocator);
                    for (params) |pid| {
                        try pnames.append(allocator, identText(&mod.hir, &mod.sint, hir_mod.parameterOf(&mod.hir, pid).name) orelse "");
                    }
                    if (try propagateCallHints(allocator, &mod.hir, &mod.sint, fp.body, fname, pnames.items, &var_hints, hints)) {
                        any_changed = true;
                    }
                } else {
                    if (try propagateCallHints(allocator, &mod.hir, &mod.sint, s, null, &.{}, &var_hints, hints)) {
                        any_changed = true;
                    }
                }
            }
        }
        if (!any_changed) break;
    }
}

fn collectFloatCallArgMasks(
    hir: *const Hir,
    sint: *const StringInterner,
    id: NodeId,
    masks: *std.StringHashMap(u64),
) anyerror!void {
    if (id == hir_mod.none_node_id) return;
    switch (hir.kindOf(id)) {
        .export_decl => try collectFloatCallArgMasks(hir, sint, hir_mod.exportOf(hir, id).decl, masks),
        .block_stmt => {
            for (hir_mod.blockStmts(hir, id)) |s| try collectFloatCallArgMasks(hir, sint, s, masks);
        },
        .fn_decl, .fn_expr, .arrow_fn => {
            const fp = hir_mod.fnDeclOf(hir, id);
            for (hir_mod.fnParams(hir, id)) |pid| {
                try collectFloatCallArgMasks(hir, sint, hir_mod.parameterOf(hir, pid).default_value, masks);
            }
            try collectFloatCallArgMasks(hir, sint, fp.body, masks);
        },
        .class_decl => {
            for (hir_mod.classMembers(hir, id)) |m| {
                const mk = hir.kindOf(m);
                if (mk == .fn_decl or mk == .fn_expr) {
                    try collectFloatCallArgMasks(hir, sint, m, masks);
                } else if (mk == .object_property) {
                    try collectFloatCallArgMasks(hir, sint, hir_mod.objectPropertyOf(hir, m).value, masks);
                }
            }
        },
        .let_decl, .const_decl, .var_decl => try collectFloatCallArgMasks(hir, sint, hir_mod.varDeclOf(hir, id).init, masks),
        .return_stmt => try collectFloatCallArgMasks(hir, sint, hir_mod.returnOf(hir, id).value, masks),
        .if_stmt => {
            const ip = hir_mod.ifOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, ip.cond, masks);
            try collectFloatCallArgMasks(hir, sint, ip.then_branch, masks);
            try collectFloatCallArgMasks(hir, sint, ip.else_branch, masks);
        },
        .for_stmt => {
            const fp = hir_mod.forStmtOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, fp.init, masks);
            try collectFloatCallArgMasks(hir, sint, fp.cond, masks);
            try collectFloatCallArgMasks(hir, sint, fp.update, masks);
            try collectFloatCallArgMasks(hir, sint, fp.body, masks);
        },
        .while_stmt, .do_while_stmt => {
            const wp = hir_mod.whileOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, wp.cond, masks);
            try collectFloatCallArgMasks(hir, sint, wp.body, masks);
        },
        .for_of_stmt, .for_in_stmt => {
            const fp = hir_mod.forInOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, fp.source, masks);
            try collectFloatCallArgMasks(hir, sint, fp.body, masks);
        },
        .try_stmt => {
            const tp = hir_mod.tryOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, tp.block, masks);
            try collectFloatCallArgMasks(hir, sint, tp.catch_block, masks);
            try collectFloatCallArgMasks(hir, sint, tp.finally_block, masks);
        },
        .switch_stmt => {
            const sp = hir_mod.switchOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, sp.discriminant, masks);
            for (hir.childSlice(sp.cases_start, sp.cases_len)) |cid| {
                const cp = hir_mod.switchCaseOf(hir, cid);
                try collectFloatCallArgMasks(hir, sint, cp.value, masks);
                for (hir.childSlice(cp.stmts_start, cp.stmts_len)) |st| try collectFloatCallArgMasks(hir, sint, st, masks);
            }
        },
        .call_expr, .new_expr => {
            const cp = hir_mod.callOf(hir, id);
            const args = hir_mod.callArgs(hir, id);
            if (identText(hir, sint, cp.callee)) |fname| {
                var mask: u64 = masks.get(fname) orelse 0;
                for (args, 0..) |a, ai| {
                    if (ai < 64 and subtreeHasFloat(hir, sint, a)) {
                        mask |= (@as(u64, 1) << @intCast(ai));
                    }
                }
                if (mask != 0) try masks.put(fname, mask);
            }
            try collectFloatCallArgMasks(hir, sint, cp.callee, masks);
            for (args) |a| try collectFloatCallArgMasks(hir, sint, a, masks);
        },
        .binary_op => {
            const bp = hir_mod.binopOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, bp.lhs, masks);
            try collectFloatCallArgMasks(hir, sint, bp.rhs, masks);
        },
        .logical_op => {
            const lp = hir_mod.logicalOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, lp.lhs, masks);
            try collectFloatCallArgMasks(hir, sint, lp.rhs, masks);
        },
        .unary_op => try collectFloatCallArgMasks(hir, sint, hir_mod.unaryOf(hir, id).operand, masks),
        .assignment => {
            const ap = hir_mod.assignmentOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, ap.target, masks);
            try collectFloatCallArgMasks(hir, sint, ap.value, masks);
        },
        .conditional => {
            const cp = hir_mod.conditionalOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, cp.cond, masks);
            try collectFloatCallArgMasks(hir, sint, cp.then_branch, masks);
            try collectFloatCallArgMasks(hir, sint, cp.else_branch, masks);
        },
        .member_access => try collectFloatCallArgMasks(hir, sint, hir_mod.memberOf(hir, id).object, masks),
        .element_access => {
            const ep = hir_mod.elementOf(hir, id);
            try collectFloatCallArgMasks(hir, sint, ep.object, masks);
            try collectFloatCallArgMasks(hir, sint, ep.index, masks);
        },
        .array_literal => {
            const al = hir_mod.arrayLiteralOf(hir, id);
            for (hir.childSlice(al.elements_start, al.elements_len)) |e| try collectFloatCallArgMasks(hir, sint, e, masks);
        },
        .object_literal => {
            const ol = hir_mod.objectLiteralOf(hir, id);
            for (hir.childSlice(ol.props_start, ol.props_len)) |p| {
                if (hir.kindOf(p) == .object_property) try collectFloatCallArgMasks(hir, sint, hir_mod.objectPropertyOf(hir, p).value, masks);
            }
        },
        .template_literal => {
            for (hir_mod.templateLiteralExprs(hir, id)) |p| try collectFloatCallArgMasks(hir, sint, p, masks);
        },
        else => {},
    }
}

pub fn typeFromHir(hir: *const Hir, sint: *const StringInterner, tid: NodeId, sema: *const sema_mod.ProgramSema) ir.ValType {
    if (tid == hir_mod.none_node_id) return .nanbox_t;
    if (hir.kindOf(tid) == .array_type or hir.kindOf(tid) == .tuple_type) return .js_array_t;
    const name = typeRefName(hir, sint, tid) orelse return .nanbox_t;
    if (std.mem.eql(u8, name, "i32") or std.mem.eql(u8, name, "u32")) return .i32_t;
    if (std.mem.eql(u8, name, "i64") or std.mem.eql(u8, name, "u64") or std.mem.eql(u8, name, "number")) return .i64_t;
    if (std.mem.eql(u8, name, "f64") or std.mem.eql(u8, name, "f32")) return .f64_t;
    if (std.mem.eql(u8, name, "boolean")) return .bool_t;
    if (std.mem.eql(u8, name, "string")) return .js_string_t;
    if (std.mem.eql(u8, name, "void")) return .void_t;
    if (sema.class_to_shape.contains(name)) return .aot_obj_t;
    return if (TypedKind.fromName(name) != null) .js_array_t else .nanbox_t;
}

pub fn subtreeHasFloat(hir: *const Hir, sint: *const StringInterner, id: NodeId) bool {
    if (id == hir_mod.none_node_id) return false;
    return switch (hir.kindOf(id)) {
        .literal_number => blk: {
            const fv = hir_mod.literalNumberOf(hir, id);
            break :blk !std.math.isFinite(fv) or @abs(fv) >= 9007199254740992.0 or (@floor(fv) != fv) or std.math.signbit(fv);
        },
        .identifier => blk: {
            const name = sint.get(hir_mod.identifierOf(hir, id).name);
            break :blk std.mem.eql(u8, name, "NaN") or std.mem.eql(u8, name, "Infinity") or std.mem.eql(u8, name, "parseFloat");
        },
        .as_expr, .satisfies_expr, .type_assertion, .non_null_expr => subtreeHasFloat(hir, sint, hir_mod.asExpressionOf(hir, id).expr),
        .block_stmt => blk: {
            for (hir_mod.blockStmts(hir, id)) |s| {
                if (subtreeHasFloat(hir, sint, s)) break :blk true;
            }
            break :blk false;
        },
        .let_decl, .const_decl, .var_decl => subtreeHasFloat(hir, sint, hir_mod.varDeclOf(hir, id).init),
        .return_stmt => subtreeHasFloat(hir, sint, hir_mod.returnOf(hir, id).value),
        .if_stmt => blk: {
            const ip = hir_mod.ifOf(hir, id);
            break :blk subtreeHasFloat(hir, sint, ip.cond) or subtreeHasFloat(hir, sint, ip.then_branch) or subtreeHasFloat(hir, sint, ip.else_branch);
        },
        .for_stmt => blk: {
            const fp = hir_mod.forStmtOf(hir, id);
            break :blk subtreeHasFloat(hir, sint, fp.init) or subtreeHasFloat(hir, sint, fp.cond) or subtreeHasFloat(hir, sint, fp.update) or subtreeHasFloat(hir, sint, fp.body);
        },
        .while_stmt, .do_while_stmt => blk: {
            const wp = hir_mod.whileOf(hir, id);
            break :blk subtreeHasFloat(hir, sint, wp.cond) or subtreeHasFloat(hir, sint, wp.body);
        },
        .for_of_stmt, .for_in_stmt => blk: {
            const fp = hir_mod.forInOf(hir, id);
            break :blk subtreeHasFloat(hir, sint, fp.source) or subtreeHasFloat(hir, sint, fp.body);
        },
        .try_stmt => blk: {
            const tp = hir_mod.tryOf(hir, id);
            break :blk subtreeHasFloat(hir, sint, tp.block) or subtreeHasFloat(hir, sint, tp.catch_block) or subtreeHasFloat(hir, sint, tp.finally_block);
        },
        .switch_stmt => blk: {
            const sp = hir_mod.switchOf(hir, id);
            if (subtreeHasFloat(hir, sint, sp.discriminant)) break :blk true;
            for (hir.childSlice(sp.cases_start, sp.cases_len)) |cid| {
                const cp = hir_mod.switchCaseOf(hir, cid);
                if (subtreeHasFloat(hir, sint, cp.value)) break :blk true;
                for (hir.childSlice(cp.stmts_start, cp.stmts_len)) |st| {
                    if (subtreeHasFloat(hir, sint, st)) break :blk true;
                }
            }
            break :blk false;
        },
        .unary_op => subtreeHasFloat(hir, sint, hir_mod.unaryOf(hir, id).operand),
        .conditional => blk: {
            const cp = hir_mod.conditionalOf(hir, id);
            break :blk subtreeHasFloat(hir, sint, cp.cond) or subtreeHasFloat(hir, sint, cp.then_branch) or subtreeHasFloat(hir, sint, cp.else_branch);
        },
        .logical_op => blk: {
            const lp = hir_mod.logicalOf(hir, id);
            break :blk subtreeHasFloat(hir, sint, lp.lhs) or subtreeHasFloat(hir, sint, lp.rhs);
        },
        .binary_op => blk: {
            const bp = hir_mod.binopOf(hir, id);
            // Bitwise truncation `(x) | 0` produces an integer, so don't force float return on `(a / b) | 0`!
            if (bp.op == .bit_or or bp.op == .bit_and or bp.op == .bit_xor or bp.op == .shl or bp.op == .shr or bp.op == .shr_unsigned) {
                break :blk false;
            }
            if (bp.op == .div) break :blk true;
            break :blk subtreeHasFloat(hir, sint, bp.lhs) or subtreeHasFloat(hir, sint, bp.rhs);
        },
        .assignment => blk: {
            const ap = hir_mod.assignmentOf(hir, id);
            break :blk (ap.op == .div) or subtreeHasFloat(hir, sint, ap.value);
        },
        .member_access => blk: {
            const mp = hir_mod.memberOf(hir, id);
            if (identText(hir, sint, mp.object)) |oname| {
                const m = sint.get(mp.name);
                if (std.mem.eql(u8, oname, "Math")) {
                    if (std.mem.eql(u8, m, "PI") or std.mem.eql(u8, m, "E") or std.mem.eql(u8, m, "SQRT2") or
                        std.mem.eql(u8, m, "SQRT1_2") or std.mem.eql(u8, m, "LN2") or std.mem.eql(u8, m, "LN10") or
                        std.mem.eql(u8, m, "LOG2E") or std.mem.eql(u8, m, "LOG10E") or
                        std.mem.eql(u8, m, "sqrt") or std.mem.eql(u8, m, "sin") or std.mem.eql(u8, m, "cos") or
                        std.mem.eql(u8, m, "tan") or std.mem.eql(u8, m, "exp") or std.mem.eql(u8, m, "log") or
                        std.mem.eql(u8, m, "log2") or std.mem.eql(u8, m, "log10") or std.mem.eql(u8, m, "pow") or
                        std.mem.eql(u8, m, "hypot") or std.mem.eql(u8, m, "round") or std.mem.eql(u8, m, "floor") or
                        std.mem.eql(u8, m, "ceil") or std.mem.eql(u8, m, "trunc") or std.mem.eql(u8, m, "random") or
                        std.mem.eql(u8, m, "atan2") or std.mem.eql(u8, m, "asin") or std.mem.eql(u8, m, "acos") or
                        std.mem.eql(u8, m, "atan") or std.mem.eql(u8, m, "sinh") or std.mem.eql(u8, m, "cosh") or
                        std.mem.eql(u8, m, "tanh") or std.mem.eql(u8, m, "acosh") or std.mem.eql(u8, m, "asinh") or
                        std.mem.eql(u8, m, "atanh") or std.mem.eql(u8, m, "expm1") or std.mem.eql(u8, m, "log1p") or
                        std.mem.eql(u8, m, "fround") or std.mem.eql(u8, m, "cbrt"))
                    {
                        break :blk true;
                    }
                } else if (std.mem.eql(u8, oname, "Number")) {
                    if (std.mem.eql(u8, m, "NaN") or std.mem.eql(u8, m, "POSITIVE_INFINITY") or
                        std.mem.eql(u8, m, "NEGATIVE_INFINITY") or std.mem.eql(u8, m, "EPSILON") or
                        std.mem.eql(u8, m, "MAX_VALUE") or std.mem.eql(u8, m, "MIN_VALUE") or
                        std.mem.eql(u8, m, "parseFloat"))
                    {
                        break :blk true;
                    }
                }
            }
            break :blk subtreeHasFloat(hir, sint, mp.object);
        },
        .call_expr => blk: {
            const cp = hir_mod.callOf(hir, id);
            for (hir_mod.callArgs(hir, id)) |a| {
                if (subtreeHasFloat(hir, sint, a)) break :blk true;
            }
            break :blk subtreeHasFloat(hir, sint, cp.callee);
        },
        else => false,
    };
}

fn inferFnReturnType(hir: *const Hir, sint: *const StringInterner, fn_id: NodeId, sema: *const sema_mod.ProgramSema) ir.ValType {
    const fp = hir_mod.fnDeclOf(hir, fn_id);
    if (fp.return_type != hir_mod.none_node_id) {
        const decl = typeFromHir(hir, sint, fp.return_type, sema);
        // TypeScript `number` covers both i64 and IEEE-754 f64; promote to f64 if body uses floats!
        if (decl == .i64_t and subtreeHasFloat(hir, sint, fp.body)) return .f64_t;
        return decl;
    }
    if (fp.flags.is_constructor) return .void_t;
    for (hir_mod.fnParams(hir, fn_id)) |pid| {
        if (typeFromHir(hir, sint, hir_mod.parameterOf(hir, pid).type_annotation, sema) == .f64_t) return .f64_t;
    }
    if (subtreeHasFloat(hir, sint, fp.body)) return .f64_t;
    return .i64_t;
}

fn fieldKindToValType(kind: aot_rt.compiled_shape.FieldKind) ir.ValType {
    return switch (kind) {
        .i32_val => .i32_t,
        .i64_val => .i64_t,
        .f64_val => .f64_t,
        .bool_val => .bool_t,
        .js_string => .js_string_t,
        .js_array => .js_array_t,
        .aot_obj => .aot_obj_t,
        .nanbox => .nanbox_t,
    };
}

fn inferFnReturnShape(hir: *const Hir, sint: *const StringInterner, fn_id: NodeId, sema: *const sema_mod.ProgramSema) ?sema_mod.ShapeId {
    const fp = hir_mod.fnDeclOf(hir, fn_id);
    if (typeRefName(hir, sint, fp.return_type)) |tn| {
        if (sema.class_to_shape.get(tn)) |sid| return sid;
    }
    return null;
}

test "LowerContext lowers dual-tier TS classes, try/catch, strings, floats, arrays, Math.*, switch, ternary, and verifies SSA IR (#1083, #1084)" {
    const testing = std.testing;
    const src =
        \\class Box { val = 10; }
        \\function compute(x: number): number {
        \\  const b = new Box();
        \\  const arr = [1, 2, 3];
        \\  const m = Math.sqrt(x * 1.5);
        \\  const o = { a: 4, b: 5 };
        \\  const t = x > 0 ? arr[0] : o.a;
        \\  try {
        \\    return b.val + t + m;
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

test "LowerContext lowers template literals, for..of, **, Math.*, string/array methods, defaults, and closure callbacks" {
    const testing = std.testing;
    const src =
        \\function apply(cb: any, x: number): number {
        \\  return cb(x);
        \\}
        \\function addDef(a: number, b: number = 10): number {
        \\  return a + b;
        \\}
        \\function demo(arr: number[]): number {
        \\  let total = 0;
        \\  for (const v of arr) {
        \\    total += v;
        \\  }
        \\  const msg = `total=${total}`;
        \\  const ok = msg.startsWith("total") && msg.includes("=");
        \\  const code = msg.charCodeAt(0);
        \\  const sub = msg.slice(0, 5);
        \\  const eq = sub === "total";
        \\  const p = 2 ** 3 + Math.hypot(3, 4) + Math.round(2.5) + Math.sign(-9);
        \\  const doubled = apply((n: number) => n * 2, addDef(5));
        \\  console.log(msg, total, eq, ok);
        \\  return code + doubled + (p | 0);
        \\}
        \\const a = [1, 2, 3, 4];
        \\const popped = a.pop();
        \\console.log(demo(a), popped);
    ;
    var graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "rich.ts", src);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(testing.allocator, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(testing.allocator);
    defer pool.deinit();

    var mod_ir = try LowerContext.lowerGraph(testing.allocator, &graph, &sema, &pool);
    defer mod_ir.deinit();
    try mod_ir.verify();
    try testing.expect(mod_ir.functions.items.len >= 5);
}

test "LowerContext takes path.sep, path.delimiter and os.EOL from the target" {
    const testing = std.testing;
    const src =
        \\import path from "node:path";
        \\import os from "node:os";
        \\console.log(path.sep, path.delimiter, os.EOL);
    ;
    for (std.enums.values(TargetTriple)) |target| {
        var graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "separators.ts", src);
        defer graph.deinit();
        var sema = try sema_mod.ProgramSema.analyze(testing.allocator, &graph);
        defer sema.deinit();
        var pool = cp_mod.ConstPool.init(testing.allocator);
        defer pool.deinit();
        var mod_ir = try LowerContext.lowerGraphForTarget(testing.allocator, &graph, &sema, &pool, target);
        defer mod_ir.deinit();

        const posix = [_][]const u8{ "/", ":", "\n" };
        const windows = [_][]const u8{ "\\", ";", "\r\n" };
        const is_windows = target == .x86_64_windows or target == .aarch64_windows;
        for (if (is_windows) windows else posix) |text| try testing.expect(mod_ir.string_index.contains(text));
        for (if (is_windows) posix else windows) |text| try testing.expect(!mod_ir.string_index.contains(text));
    }
}
