//! Whole-program analysis of where a JavaScript number may have a fraction.
//!
//! The AOT compiler passes `number` as i64 unless it knows better, because integer code is faster.
//! This finds the `number` parameters and returns a fraction can reach, so only those become f64.
//! It is flow-insensitive and tracks variables by name per top-level function: a name that may hold
//! a fraction anywhere counts everywhere in that function. Facts are only ever added, so repeating
//! until nothing changes terminates.

const std = @import("std");
const hir_mod = @import("hir");
const mg = @import("module_graph.zig");
const sema_mod = @import("sema.zig");
const lower = @import("lower.zig");
const StaticTypes = @import("static_types.zig").StaticTypes;

const Hir = hir_mod.Hir;
const NodeId = hir_mod.NodeId;
const none = hir_mod.none_node_id;
const NameSet = std.StringHashMap(void);

pub const FloatFlow = struct {
    allocator: std.mem.Allocator,
    sema: *const sema_mod.ProgramSema,
    types: *StaticTypes,
    /// Parameter masks of functions called by name, and of member functions by member name.
    arg_masks: std.StringHashMap(u64),
    member_masks: std.StringHashMap(u64),
    /// Fields read as f64, and functions, methods and getters whose result may have a fraction.
    names: NameSet,
    /// Module-level variables, and those of them that may hold a fraction.
    module_vars: NameSet,
    float_vars: NameSet,
    float_returns: std.AutoHashMap(FnKey, void),
    /// Functions that may return a fraction, even if they may also return something else.
    fraction_returns: std.AutoHashMap(FnKey, void),
    /// Variable declarations whose variable may hold a fraction at some point.
    float_decls: std.AutoHashMap(FnKey, void),
    /// Parameters that are assigned a fraction at some point.
    float_params: std.AutoHashMap(FnKey, void),
    /// Functions without a known result type that return something read from an object or a call,
    /// which may be a pointer.
    opaque_returns: std.AutoHashMap(FnKey, void),
    /// Names of parameters and variables that hold something other than a function written there,
    /// and names used as values rather than called.
    variables: NameSet,
    value_names: NameSet,
    /// Whether a fraction may be an element of a `number[]`. Arrays carry no element kind, and one
    /// function can receive several, so all number arrays of a program are stored alike.
    float_arrays: bool = false,
    /// Whether a fraction may go through a call whose target is not known, as argument or result.
    float_callbacks: bool = false,
    /// Whether such a call passes one as argument.
    float_callback_args: bool = false,
    /// Whether a function type mentions a type that is not modeled, such as a type parameter.
    /// Values then go from arrays to callbacks as plain bits, so both need the same number format.
    opaque_callbacks: bool = false,
    units: std.ArrayListUnmanaged(Unit) = .empty,
    changed: bool = false,

    const FnKey = struct { module: mg.ModuleId, node: NodeId };
    const Role = enum { module, function, method, constructor, setter };
    const Unit = struct {
        mod: *const mg.LoadedModule,
        node: NodeId,
        name: ?[]const u8,
        role: Role,
        locals: NameSet,
    };

    pub fn analyze(allocator: std.mem.Allocator, graph: *const mg.ModuleGraph, sema: *const sema_mod.ProgramSema, types: *StaticTypes) !FloatFlow {
        var self: FloatFlow = .{
            .allocator = allocator,
            .sema = sema,
            .types = types,
            .arg_masks = std.StringHashMap(u64).init(allocator),
            .member_masks = std.StringHashMap(u64).init(allocator),
            .names = NameSet.init(allocator),
            .module_vars = NameSet.init(allocator),
            .float_vars = NameSet.init(allocator),
            .float_returns = std.AutoHashMap(FnKey, void).init(allocator),
            .fraction_returns = std.AutoHashMap(FnKey, void).init(allocator),
            .float_decls = std.AutoHashMap(FnKey, void).init(allocator),
            .float_params = std.AutoHashMap(FnKey, void).init(allocator),
            .opaque_returns = std.AutoHashMap(FnKey, void).init(allocator),
            .variables = NameSet.init(allocator),
            .value_names = NameSet.init(allocator),
        };
        errdefer self.deinit();
        for (sema.shapes.items) |*shape| {
            for (shape.fields.items) |field| {
                if (field.kind == .f64_val) try self.names.put(field.name, {});
            }
        }
        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == none or mod.hir.kindOf(mod.root) != .block_stmt) continue;
            try self.collectUnits(mod);
            try self.collectDeclaredFields(mod);
            try self.nameNumberArrays(mod);
        }
        self.changed = true;
        while (self.changed) {
            self.changed = false;
            const had_float_arrays = self.float_arrays;
            for (self.units.items) |*u| try self.visitUnit(u);
            if (self.float_callbacks and self.opaque_callbacks) self.raise(&self.float_arrays);
            if (self.float_arrays and !had_float_arrays) {
                for (graph.init_order.items) |mod_id| {
                    const mod = &graph.modules.items[mod_id];
                    if (mod.kind == .json or mod.root == none or mod.hir.kindOf(mod.root) != .block_stmt) continue;
                    try self.nameNumberArrays(mod);
                }
            }
        }
        if (self.float_arrays) self.float_callbacks = true;
        return self;
    }

    pub fn deinit(self: *FloatFlow) void {
        for (self.units.items) |*u| u.locals.deinit();
        self.units.deinit(self.allocator);
        self.arg_masks.deinit();
        self.member_masks.deinit();
        self.names.deinit();
        self.module_vars.deinit();
        self.float_vars.deinit();
        self.float_returns.deinit();
        self.fraction_returns.deinit();
        self.float_decls.deinit();
        self.float_params.deinit();
        self.opaque_returns.deinit();
        self.variables.deinit();
        self.value_names.deinit();
    }

    /// Whether `fn_node` may return a pointer without anything saying so.
    pub fn returnsOpaque(self: *const FloatFlow, mod: *const mg.LoadedModule, fn_node: NodeId) bool {
        return self.opaque_returns.contains(.{ .module = mod.id, .node = fn_node });
    }

    pub fn returnsFloat(self: *const FloatFlow, mod: *const mg.LoadedModule, fn_node: NodeId) bool {
        return self.float_returns.contains(.{ .module = mod.id, .node = fn_node });
    }

    pub fn mayReturnFraction(self: *const FloatFlow, mod: *const mg.LoadedModule, fn_node: NodeId) bool {
        return self.fraction_returns.contains(.{ .module = mod.id, .node = fn_node });
    }

    /// Whether the variable `decl` declares may hold a fraction, now or after an assignment.
    pub fn mayHoldFraction(self: *const FloatFlow, mod: *const mg.LoadedModule, decl: NodeId) bool {
        return self.float_decls.contains(.{ .module = mod.id, .node = decl });
    }

    /// Bits of the `number` parameters of `fn_node` that need f64. Untyped parameters are left out:
    /// they may also receive strings or objects.
    pub fn paramMask(self: *const FloatFlow, mod: *const mg.LoadedModule, fn_node: NodeId, name: []const u8, is_member: bool) !u64 {
        const masks = if (is_member) &self.member_masks else &self.arg_masks;
        return (masks.get(name) orelse 0) & try lower.numberParamMask(self.types, mod, fn_node);
    }

    // ---- program structure ----

    /// Whether reading an element of something of this type gives an f64.
    fn holdsFloats(self: *const FloatFlow, mod: *const mg.LoadedModule, annotation: NodeId) !bool {
        const t = (try self.types.fromNode(mod, annotation)).present();
        if (t == .typed) return t.typed.isFloat();
        if (!self.float_arrays) return false;
        if (t == .map) return for (t.map) |part| {
            if (part == .number or part.present().holdsNumbers()) break true;
        } else false;
        return t.holdsNumbers();
    }

    /// Whether `id` is a `new Map<K, V>()` that holds f64.
    fn isNumberMap(self: *const FloatFlow, u: *const Unit, id: NodeId) !bool {
        const hir = &u.mod.hir;
        if (!self.float_arrays or id == none or hir.kindOf(id) != .new_expr) return false;
        for (hir_mod.callTypeArgs(hir, id)) |arg| {
            const t = try self.types.fromNode(u.mod, arg);
            if (t == .number or t.holdsNumbers()) return true;
        }
        return false;
    }

    /// Reading an array that holds f64 gives an f64: note the members and results that are one.
    fn nameNumberArrays(self: *FloatFlow, mod: *const mg.LoadedModule) !void {
        const hir = &mod.hir;
        var id: NodeId = 1;
        while (id < hir.nodeCount()) : (id += 1) {
            var name_node: NodeId = none;
            var annotation: NodeId = none;
            switch (hir.kindOf(id)) {
                .interface_member => {
                    const p = hir_mod.interfaceMemberOf(hir, id);
                    if (try self.holdsFloats(mod, p.type_node)) try self.add(&self.names, mod.sint.get(p.name));
                    continue;
                },
                .object_property => {
                    const p = hir_mod.objectPropertyOf(hir, id);
                    name_node = p.key;
                    annotation = if (isFn(hir, p.value)) hir_mod.fnDeclOf(hir, p.value).return_type else p.type_annotation;
                },
                .fn_decl, .fn_expr => {
                    const p = hir_mod.fnDeclOf(hir, id);
                    name_node = p.name;
                    annotation = p.return_type;
                },
                .parameter => {
                    const p = hir_mod.parameterOf(hir, id);
                    if (!p.flags.is_parameter_property) continue;
                    name_node = p.name;
                    annotation = p.type_annotation;
                },
                else => continue,
            }
            if (annotation == none or !try self.holdsFloats(mod, annotation)) continue;
            if (lower.identText(hir, &mod.sint, name_node)) |name| try self.add(&self.names, name);
        }
    }

    /// `number` members of object types are read as f64, like `number` class fields.
    fn collectDeclaredFields(self: *FloatFlow, mod: *const mg.LoadedModule) !void {
        const hir = &mod.hir;
        var id: NodeId = 1;
        while (id < hir.nodeCount()) : (id += 1) {
            if (hir.kindOf(id) == .fn_type) {
                const p = hir_mod.fnTypeOf(hir, id);
                if (hir.kindOf(p.return_type) == .type_ref and try self.types.fromNode(mod, p.return_type) == .unknown) self.opaque_callbacks = true;
                for (hir.childSlice(p.params_start, p.params_len)) |pid| {
                    if (hir.kindOf(pid) != .parameter) continue;
                    const annotation = hir_mod.parameterOf(hir, pid).type_annotation;
                    if (annotation == none or hir.kindOf(annotation) != .type_ref) continue;
                    if (try self.types.fromNode(mod, annotation) == .unknown) self.opaque_callbacks = true;
                }
            }
            if (hir.kindOf(id) != .interface_member) continue;
            const p = hir_mod.interfaceMemberOf(hir, id);
            const name = mod.sint.get(p.name);
            // Every string and array has a `length`.
            if (std.mem.eql(u8, name, "length") or std.mem.eql(u8, name, "size")) continue;
            if (lower.isNumberTypeAnnotation(hir, &mod.sint, p.type_node)) try self.names.put(name, {});
        }
    }

    fn addUnit(self: *FloatFlow, mod: *const mg.LoadedModule, node: NodeId, name: ?[]const u8, role: Role) !void {
        try self.units.append(self.allocator, .{ .mod = mod, .node = node, .name = name, .role = role, .locals = NameSet.init(self.allocator) });
    }

    fn collectUnits(self: *FloatFlow, mod: *const mg.LoadedModule) !void {
        const hir = &mod.hir;
        for (hir_mod.blockStmts(hir, mod.root)) |raw| {
            const s = lower.unwrapExport(hir, raw);
            if (s == none) continue;
            switch (hir.kindOf(s)) {
                .fn_decl => try self.addUnit(mod, s, lower.identText(hir, &mod.sint, hir_mod.fnDeclOf(hir, s).name), .function),
                .class_decl => for (hir_mod.classMembers(hir, s)) |member| {
                    var node = member;
                    var name_node: NodeId = none;
                    if (hir.kindOf(member) == .object_property) {
                        const op = hir_mod.objectPropertyOf(hir, member);
                        if (!op.is_method) {
                            try self.addUnit(mod, op.value, null, .module);
                            continue;
                        }
                        node = op.value;
                        name_node = op.key;
                    }
                    if (!isFn(hir, node)) continue;
                    const fp = hir_mod.fnDeclOf(hir, node);
                    if (name_node == none) name_node = fp.name;
                    const name = lower.identText(hir, &mod.sint, name_node);
                    const is_ctor = fp.flags.is_constructor or (name != null and std.mem.eql(u8, name.?, "constructor"));
                    try self.addUnit(mod, node, name, if (is_ctor) .constructor else if (fp.flags.is_setter) .setter else .method);
                },
                .let_decl, .const_decl, .var_decl => {
                    const vp = hir_mod.varDeclOf(hir, s);
                    const name = lower.identText(hir, &mod.sint, vp.name);
                    if (name) |n| try self.module_vars.put(n, {});
                    if (vp.init != none and isFn(hir, vp.init)) {
                        try self.addUnit(mod, vp.init, name, .function);
                    } else try self.addUnit(mod, s, null, .module);
                },
                else => try self.addUnit(mod, s, null, .module),
            }
        }
    }

    fn visitUnit(self: *FloatFlow, u: *Unit) !void {
        switch (u.role) {
            .module => try self.walk(u, u.node),
            .function => {
                try self.visitFn(u, u.node, u.name, &self.arg_masks, false);
                if (u.name) |name| if (self.value_names.contains(name)) try self.noteCallback(u, u.node, name);
            },
            .method => try self.visitFn(u, u.node, u.name, &self.member_masks, false),
            .constructor, .setter => try self.visitFn(u, u.node, null, null, true),
        }
    }

    /// `node` is used as a value, so a call with an unknown target may run it.
    fn noteCallback(self: *FloatFlow, u: *const Unit, node: NodeId, name: []const u8) !void {
        if (self.fraction_returns.contains(.{ .module = u.mod.id, .node = node })) self.raise(&self.float_callbacks);
        if (self.float_callback_args) try self.addMask(&self.arg_masks, name, std.math.maxInt(u64));
    }

    /// A function that is not the initializer of a variable. Those in expressions share a name.
    fn visitNestedFn(self: *FloatFlow, u: *Unit, node: NodeId) !void {
        const hir = &u.mod.hir;
        const own_name = lower.identText(hir, &u.mod.sint, hir_mod.fnDeclOf(hir, node).name);
        const name = if (hir.kindOf(node) == .fn_decl) own_name orelse return else lower.anonymous_function;
        try self.visitFn(u, node, name, &self.arg_masks, false);
        if (hir.kindOf(node) != .fn_decl or self.value_names.contains(name)) try self.noteCallback(u, node, name);
    }

    /// Whether what `callee` calls is only known when the program runs.
    fn isUnknownCallee(self: *const FloatFlow, u: *const Unit, callee: NodeId) bool {
        const hir = &u.mod.hir;
        if (callee == none) return false;
        return switch (hir.kindOf(callee)) {
            .identifier => self.variables.contains(lower.identText(hir, &u.mod.sint, callee) orelse return false),
            .call_expr, .conditional, .element_access, .arrow_fn, .fn_expr => true,
            .as_expr, .satisfies_expr, .type_assertion, .non_null_expr => self.isUnknownCallee(u, hir_mod.asExpressionOf(hir, callee).expr),
            else => false,
        };
    }

    fn visitFn(self: *FloatFlow, u: *Unit, node: NodeId, name: ?[]const u8, masks: ?*std.StringHashMap(u64), all_float: bool) !void {
        const hir = &u.mod.hir;
        const fp = hir_mod.fnDeclOf(hir, node);
        const params = hir_mod.fnParams(hir, node);
        const numbers = try lower.numberParamMask(self.types, u.mod, node);
        for (params, 0..) |pid, i| {
            const pp = hir_mod.parameterOf(hir, pid);
            try self.walk(u, pp.default_value);
            if (masks) |m| {
                if (name) |n| {
                    if (i < 64 and self.mayBeFraction(u, pp.default_value)) try self.addMask(m, n, @as(u64, 1) << @intCast(i));
                }
            }
            const mask = if (masks) |m| (if (name) |n| m.get(n) orelse 0 else 0) else 0;
            if (pp.flags.is_rest and i < 64 and mask >> @intCast(i) != 0) self.raise(&self.float_arrays);
            const is_float_array = try self.holdsFloats(u.mod, pp.type_annotation);
            const pname = lower.identText(hir, &u.mod.sint, pp.name) orelse {
                try self.bind(u, pp.name, is_float_array);
                continue;
            };
            try self.add(&self.variables, pname);
            if (is_float_array) try self.add(&u.locals, pname);
            const declared = try self.types.fromNode(u.mod, pp.type_annotation);
            const is_number = i < 64 and ((numbers >> @intCast(i)) & 1 != 0 or (declared == .maybe and declared.maybe.* == .number));
            const is_float = lower.typeFromHir(hir, &u.mod.sint, pp.type_annotation, self.sema) == .f64_t or
                (is_number and (all_float or (mask >> @intCast(i)) & 1 != 0));
            if (is_float) try self.add(&u.locals, pname);
        }
        try self.walk(u, fp.body);
        for (params, 0..) |pid, i| {
            const pname = lower.identText(hir, &u.mod.sint, hir_mod.parameterOf(hir, pid).name) orelse continue;
            if (i < 64 and (numbers >> @intCast(i)) & 1 != 0 and u.locals.contains(pname)) try self.float_params.put(.{ .module = u.mod.id, .node = pid }, {});
        }
        if (fp.body == none or fp.flags.is_async or fp.flags.is_generator or fp.flags.is_constructor or fp.flags.is_setter) return;
        const annotated = fp.return_type != none;
        if (annotated and !lower.isNumberTypeAnnotation(hir, &u.mod.sint, fp.return_type)) return;
        var returns: Returns = .{};
        if (hir.kindOf(fp.body) == .block_stmt) self.scanReturns(u, fp.body, &returns) else self.noteReturn(u, fp.body, &returns);
        if (returns.fraction) {
            try self.fraction_returns.put(.{ .module = u.mod.id, .node = node }, {});
            // The type may depend on variables around the function, so its name counts without one.
            if (name) |n| if (node != u.node and !std.mem.eql(u8, n, lower.anonymous_function)) try self.add(&self.names, n);
        }
        if (returns.is_opaque) try self.opaque_returns.put(.{ .module = u.mod.id, .node = node }, {});
        if (returns.fraction and (annotated or returns.numeric or try self.types.resultOf(u.mod, node, null, 0) == .number)) {
            const entry = try self.float_returns.getOrPut(.{ .module = u.mod.id, .node = node });
            if (!entry.found_existing) self.changed = true;
            if (name) |n| if (!std.mem.eql(u8, n, lower.anonymous_function)) try self.add(&self.names, n);
        }
    }

    const Returns = struct { fraction: bool = false, numeric: bool = true, is_opaque: bool = false };

    fn noteReturn(self: *const FloatFlow, u: *const Unit, value: NodeId, out: *Returns) void {
        if (self.mayBeFraction(u, value)) out.fraction = true;
        if (!self.isNumeric(u, value)) out.numeric = false;
        if (value != none) switch (u.mod.hir.kindOf(value)) {
            .member_access, .element_access, .call_expr, .conditional, .logical_op, .await_expr => out.is_opaque = true,
            else => {},
        };
    }

    fn scanReturns(self: *const FloatFlow, u: *const Unit, id: NodeId, out: *Returns) void {
        const hir = &u.mod.hir;
        if (id == none) return;
        switch (hir.kindOf(id)) {
            .return_stmt => self.noteReturn(u, hir_mod.returnOf(hir, id).value, out),
            .block_stmt => for (hir_mod.blockStmts(hir, id)) |s| self.scanReturns(u, s, out),
            .if_stmt => {
                const p = hir_mod.ifOf(hir, id);
                self.scanReturns(u, p.then_branch, out);
                self.scanReturns(u, p.else_branch, out);
            },
            .for_stmt => self.scanReturns(u, hir_mod.forStmtOf(hir, id).body, out),
            .while_stmt, .do_while_stmt => self.scanReturns(u, hir_mod.whileOf(hir, id).body, out),
            .for_of_stmt, .for_in_stmt => self.scanReturns(u, hir_mod.forInOf(hir, id).body, out),
            .labeled_stmt => self.scanReturns(u, hir_mod.labeledStmtOf(hir, id).body, out),
            .try_stmt => {
                const p = hir_mod.tryOf(hir, id);
                self.scanReturns(u, p.block, out);
                self.scanReturns(u, p.catch_block, out);
                self.scanReturns(u, p.finally_block, out);
            },
            .switch_stmt => {
                const p = hir_mod.switchOf(hir, id);
                for (hir.childSlice(p.cases_start, p.cases_len)) |cid| {
                    const cp = hir_mod.switchCaseOf(hir, cid);
                    for (hir.childSlice(cp.stmts_start, cp.stmts_len)) |s| self.scanReturns(u, s, out);
                }
            },
            else => {},
        }
    }

    // ---- facts ----

    fn raise(self: *FloatFlow, flag: *bool) void {
        if (flag.*) return;
        flag.* = true;
        self.changed = true;
    }

    fn add(self: *FloatFlow, set: *NameSet, name: []const u8) !void {
        const entry = try set.getOrPut(name);
        if (!entry.found_existing) self.changed = true;
    }

    fn addMask(self: *FloatFlow, masks: *std.StringHashMap(u64), name: []const u8, bits: u64) !void {
        if (bits == 0) return;
        const entry = try masks.getOrPutValue(name, 0);
        if (entry.value_ptr.* | bits == entry.value_ptr.*) return;
        entry.value_ptr.* |= bits;
        self.changed = true;
    }

    fn bind(self: *FloatFlow, u: *Unit, target: NodeId, is_float: bool) !void {
        const hir = &u.mod.hir;
        if (target == none) return;
        switch (hir.kindOf(target)) {
            .let_decl, .const_decl, .var_decl => try self.bind(u, hir_mod.varDeclOf(hir, target).name, is_float),
            .array_pattern, .object_pattern => for (hir_mod.patternElements(hir, target)) |e| {
                if (e == none or hir.kindOf(e) != .parameter) continue;
                const pp = hir_mod.parameterOf(hir, e);
                const own = if (lower.identText(hir, &u.mod.sint, pp.name)) |n| self.names.contains(n) else false;
                const key = if (lower.identText(hir, &u.mod.sint, pp.default_value)) |n| self.names.contains(n) else false;
                try self.bind(u, pp.name, is_float or own or key or self.mayBeFraction(u, pp.default_value));
            },
            else => {
                const name = lower.identText(hir, &u.mod.sint, target) orelse return;
                try self.add(&self.variables, name);
                if (!is_float) return;
                try self.add(&u.locals, name);
                if (self.module_vars.contains(name)) try self.add(&self.float_vars, name);
            },
        }
    }

    fn walkAll(self: *FloatFlow, u: *Unit, ids: []const NodeId) anyerror!void {
        for (ids) |id| try self.walk(u, id);
    }

    fn walk(self: *FloatFlow, u: *Unit, id: NodeId) anyerror!void {
        const hir = &u.mod.hir;
        const sint = &u.mod.sint;
        if (id == none) return;
        switch (hir.kindOf(id)) {
            .export_decl => try self.walk(u, hir_mod.exportOf(hir, id).decl),
            .block_stmt => try self.walkAll(u, hir_mod.blockStmts(hir, id)),
            .fn_decl, .fn_expr, .arrow_fn => try self.visitNestedFn(u, id),
            .identifier => if (lower.identText(hir, sint, id)) |name| try self.add(&self.value_names, name),
            .let_decl, .const_decl, .var_decl => {
                const vp = hir_mod.varDeclOf(hir, id);
                if (vp.init != none and isFn(hir, vp.init)) {
                    const name = lower.identText(hir, sint, vp.name) orelse return;
                    try self.visitFn(u, vp.init, name, &self.arg_masks, false);
                    if (self.value_names.contains(name)) try self.noteCallback(u, vp.init, name);
                    return;
                }
                try self.walk(u, vp.init);
                try self.bind(u, vp.name, self.mayBeFraction(u, vp.init) or try self.holdsFloats(u.mod, vp.type_annotation) or try self.isNumberMap(u, vp.init));
                // A later assignment can be what adds the fraction; that starts another round.
                const name = lower.identText(hir, sint, vp.name) orelse return;
                if (u.locals.contains(name) or self.float_vars.contains(name)) try self.float_decls.put(.{ .module = u.mod.id, .node = id }, {});
            },
            .return_stmt => try self.walk(u, hir_mod.returnOf(hir, id).value),
            .throw_stmt => try self.walk(u, hir_mod.throwOf(hir, id).value),
            .labeled_stmt => try self.walk(u, hir_mod.labeledStmtOf(hir, id).body),
            .if_stmt => {
                const p = hir_mod.ifOf(hir, id);
                try self.walkAll(u, &.{ p.cond, p.then_branch, p.else_branch });
            },
            .for_stmt => {
                const p = hir_mod.forStmtOf(hir, id);
                try self.walkAll(u, &.{ p.init, p.cond, p.update, p.body });
            },
            .while_stmt, .do_while_stmt => {
                const p = hir_mod.whileOf(hir, id);
                try self.walkAll(u, &.{ p.cond, p.body });
            },
            .for_of_stmt, .for_in_stmt => {
                const p = hir_mod.forInOf(hir, id);
                try self.walk(u, p.source);
                if (hir.kindOf(id) == .for_of_stmt) try self.bind(u, p.target, self.mayBeFraction(u, p.source));
                try self.walk(u, p.body);
            },
            .try_stmt => {
                const p = hir_mod.tryOf(hir, id);
                try self.walkAll(u, &.{ p.block, p.catch_block, p.finally_block });
            },
            .switch_stmt => {
                const p = hir_mod.switchOf(hir, id);
                try self.walk(u, p.discriminant);
                for (hir.childSlice(p.cases_start, p.cases_len)) |cid| {
                    const cp = hir_mod.switchCaseOf(hir, cid);
                    try self.walk(u, cp.value);
                    try self.walkAll(u, hir.childSlice(cp.stmts_start, cp.stmts_len));
                }
            },
            .call_expr, .new_expr => {
                const callee = hir_mod.callOf(hir, id).callee;
                const args = hir_mod.callArgs(hir, id);
                var mask: u64 = 0;
                var any = false;
                for (args, 0..) |a, i| {
                    if (isFn(hir, a) or !self.mayBeFraction(u, a)) continue;
                    any = true;
                    // A spread argument can land in any later parameter.
                    if (i < 64) mask |= if (hir.kindOf(a) == .spread) @as(u64, std.math.maxInt(u64)) << @intCast(i) else @as(u64, 1) << @intCast(i);
                }
                if (lower.identText(hir, sint, callee)) |name| {
                    try self.addMask(&self.arg_masks, name, mask);
                } else if (callee != none and hir.kindOf(callee) == .member_access) {
                    const mp = hir_mod.memberOf(hir, callee);
                    const name = sint.get(mp.name);
                    try self.addMask(&self.member_masks, name, mask);
                    if (any and array_writers.has(name)) {
                        self.raise(&self.float_arrays);
                        try self.bind(u, mp.object, true);
                    }
                    any = any or self.mayBeFraction(u, mp.object);
                }
                if (mask != 0 and self.isUnknownCallee(u, callee)) {
                    self.raise(&self.float_callbacks);
                    self.raise(&self.float_callback_args);
                }
                const is_inline = callee != none and hir.kindOf(callee) == .member_access and lower.runsCallbackInline(sint.get(hir_mod.memberOf(hir, callee).name));
                if (is_inline and mapping_methods.has(sint.get(hir_mod.memberOf(hir, callee).name))) {
                    for (args) |a| if (self.givesFraction(u, a)) self.raise(&self.float_arrays);
                }
                if (callee != none and hir.kindOf(callee) != .identifier) try self.walk(u, callee);
                for (args) |a| {
                    // So does a function passed by name; `reduce` gives it two such values.
                    if (any) {
                        if (lower.identText(hir, sint, a)) |cb| try self.addMask(&self.arg_masks, cb, 0b11);
                    }
                    // An inline callback receives what it is called on (`xs.map((x) => ...)`).
                    if (any and isFn(hir, a)) {
                        for (hir_mod.fnParams(hir, a)) |pid| try self.bind(u, hir_mod.parameterOf(hir, pid).name, true);
                    }
                    if (is_inline and isFn(hir, a)) try self.visitFn(u, a, null, &self.arg_masks, false) else try self.walk(u, a);
                }
            },
            .assignment => {
                const p = hir_mod.assignmentOf(hir, id);
                try self.walkAll(u, &.{ p.target, p.value });
                if (hir.kindOf(p.target) == .identifier) {
                    try self.bind(u, p.target, p.op == .div or self.mayBeFraction(u, p.value));
                } else if (hir.kindOf(p.target) == .element_access) {
                    // Storing a fraction makes the whole array a source of fractions.
                    const is_float = p.op == .div or self.mayBeFraction(u, p.value);
                    try self.bind(u, hir_mod.elementOf(hir, p.target).object, is_float);
                    if (is_float) self.raise(&self.float_arrays);
                } else if (hir.kindOf(p.target) == .member_access and (p.op == .div or self.mayBeFraction(u, p.value))) {
                    try self.add(&self.names, sint.get(hir_mod.memberOf(hir, p.target).name));
                }
            },
            .binary_op => {
                const p = hir_mod.binopOf(hir, id);
                try self.walkAll(u, &.{ p.lhs, p.rhs });
            },
            .logical_op => {
                const p = hir_mod.logicalOf(hir, id);
                try self.walkAll(u, &.{ p.lhs, p.rhs });
            },
            .unary_op => try self.walk(u, hir_mod.unaryOf(hir, id).operand),
            .update_op => try self.walk(u, updateOperand(hir, id)),
            .conditional => {
                const p = hir_mod.conditionalOf(hir, id);
                try self.walkAll(u, &.{ p.cond, p.then_branch, p.else_branch });
            },
            .member_access => try self.walk(u, hir_mod.memberOf(hir, id).object),
            .element_access => {
                const p = hir_mod.elementOf(hir, id);
                try self.walkAll(u, &.{ p.object, p.index });
            },
            .array_literal => {
                const p = hir_mod.arrayLiteralOf(hir, id);
                for (hir.childSlice(p.elements_start, p.elements_len)) |e| {
                    try self.walk(u, e);
                    if (e != none and hir.kindOf(e) != .object_literal and !isFn(hir, e) and self.mayBeFraction(u, e)) self.raise(&self.float_arrays);
                }
            },
            .object_literal => {
                const p = hir_mod.objectLiteralOf(hir, id);
                for (hir.childSlice(p.props_start, p.props_len)) |prop| {
                    if (hir.kindOf(prop) != .object_property) {
                        try self.walk(u, prop);
                        continue;
                    }
                    const op = hir_mod.objectPropertyOf(hir, prop);
                    try self.walk(u, op.value);
                    if (!op.is_method and self.mayBeFraction(u, op.value)) {
                        if (lower.identText(hir, sint, op.key)) |name| try self.add(&self.names, name);
                    }
                }
            },
            .template_literal => try self.walkAll(u, hir_mod.templateLiteralExprs(hir, id)),
            .as_expr, .satisfies_expr, .type_assertion, .non_null_expr => try self.walk(u, hir_mod.asExpressionOf(hir, id).expr),
            .await_expr => try self.walk(u, hir_mod.awaitExprOf(hir, id).expr),
            .yield_expr => try self.walk(u, hir_mod.yieldExprOf(hir, id).expr),
            .spread => try self.walk(u, hir_mod.spreadOf(hir, id).expression),
            else => {},
        }
    }

    /// Methods that store their arguments in the array they are called on.
    const array_writers = std.StaticStringMap(void).initComptime(.{ .{"push"}, .{"unshift"}, .{"fill"}, .{"splice"}, .{"with"} });
    /// Methods that make an array of what a callback returns.
    const mapping_methods = std.StaticStringMap(void).initComptime(.{ .{"map"}, .{"flatMap"}, .{"from"} });

    // ---- expressions ----

    /// Whether the function `id` stands for may return a fraction (or NaN).
    fn givesFraction(self: *const FloatFlow, u: *const Unit, id: NodeId) bool {
        const hir = &u.mod.hir;
        if (isFn(hir, id)) return self.mayBeFraction(u, id);
        if (id != none and hir.kindOf(id) == .member_access) {
            return std.mem.eql(u8, lower.identText(hir, &u.mod.sint, hir_mod.memberOf(hir, id).object) orelse "", "Math");
        }
        const name = lower.identText(hir, &u.mod.sint, id) orelse return false;
        if (self.names.contains(name)) return true;
        return !self.variables.contains(name) and (std.mem.eql(u8, name, "Number") or std.mem.eql(u8, name, "parseFloat") or std.mem.eql(u8, name, "parseInt"));
    }

    /// Whether `id` may evaluate to a number with a fraction, or to a container holding one.
    fn mayBeFraction(self: *const FloatFlow, u: *const Unit, id: NodeId) bool {
        const hir = &u.mod.hir;
        const sint = &u.mod.sint;
        if (id == none) return false;
        return switch (hir.kindOf(id)) {
            .identifier => blk: {
                const name = lower.identText(hir, sint, id) orelse break :blk false;
                break :blk u.locals.contains(name) or self.float_vars.contains(name) or lower.subtreeHasFloat(hir, sint, id);
            },
            .as_expr, .satisfies_expr, .type_assertion, .non_null_expr => self.mayBeFraction(u, hir_mod.asExpressionOf(hir, id).expr),
            .await_expr => self.mayBeFraction(u, hir_mod.awaitExprOf(hir, id).expr),
            .spread => self.mayBeFraction(u, hir_mod.spreadOf(hir, id).expression),
            .unary_op => blk: {
                const p = hir_mod.unaryOf(hir, id);
                break :blk switch (p.op) {
                    .neg => self.mayBeFraction(u, p.operand),
                    // `+s` parses a string.
                    .plus => hir.kindOf(p.operand) != .literal_number or self.mayBeFraction(u, p.operand),
                    else => false,
                };
            },
            .update_op => self.mayBeFraction(u, updateOperand(hir, id)),
            .conditional => blk: {
                const p = hir_mod.conditionalOf(hir, id);
                break :blk self.mayBeFraction(u, p.then_branch) or self.mayBeFraction(u, p.else_branch);
            },
            .logical_op => blk: {
                const p = hir_mod.logicalOf(hir, id);
                break :blk self.mayBeFraction(u, p.lhs) or self.mayBeFraction(u, p.rhs);
            },
            .binary_op => blk: {
                const p = hir_mod.binopOf(hir, id);
                break :blk switch (p.op) {
                    .div, .pow => true,
                    .add, .sub, .mul, .mod => self.mayBeFraction(u, p.lhs) or self.mayBeFraction(u, p.rhs),
                    .comma => self.mayBeFraction(u, p.rhs),
                    else => false,
                };
            },
            .assignment => blk: {
                const p = hir_mod.assignmentOf(hir, id);
                break :blk p.op == .div or self.mayBeFraction(u, p.target) or self.mayBeFraction(u, p.value);
            },
            .array_literal => blk: {
                const p = hir_mod.arrayLiteralOf(hir, id);
                break :blk self.anyFraction(u, hir.childSlice(p.elements_start, p.elements_len));
            },
            .object_literal => blk: {
                const p = hir_mod.objectLiteralOf(hir, id);
                for (hir.childSlice(p.props_start, p.props_len)) |prop| {
                    const v = if (hir.kindOf(prop) == .object_property) hir_mod.objectPropertyOf(hir, prop).value else prop;
                    if (self.mayBeFraction(u, v)) break :blk true;
                }
                break :blk false;
            },
            .element_access => self.mayBeFraction(u, hir_mod.elementOf(hir, id).object),
            .member_access => blk: {
                const p = hir_mod.memberOf(hir, id);
                const name = sint.get(p.name);
                if (std.mem.eql(u8, name, "length") or std.mem.eql(u8, name, "size")) break :blk self.names.contains(name);
                if (self.names.contains(name)) break :blk true;
                if (p.object != none and hir.kindOf(p.object) == .identifier and lower.subtreeHasFloat(hir, sint, id)) break :blk true;
                break :blk self.mayBeFraction(u, p.object);
            },
            .arrow_fn, .fn_expr => blk: {
                var returns: Returns = .{};
                const body = hir_mod.fnDeclOf(hir, id).body;
                if (body == none) break :blk false;
                if (hir.kindOf(body) != .block_stmt) break :blk self.mayBeFraction(u, body);
                self.scanReturns(u, body, &returns);
                break :blk returns.fraction;
            },
            .new_expr => blk: {
                const callee = lower.identText(hir, sint, hir_mod.callOf(hir, id).callee) orelse break :blk false;
                // Class instances are tracked through their fields; built-in containers through their contents.
                if (self.sema.class_to_shape.contains(callee)) break :blk false;
                break :blk std.mem.eql(u8, callee, "Float64Array") or std.mem.eql(u8, callee, "Float32Array") or
                    self.anyFraction(u, hir_mod.callArgs(hir, id));
            },
            .call_expr => blk: {
                const callee = hir_mod.callOf(hir, id).callee;
                if (lower.identText(hir, sint, callee)) |name| {
                    if (self.names.contains(name) or std.mem.eql(u8, name, "Number") or std.mem.eql(u8, name, "parseFloat")) break :blk true;
                } else if (callee != none and hir.kindOf(callee) == .member_access) {
                    const name = sint.get(hir_mod.memberOf(hir, callee).name);
                    if (std.mem.startsWith(u8, name, "getFloat") or std.mem.startsWith(u8, name, "readFloat") or
                        std.mem.startsWith(u8, name, "readDouble") or std.mem.eql(u8, name, "now")) break :blk true;
                }
                for (hir_mod.callArgs(hir, id)) |a| {
                    // The result may come from a function passed by name (`xs.map(half)`).
                    if (!isFn(hir, a) and self.givesFraction(u, a)) break :blk true;
                }
                if (self.float_callbacks and self.isUnknownCallee(u, callee)) break :blk true;
                break :blk self.mayBeFraction(u, callee) or self.anyFraction(u, hir_mod.callArgs(hir, id));
            },
            .literal_number => lower.subtreeHasFloat(hir, sint, id),
            else => false,
        };
    }

    fn anyFraction(self: *const FloatFlow, u: *const Unit, ids: []const NodeId) bool {
        for (ids) |id| if (self.mayBeFraction(u, id)) return true;
        return false;
    }

    /// Whether `id` is certainly a number. Used where no annotation says so.
    fn isNumeric(self: *const FloatFlow, u: *const Unit, id: NodeId) bool {
        const hir = &u.mod.hir;
        const sint = &u.mod.sint;
        if (id == none) return false;
        return switch (hir.kindOf(id)) {
            .literal_number => true,
            .unary_op => switch (hir_mod.unaryOf(hir, id).op) {
                .neg, .plus, .bit_not => true,
                else => false,
            },
            .binary_op => blk: {
                const p = hir_mod.binopOf(hir, id);
                break :blk switch (p.op) {
                    .sub, .mul, .div, .mod, .pow, .bit_and, .bit_or, .bit_xor, .shl, .shr, .shr_unsigned => true,
                    .add => self.isNumeric(u, p.lhs) and self.isNumeric(u, p.rhs),
                    else => false,
                };
            },
            .conditional => blk: {
                const p = hir_mod.conditionalOf(hir, id);
                break :blk self.isNumeric(u, p.then_branch) and self.isNumeric(u, p.else_branch);
            },
            .member_access => blk: {
                const name = sint.get(hir_mod.memberOf(hir, id).name);
                var found = false;
                for (self.sema.shapes.items) |*shape| {
                    const kind = shape.findFieldKind(name) orelse continue;
                    if (kind != .f64_val) break :blk false;
                    found = true;
                }
                break :blk found;
            },
            .identifier => self.isNumberParam(u, id),
            else => false,
        };
    }

    /// Whether `id` names a `number` parameter of the function being analyzed.
    fn isNumberParam(self: *const FloatFlow, u: *const Unit, id: NodeId) bool {
        _ = self;
        const hir = &u.mod.hir;
        const sint = &u.mod.sint;
        if (u.role == .module) return false;
        const name = lower.identText(hir, sint, id) orelse return false;
        for (hir_mod.fnParams(hir, u.node)) |pid| {
            const pp = hir_mod.parameterOf(hir, pid);
            const pname = lower.identText(hir, sint, pp.name) orelse continue;
            if (std.mem.eql(u8, name, pname)) return lower.isNumberTypeAnnotation(hir, sint, pp.type_annotation);
        }
        return false;
    }

    fn updateOperand(hir: *const Hir, id: NodeId) NodeId {
        return hir.update_payloads.items[hir.payloads.items[id]].operand;
    }

    fn isFn(hir: *const Hir, id: NodeId) bool {
        if (id == none) return false;
        return switch (hir.kindOf(id)) {
            .fn_decl, .fn_expr, .arrow_fn => true,
            else => false,
        };
    }
};

test "FloatFlow widens only the number parameters and results a fraction can reach" {
    const testing = std.testing;
    const src =
        \\function fib(n: number): number { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
        \\function at(xs: number[], i: number): number { return xs[i]; }
        \\function same(n: number): number { return n; }
        \\function through(n: number): number { return same(n); }
        \\function mixed(a: number, b: number): number { return a; }
        \\function text(n: number, s: string): string { return s + n; }
        \\const ratio = 1.5;
        \\console.log(fib(20), at([1, 2], 1), through(ratio), mixed(1, ratio), text(ratio, "a"));
    ;
    var graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "flow.ts", src);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(testing.allocator, &graph);
    defer sema.deinit();
    var types = try StaticTypes.init(testing.allocator, &graph, &sema);
    defer types.deinit();
    var flow = try FloatFlow.analyze(testing.allocator, &graph, &sema, &types);
    defer flow.deinit();

    const Case = struct { name: []const u8, params: u64, returns: bool };
    const cases = [_]Case{
        .{ .name = "fib", .params = 0, .returns = false },
        .{ .name = "at", .params = 0, .returns = false },
        .{ .name = "same", .params = 0b1, .returns = true },
        .{ .name = "through", .params = 0b1, .returns = true },
        .{ .name = "mixed", .params = 0b10, .returns = false },
        .{ .name = "text", .params = 0b1, .returns = false },
    };
    const mod = &graph.modules.items[graph.init_order.items[0]];
    var seen: usize = 0;
    for (hir_mod.blockStmts(&mod.hir, mod.root)) |s| {
        if (mod.hir.kindOf(s) != .fn_decl) continue;
        const name = lower.identText(&mod.hir, &mod.sint, hir_mod.fnDeclOf(&mod.hir, s).name).?;
        for (cases) |case| {
            if (!std.mem.eql(u8, case.name, name)) continue;
            seen += 1;
            try testing.expectEqual(case.params, flow.paramMask(mod, s, name, false));
            try testing.expectEqual(case.returns, flow.returnsFloat(mod, s));
        }
    }
    try testing.expectEqual(cases.len, seen);
    // No fraction gets into an array or through a callback, so those keep using integers.
    try testing.expect(!flow.float_arrays and !flow.float_callbacks);
}
