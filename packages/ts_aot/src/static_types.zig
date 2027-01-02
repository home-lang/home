//! Best-effort static types of expressions, for lowering decisions that need more than one value.
//!
//! The AOT compiler has to know, before it lowers a call or an element read, whether the result is
//! a string, an array, a class instance or a plain object: an unannotated function needs a return
//! representation before its callers are lowered, and an array of objects is a packed array of
//! pointers. Answers come from annotations and from the shape of the source. `unknown` is always a
//! correct answer, so anything this file does not model stays `unknown`.

const std = @import("std");
const hir_mod = @import("hir");
const TypedKind = @import("aot_rt").compiled_array.TypedKind;
const mg = @import("module_graph.zig");
const sema_mod = @import("sema.zig");
const HttpParams = @import("http_params.zig").HttpParams;
const lower = @import("lower.zig");

const Hir = hir_mod.Hir;
const NodeId = hir_mod.NodeId;
const none = hir_mod.none_node_id;
const Error = std.mem.Allocator.Error;

pub const Names = std.StringHashMap(Type);

pub const Field = struct { name: []const u8, type: Type };

pub const TypeNode = struct { mod: *const mg.LoadedModule, node: NodeId };

pub const Type = union(enum) {
    unknown,
    /// The result of a function that is still being inferred. Never returned to callers of this file.
    pending,
    number,
    string,
    boolean,
    /// The elements of an array type whose element type is written down but not modeled here, such
    /// as `T[]`. Only occurs inside `array`; everything else sees `unknown`.
    opaque_element,
    /// `undefined`, `null` or `void`.
    nothing,
    /// This type, or `undefined` or `null`.
    maybe: *const Type,
    class: sema_mod.ShapeId,
    array: *const Type,
    /// A typed array such as `Uint8Array`.
    typed: TypedKind,
    /// An object type written in the source: an object type node or an interface declaration.
    declared: TypeNode,
    /// The fields of an object literal.
    literal: []const Field,
    /// A function, by its result.
    function: *const Type,
    /// An element of an array whose elements do not all have the same representation, such as
    /// `(string | number)[]`. Such arrays hold boxed values.
    mixed,
    /// An array with a type for every element, which do not all have the same representation.
    tuple: []const Type,
    /// A `Map`, by its key and its value.
    map: *const [2]Type,

    pub fn eql(a: Type, b: Type) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .class => |sid| sid == b.class,
            .typed => |kind| kind == b.typed,
            .array => |elem| elem.eql(b.array.*),
            .maybe => |inner| inner.eql(b.maybe.*),
            .function => |result| result.eql(b.function.*),
            .map => |types| types[0].eql(b.map[0]) and types[1].eql(b.map[1]),
            .tuple => |types| types.len == b.tuple.len and for (types, b.tuple) |x, y| {
                if (!x.eql(y)) break false;
            } else true,
            .declared => |d| d.mod == b.declared.mod and d.node == b.declared.node,
            .literal => |fields| blk: {
                if (fields.len != b.literal.len) break :blk false;
                for (fields, b.literal) |x, y| {
                    if (!std.mem.eql(u8, x.name, y.name) or !x.type.eql(y.type)) break :blk false;
                }
                break :blk true;
            },
            else => true,
        };
    }

    /// The type without `undefined` and `null`. Reading a member needs a value that is neither.
    pub fn present(self: Type) Type {
        return if (self == .maybe) self.maybe.* else self;
    }

    /// The element type of an array, or `unknown`.
    pub fn element(self: Type) Type {
        const t = self.present();
        if (t == .typed) return .number;
        if (t == .tuple) return .mixed;
        return if (t == .array and t.array.* != .opaque_element) t.array.* else .unknown;
    }

    /// The type of the element at `index`, or `unknown`.
    pub fn at(self: Type, index: usize) Type {
        const t = self.present();
        if (t != .tuple) return t.element();
        return if (index < t.tuple.len) t.tuple[index] else .nothing;
    }

    /// Whether this is an array that holds boxed values.
    pub fn holdsMixed(self: Type) bool {
        return self.element() == .mixed;
    }

    /// What tells apart the representations of values. `null` for a type that is not known.
    const Category = enum { empty, number, string, boolean, object, array, function, map, mixed };

    fn category(self: Type) ?Category {
        return switch (self) {
            .nothing => .empty,
            .number => .number,
            .string => .string,
            .boolean => .boolean,
            .class, .declared, .literal => .object,
            .array, .typed, .tuple => .array,
            .function => .function,
            .map => .map,
            .mixed => .mixed,
            .maybe => |inner| switch (inner.category() orelse return null) {
                .number, .boolean => .mixed,
                else => |c| c,
            },
            .unknown, .pending, .opaque_element => null,
        };
    }

    /// Whether an array with elements of both types has to hold them boxed. `null` and `undefined`
    /// are boxed anyway, so they go with pointers.
    fn mixesWith(a: Type, b: Type) bool {
        const x = a.category() orelse return false;
        const y = b.category() orelse return false;
        if (x == .mixed or y == .mixed) return true;
        if (x == y) return x == .empty;
        const other = if (x == .empty) y else if (y == .empty) x else return true;
        return other == .number or other == .boolean;
    }

    /// Whether this is an array of numbers, or of arrays that end in numbers.
    pub fn holdsNumbers(self: Type) bool {
        var t = self;
        if (t != .array) return false;
        while (t == .array) t = t.array.*;
        return t == .number;
    }
};

/// The names visible at an expression.
pub const Scope = struct {
    mod: *const mg.LoadedModule,
    names: *const Names,
    parent: ?*const Scope = null,
    /// Class of `this`, or 0.
    this: sema_mod.ShapeId = 0,
    /// Tells which names are local even though `names` has no type for them.
    bound: ?Bound = null,

    pub const Bound = struct {
        context: *const anyopaque,
        contains: *const fn (context: *const anyopaque, name: []const u8) bool,
    };

    fn local(self: *const Scope, name: []const u8) ?Type {
        if (self.names.get(name)) |t| return t;
        if (self.bound) |b| if (b.contains(b.context, name)) return .unknown;
        return if (self.parent) |p| p.local(name) else null;
    }
};

pub const StaticTypes = struct {
    arena: std.heap.ArenaAllocator,
    sema: *const sema_mod.ProgramSema,
    /// Module-level declarations by name; `null` when several modules declare the name.
    functions: DeclMap,
    classes: DeclMap,
    variables: DeclMap,
    type_decls: DeclMap,
    /// The class of `this` in constructors, methods and accessors that are not static.
    owners: std.AutoHashMap(Key, sema_mod.ShapeId),
    results: std.AutoHashMap(Key, Type),
    variable_types: std.AutoHashMap(Key, Type),
    /// The function type written where a function literal is used, for its parameters without one:
    /// that of the parameter it is passed to, or of the variable it initializes.
    expected_types: std.AutoHashMap(Key, TypeNode),
    /// The type of every parameter of a function literal given to an array method such as `sort`.
    expected_elements: std.AutoHashMap(Key, Type),
    /// The type of an array literal, where its place needs one that holds boxed values.
    expected_arrays: std.AutoHashMap(Key, Type),
    /// Parameters that receive the `req` and `res` of an HTTP server.
    http_params: HttpParams,

    const DeclMap = std.StringHashMap(?TypeNode);
    const Key = struct { module: mg.ModuleId, node: NodeId };

    pub fn init(allocator: std.mem.Allocator, graph: *const mg.ModuleGraph, sema: *const sema_mod.ProgramSema) Error!StaticTypes {
        var self: StaticTypes = .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .sema = sema,
            .functions = DeclMap.init(allocator),
            .classes = DeclMap.init(allocator),
            .variables = DeclMap.init(allocator),
            .type_decls = DeclMap.init(allocator),
            .owners = std.AutoHashMap(Key, sema_mod.ShapeId).init(allocator),
            .results = std.AutoHashMap(Key, Type).init(allocator),
            .variable_types = std.AutoHashMap(Key, Type).init(allocator),
            .expected_types = std.AutoHashMap(Key, TypeNode).init(allocator),
            .expected_elements = std.AutoHashMap(Key, Type).init(allocator),
            .expected_arrays = std.AutoHashMap(Key, Type).init(allocator),
            .http_params = try HttpParams.collect(allocator, graph),
        };
        errdefer self.deinit();
        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == none or mod.hir.kindOf(mod.root) != .block_stmt) continue;
            const hir = &mod.hir;
            for (hir_mod.blockStmts(hir, mod.root)) |raw| {
                const s = lower.unwrapExport(hir, raw);
                if (s == none) continue;
                switch (hir.kindOf(s)) {
                    .fn_decl => try declare(&self.functions, mod, s, hir_mod.fnDeclOf(hir, s).name),
                    .class_decl => {
                        const name = hir_mod.classOf(hir, s).name;
                        try declare(&self.classes, mod, s, name);
                        const sid = sema.class_to_shape.get(lower.identText(hir, &mod.sint, name) orelse continue) orelse continue;
                        for (hir_mod.classMembers(hir, s)) |m| {
                            var node = m;
                            if (hir.kindOf(m) == .object_property) {
                                const op = hir_mod.objectPropertyOf(hir, m);
                                if (op.is_static) continue;
                                node = op.value;
                            }
                            if (!isFunction(hir, node) or hir_mod.fnDeclOf(hir, node).flags.is_static) continue;
                            try self.owners.put(.{ .module = mod.id, .node = node }, sid);
                        }
                    },
                    .interface_decl => try declare(&self.type_decls, mod, s, hir_mod.interfaceOf(hir, s).name),
                    .type_alias_decl => try declare(&self.type_decls, mod, s, hir_mod.typeAliasOf(hir, s).name),
                    .let_decl, .const_decl, .var_decl => try declare(&self.variables, mod, s, hir_mod.varDeclOf(hir, s).name),
                    else => {},
                }
            }
        }
        for (graph.init_order.items) |mod_id| {
            const mod = &graph.modules.items[mod_id];
            if (mod.kind == .json or mod.root == none or mod.hir.kindOf(mod.root) != .block_stmt) continue;
            try self.collectExpectedTypes(mod);
        }
        return self;
    }

    fn collectExpectedTypes(self: *StaticTypes, mod: *const mg.LoadedModule) Error!void {
        const hir = &mod.hir;
        var id: NodeId = 1;
        while (id < hir.nodeCount()) : (id += 1) {
            switch (hir.kindOf(id)) {
                .let_decl, .const_decl, .var_decl => {
                    const vp = hir_mod.varDeclOf(hir, id);
                    try self.expect(mod, vp.init, .{ .mod = mod, .node = vp.type_annotation });
                },
                .object_property => {
                    const op = hir_mod.objectPropertyOf(hir, id);
                    if (op.type_annotation != none and !op.is_method) try self.expect(mod, op.value, .{ .mod = mod, .node = op.type_annotation });
                },
                .fn_decl, .fn_expr, .arrow_fn => {
                    const fp = hir_mod.fnDeclOf(hir, id);
                    if (fp.return_type == none or fp.body == none) continue;
                    const result: TypeNode = .{ .mod = mod, .node = fp.return_type };
                    if (hir.kindOf(fp.body) == .block_stmt) try self.expectReturns(mod, fp.body, result, 0) else try self.expect(mod, fp.body, result);
                },
                .call_expr, .new_expr => {
                    const name = lower.identText(hir, &mod.sint, hir_mod.callOf(hir, id).callee) orelse continue;
                    const decl = (if (hir.kindOf(id) == .new_expr) self.constructorOf(name) else self.functions.get(name) orelse null) orelse continue;
                    if (isHidden(mod, id, name)) continue;
                    const params = hir_mod.fnParams(&decl.mod.hir, decl.node);
                    const args = hir_mod.callArgs(hir, id);
                    for (args[0..@min(args.len, params.len)], params[0..@min(args.len, params.len)]) |arg, pid| {
                        const pp = hir_mod.parameterOf(&decl.mod.hir, pid);
                        if (pp.flags.is_rest) break;
                        try self.expect(mod, arg, .{ .mod = decl.mod, .node = pp.type_annotation });
                    }
                },
                else => {},
            }
        }
    }

    /// Whether a parameter or variable around `id` has the name of what the module calls `name`.
    fn isHidden(mod: *const mg.LoadedModule, id: NodeId, name: []const u8) bool {
        const hir = &mod.hir;
        var node = hir.parents.items[id];
        while (node != none and node != mod.root) : (node = hir.parents.items[node]) {
            const is_function = switch (hir.kindOf(node)) {
                .fn_decl, .fn_expr, .arrow_fn => true,
                .block_stmt => false,
                else => continue,
            };
            for (if (is_function) hir_mod.fnParams(hir, node) else hir_mod.blockStmts(hir, node)) |child| {
                const declared = switch (hir.kindOf(child)) {
                    .parameter => hir_mod.parameterOf(hir, child).name,
                    .let_decl, .const_decl, .var_decl => hir_mod.varDeclOf(hir, child).name,
                    .fn_decl => hir_mod.fnDeclOf(hir, child).name,
                    else => continue,
                };
                if (std.mem.eql(u8, lower.identText(hir, &mod.sint, declared) orelse continue, name)) return true;
            }
        }
        return false;
    }

    /// `expect` for the values returned by the statement `id`.
    fn expectReturns(self: *StaticTypes, mod: *const mg.LoadedModule, id: NodeId, result: TypeNode, depth: u8) Error!void {
        const hir = &mod.hir;
        if (id == none or depth > 64) return;
        switch (hir.kindOf(id)) {
            .return_stmt => try self.expect(mod, hir_mod.returnOf(hir, id).value, result),
            .block_stmt => for (hir_mod.blockStmts(hir, id)) |s| try self.expectReturns(mod, s, result, depth + 1),
            .if_stmt => {
                const p = hir_mod.ifOf(hir, id);
                try self.expectReturns(mod, p.then_branch, result, depth + 1);
                try self.expectReturns(mod, p.else_branch, result, depth + 1);
            },
            .for_stmt => try self.expectReturns(mod, hir_mod.forStmtOf(hir, id).body, result, depth + 1),
            .while_stmt, .do_while_stmt => try self.expectReturns(mod, hir_mod.whileOf(hir, id).body, result, depth + 1),
            .for_of_stmt, .for_in_stmt => try self.expectReturns(mod, hir_mod.forInOf(hir, id).body, result, depth + 1),
            .labeled_stmt => try self.expectReturns(mod, hir_mod.labeledStmtOf(hir, id).body, result, depth + 1),
            .try_stmt => {
                const p = hir_mod.tryOf(hir, id);
                for ([_]NodeId{ p.block, p.catch_block, p.finally_block }) |b| try self.expectReturns(mod, b, result, depth + 1);
            },
            .switch_stmt => {
                const p = hir_mod.switchOf(hir, id);
                for (hir.childSlice(p.cases_start, p.cases_len)) |cid| {
                    const cp = hir_mod.switchCaseOf(hir, cid);
                    for (hir.childSlice(cp.stmts_start, cp.stmts_len)) |s| try self.expectReturns(mod, s, result, depth + 1);
                }
            },
            else => {},
        }
    }

    fn expect(self: *StaticTypes, mod: *const mg.LoadedModule, value: NodeId, annotation: TypeNode) Error!void {
        if (value == none or annotation.node == none) return;
        switch (mod.hir.kindOf(value)) {
            .array_literal, .object_literal => return self.expectLiteral(mod, value, try self.fromNode(annotation.mod, annotation.node), 0),
            else => {},
        }
        if (!isFunction(&mod.hir, value)) return;
        var t = annotation;
        var depth: u8 = 0;
        while (t.node != none and depth < 32) : (depth += 1) {
            switch (t.mod.hir.kindOf(t.node)) {
                .fn_type => return self.expected_types.put(.{ .module = mod.id, .node = value }, t),
                .type_ref => {
                    const name = t.mod.sint.get(hir_mod.typeRefOf(&t.mod.hir, t.node).name);
                    const decl = (self.type_decls.get(name) orelse return) orelse return;
                    if (decl.mod.hir.kindOf(decl.node) != .type_alias_decl) return;
                    t = .{ .mod = decl.mod, .node = hir_mod.typeAliasOf(&decl.mod.hir, decl.node).aliased };
                },
                else => return,
            }
        }
    }

    /// Tell the array literals in `value` which of them are assigned to arrays of boxed values.
    fn expectLiteral(self: *StaticTypes, mod: *const mg.LoadedModule, value: NodeId, given: Type, depth: u8) Error!void {
        const hir = &mod.hir;
        const t = given.present();
        if (value == none or t == .unknown or depth > 32) return;
        switch (hir.kindOf(value)) {
            .array_literal => {
                if (t != .array and t != .tuple) return;
                if (t.holdsMixed()) try self.expected_arrays.put(.{ .module = mod.id, .node = value }, t);
                const p = hir_mod.arrayLiteralOf(hir, value);
                for (hir.childSlice(p.elements_start, p.elements_len), 0..) |e, i| try self.expectLiteral(mod, e, t.at(i), depth + 1);
            },
            .object_literal => {
                const p = hir_mod.objectLiteralOf(hir, value);
                for (hir.childSlice(p.props_start, p.props_len)) |prop| {
                    if (hir.kindOf(prop) != .object_property) continue;
                    const op = hir_mod.objectPropertyOf(hir, prop);
                    if (op.is_computed or op.is_method) continue;
                    const name = lower.identText(hir, &mod.sint, op.key) orelse continue;
                    try self.expectLiteral(mod, op.value, try self.member(t, name), depth + 1);
                }
            },
            else => {},
        }
    }

    fn constructorOf(self: *const StaticTypes, class_name: []const u8) ?TypeNode {
        const decl = (self.classes.get(class_name) orelse return null) orelse return null;
        const hir = &decl.mod.hir;
        for (hir_mod.classMembers(hir, decl.node)) |m| {
            var node = m;
            var key: NodeId = none;
            if (hir.kindOf(m) == .object_property) {
                key = hir_mod.objectPropertyOf(hir, m).key;
                node = hir_mod.objectPropertyOf(hir, m).value;
            }
            if (!isFunction(hir, node)) continue;
            const fp = hir_mod.fnDeclOf(hir, node);
            const name = lower.identText(hir, &decl.mod.sint, if (key != none) key else fp.name) orelse "";
            if (fp.flags.is_constructor or std.mem.eql(u8, name, "constructor")) return .{ .mod = decl.mod, .node = node };
        }
        return null;
    }

    pub fn deinit(self: *StaticTypes) void {
        self.functions.deinit();
        self.classes.deinit();
        self.variables.deinit();
        self.type_decls.deinit();
        self.owners.deinit();
        self.results.deinit();
        self.variable_types.deinit();
        self.expected_types.deinit();
        self.expected_elements.deinit();
        self.expected_arrays.deinit();
        self.http_params.deinit();
        self.arena.deinit();
    }

    fn declare(map: *DeclMap, mod: *const mg.LoadedModule, node: NodeId, name_node: NodeId) Error!void {
        const name = lower.identText(&mod.hir, &mod.sint, name_node) orelse return;
        const entry = try map.getOrPut(name);
        entry.value_ptr.* = if (entry.found_existing) null else .{ .mod = mod, .node = node };
    }

    fn box(self: *StaticTypes, t: Type) Error!*const Type {
        const p = try self.arena.allocator().create(Type);
        p.* = t;
        return p;
    }

    pub fn arrayOf(self: *StaticTypes, elem: Type) Error!Type {
        return .{ .array = try self.box(elem) };
    }

    // ---- type annotations ----

    pub fn fromNode(self: *StaticTypes, mod: *const mg.LoadedModule, id: NodeId) Error!Type {
        return self.fromNodeDepth(mod, id, 0);
    }

    fn fromNodeDepth(self: *StaticTypes, mod: *const mg.LoadedModule, id: NodeId, depth: u8) Error!Type {
        // An alias can only refer to itself through an error in the program.
        if (id == none or depth > 32) return .unknown;
        const hir = &mod.hir;
        switch (hir.kindOf(id)) {
            .object_type => return .{ .declared = .{ .mod = mod, .node = id } },
            .array_type => return self.annotatedArray(mod, hir_mod.arrayTypeOf(hir, id).element, depth),
            .readonly_type => return self.fromNodeDepth(mod, hir_mod.readonlyTypeOf(hir, id).operand, depth + 1),
            .fn_type => {
                const result = try self.fromNodeDepth(mod, hir_mod.fnTypeOf(hir, id).return_type, depth + 1);
                return .{ .function = try self.box(result) };
            },
            .tuple_type => {
                const p = hir_mod.tupleTypeOf(hir, id);
                const elements = hir.childSlice(p.elements_start, p.elements_len);
                if (elements.len == 0) return .unknown;
                const types = try self.arena.allocator().alloc(Type, elements.len);
                var mixes = false;
                var same = true;
                for (types, elements, 0..) |*t, e, i| {
                    // Optional, named and rest elements are not modeled.
                    t.* = try self.fromNodeDepth(mod, e, depth + 1);
                    if (t.* == .unknown and self.isMixedUnion(mod, e, depth)) t.* = .mixed;
                    if (t.category() == null) return .unknown;
                    if (t.category().? == .mixed) mixes = true;
                    for (types[0..i]) |other| if (t.mixesWith(other)) {
                        mixes = true;
                    };
                    if (!t.eql(types[0])) same = false;
                }
                if (mixes) return .{ .tuple = types };
                return if (same) self.arrayOf(types[0]) else .unknown;
            },
            .union_type => {
                var inner: ?Type = null;
                for (hir_mod.unionTypeMembers(hir, id)) |m| {
                    const t = try self.fromNodeDepth(mod, m, depth + 1);
                    if (t == .nothing) continue;
                    if (t == .unknown or inner != null) return .unknown;
                    inner = t.present();
                }
                return if (inner) |t| .{ .maybe = try self.box(t) } else .nothing;
            },
            .type_ref => {},
            else => return .unknown,
        }
        const name = mod.sint.get(hir_mod.typeRefOf(hir, id).name);
        const primitives = std.StaticStringMap(Type).initComptime(.{
            .{ "number", .number }, .{ "f64", .number },        .{ "f32", .number },
            .{ "i64", .number },    .{ "i32", .number },        .{ "u64", .number },
            .{ "u32", .number },    .{ "string", .string },     .{ "boolean", .boolean },
            .{ "void", .nothing },  .{ "undefined", .nothing }, .{ "null", .nothing },
        });
        if (primitives.get(name)) |t| return t;
        const args = hir_mod.typeRefArgs(hir, id);
        if (args.len == 1 and (std.mem.eql(u8, name, "Array") or std.mem.eql(u8, name, "ReadonlyArray"))) {
            return self.annotatedArray(mod, args[0], depth);
        }
        if (self.sema.class_to_shape.get(name)) |sid| return .{ .class = sid };
        if (args.len == 2 and std.mem.eql(u8, name, "Map") and !self.type_decls.contains(name)) {
            return self.mapOf(try self.annotatedElement(mod, args[0], depth), try self.annotatedElement(mod, args[1], depth));
        }
        const decl = (self.type_decls.get(name) orelse return if (TypedKind.fromName(name)) |kind| .{ .typed = kind } else .unknown) orelse return .unknown;
        if (decl.mod.hir.kindOf(decl.node) == .interface_decl) return .{ .declared = decl };
        return self.fromNodeDepth(decl.mod, hir_mod.typeAliasOf(&decl.mod.hir, decl.node).aliased, depth + 1);
    }

    pub fn mapOf(self: *StaticTypes, key: Type, value: Type) Error!Type {
        const types = try self.arena.allocator().create([2]Type);
        types.* = .{ key, value };
        return .{ .map = types };
    }

    fn annotatedElement(self: *StaticTypes, mod: *const mg.LoadedModule, id: NodeId, depth: u8) Error!Type {
        return self.fromNodeDepth(mod, id, depth + 1);
    }

    /// Whether `id` is a union of types that are represented differently.
    pub fn isMixedUnion(self: *StaticTypes, mod: *const mg.LoadedModule, id: NodeId, depth: u8) bool {
        if (id == none or depth > 32) return false;
        const hir = &mod.hir;
        if (hir.kindOf(id) == .type_ref) {
            const name = mod.sint.get(hir_mod.typeRefOf(hir, id).name);
            const decl = (self.type_decls.get(name) orelse return false) orelse return false;
            if (decl.mod.hir.kindOf(decl.node) != .type_alias_decl) return false;
            return self.isMixedUnion(decl.mod, hir_mod.typeAliasOf(&decl.mod.hir, decl.node).aliased, depth + 1);
        }
        if (hir.kindOf(id) != .union_type) return false;
        const members = hir_mod.unionTypeMembers(hir, id);
        var mixes = false;
        for (members, 0..) |m, i| {
            if (self.isMixedUnion(mod, m, depth + 1)) {
                mixes = true;
                continue;
            }
            const t = self.fromNodeDepth(mod, m, depth + 1) catch return false;
            if (t.category() == null) return false;
            for (members[0..i]) |other| {
                const o = self.fromNodeDepth(mod, other, depth + 1) catch return false;
                if (t.mixesWith(o) and !(t == .nothing and o == .nothing)) mixes = true;
            }
        }
        return mixes;
    }

    fn annotatedArray(self: *StaticTypes, mod: *const mg.LoadedModule, element: NodeId, depth: u8) Error!Type {
        const t = try self.fromNodeDepth(mod, element, depth + 1);
        if (t == .unknown and self.isMixedUnion(mod, element, depth + 1)) return self.arrayOf(.mixed);
        if (t.category()) |c| if (c == .mixed) return self.arrayOf(.mixed);
        return self.arrayOf(if (t == .unknown) .opaque_element else t);
    }

    fn declaredMember(self: *StaticTypes, decl: TypeNode, name: []const u8, depth: u8) Error!Type {
        const hir = &decl.mod.hir;
        const is_interface = hir.kindOf(decl.node) == .interface_decl;
        const members = if (is_interface) hir_mod.interfaceMembers(hir, decl.node) else hir_mod.objectTypeMembers(hir, decl.node);
        for (members) |m| {
            if (hir.kindOf(m) != .interface_member) continue;
            const p = hir_mod.interfaceMemberOf(hir, m);
            if (!std.mem.eql(u8, decl.mod.sint.get(p.name), name)) continue;
            return if (p.is_optional or p.is_method) .unknown else self.fromNode(decl.mod, p.type_node);
        }
        if (!is_interface or depth > 32) return .unknown;
        for (hir_mod.interfaceExtends(hir, decl.node)) |base| {
            const t = try self.fromNode(decl.mod, base);
            const found = if (t == .declared) try self.declaredMember(t.declared, name, depth + 1) else try self.member(t, name);
            if (found != .unknown) return found;
        }
        return .unknown;
    }

    // ---- members ----

    pub fn member(self: *StaticTypes, object: Type, name: []const u8) Error!Type {
        return switch (object.present()) {
            .string, .array, .typed, .tuple => if (std.mem.eql(u8, name, "length")) .number else .unknown,
            .map => if (std.mem.eql(u8, name, "size")) .number else .unknown,
            .class => |sid| self.classMember(sid, name),
            .declared => |decl| self.declaredMember(decl, name, 0),
            .literal => |fields| literalField(fields, name) orelse .unknown,
            else => .unknown,
        };
    }

    fn literalField(fields: []const Field, name: []const u8) ?Type {
        for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f.type;
        return null;
    }

    fn shapeOf(self: *const StaticTypes, sid: sema_mod.ShapeId) ?*const sema_mod.InferredShape {
        return if (sid > 0 and sid <= self.sema.shapes.items.len) &self.sema.shapes.items[sid - 1] else null;
    }

    fn classMember(self: *StaticTypes, sid: sema_mod.ShapeId, name: []const u8) Error!Type {
        var cur: ?sema_mod.ShapeId = sid;
        var depth: u8 = 0;
        while (cur != null and depth < 32) : (depth += 1) {
            const shape = self.shapeOf(cur.?) orelse break;
            if (self.classes.get(shape.name)) |found| {
                if (found) |decl| {
                    const t = try self.ownMember(decl, sid, name);
                    if (t != .unknown) return t;
                }
            }
            cur = shape.parent_shape;
        }
        const shape = self.shapeOf(sid) orelse return .unknown;
        return switch (shape.findFieldKind(name) orelse return .unknown) {
            .f64_val => .number,
            .js_string => .string,
            .bool_val => .boolean,
            else => .unknown,
        };
    }

    fn ownMember(self: *StaticTypes, decl: TypeNode, this: sema_mod.ShapeId, name: []const u8) Error!Type {
        const hir = &decl.mod.hir;
        const sint = &decl.mod.sint;
        for (hir_mod.classMembers(hir, decl.node)) |m| {
            var node = m;
            var key: NodeId = none;
            if (hir.kindOf(m) == .object_property) {
                const op = hir_mod.objectPropertyOf(hir, m);
                key = op.key;
                node = op.value;
                const matches = std.mem.eql(u8, lower.identText(hir, sint, key) orelse "", name);
                if (matches and op.is_static) continue;
                if (matches and !op.is_method) {
                    if (op.type_annotation != none) return self.fromNode(decl.mod, op.type_annotation);
                    var names = Names.init(self.arena.allocator());
                    return settle(try self.typeOf(&.{ .mod = decl.mod, .names = &names, .this = this }, op.value));
                }
            }
            if (!isFunction(hir, node)) continue;
            const fp = hir_mod.fnDeclOf(hir, node);
            const own_name = lower.identText(hir, sint, if (key != none) key else fp.name) orelse "";
            if (fp.flags.is_constructor or std.mem.eql(u8, own_name, "constructor")) {
                for (hir_mod.fnParams(hir, node)) |pid| {
                    const pp = hir_mod.parameterOf(hir, pid);
                    if (!pp.flags.is_parameter_property or pp.type_annotation == none) continue;
                    if (std.mem.eql(u8, lower.identText(hir, sint, pp.name) orelse "", name)) return self.fromNode(decl.mod, pp.type_annotation);
                }
                continue;
            }
            if (fp.flags.is_static or fp.flags.is_setter or !std.mem.eql(u8, own_name, name)) continue;
            const result = try self.inferResult(decl.mod, node, null, this);
            return if (fp.flags.is_getter) result else .{ .function = try self.box(result) };
        }
        return .unknown;
    }

    // ---- functions ----

    /// What `node` returns, when that can be told from its annotation or its body.
    pub fn resultOf(self: *StaticTypes, mod: *const mg.LoadedModule, node: NodeId, outer: ?*const Scope, this: sema_mod.ShapeId) Error!Type {
        return settle(try self.inferResult(mod, node, outer, this));
    }

    fn inferResult(self: *StaticTypes, mod: *const mg.LoadedModule, node: NodeId, outer: ?*const Scope, receiver: sema_mod.ShapeId) Error!Type {
        const key: Key = .{ .module = mod.id, .node = node };
        const this = if (receiver != 0) receiver else self.owners.get(key) orelse 0;
        if (outer == null) {
            if (self.results.get(key)) |t| return t;
            try self.results.put(key, .pending);
        }
        const t = try self.computeResult(mod, node, outer, this, &.{});
        if (outer == null) {
            // Something that depended on a function still being inferred is worked out again later.
            if (t == .pending) _ = self.results.remove(key) else try self.results.put(key, t);
        }
        return t;
    }

    /// The type parameter `index` of `node` has without an annotation: that of its default value,
    /// which sees `this` and the parameters before it, or what the place it is used in expects.
    pub fn defaultType(self: *StaticTypes, mod: *const mg.LoadedModule, node: NodeId, index: usize) Error!Type {
        const hir = &mod.hir;
        const params = hir_mod.fnParams(hir, node);
        const value = hir_mod.parameterOf(hir, params[index]).default_value;
        if (value == none) return self.expectedParam(mod, node, index);
        var names = Names.init(self.arena.allocator());
        const this = self.owners.get(.{ .module = mod.id, .node = node }) orelse 0;
        const scope: Scope = .{ .mod = mod, .names = &names, .this = this };
        for (params[0..index], 0..) |pid, i| {
            const pp = hir_mod.parameterOf(hir, pid);
            const t: Type = if (pp.flags.is_optional or pp.flags.is_rest)
                .unknown
            else if (pp.type_annotation != none)
                try self.fromNode(mod, pp.type_annotation)
            else
                try self.defaultType(mod, node, i);
            try self.bind(&scope, &names, pp.name, t);
        }
        return self.expression(&scope, value);
    }

    /// Say that the parameters of the function literal `node` have type `t`.
    pub fn expectElements(self: *StaticTypes, mod: *const mg.LoadedModule, node: NodeId, t: Type) Error!void {
        if (t != .unknown) try self.expected_elements.put(.{ .module = mod.id, .node = node }, t);
    }

    fn expectedParam(self: *StaticTypes, mod: *const mg.LoadedModule, node: NodeId, index: usize) Error!Type {
        const key: Key = .{ .module = mod.id, .node = node };
        if (self.expected_elements.get(key)) |t| return t;
        const t = self.expected_types.get(key) orelse return .unknown;
        const p = hir_mod.fnTypeOf(&t.mod.hir, t.node);
        const params = t.mod.hir.childSlice(p.params_start, p.params_len);
        if (index >= params.len or t.mod.hir.kindOf(params[index]) != .parameter) return .unknown;
        const pp = hir_mod.parameterOf(&t.mod.hir, params[index]);
        return if (pp.flags.is_optional or pp.flags.is_rest) .unknown else self.fromNode(t.mod, pp.type_annotation);
    }

    /// `given` holds the types of the arguments, for parameters without an annotation.
    fn computeResult(self: *StaticTypes, mod: *const mg.LoadedModule, node: NodeId, outer: ?*const Scope, this: sema_mod.ShapeId, given: []const Type) Error!Type {
        const hir = &mod.hir;
        const fp = hir_mod.fnDeclOf(hir, node);
        if (fp.return_type != none) return self.fromNode(mod, fp.return_type);
        if (fp.body == none or fp.flags.is_async or fp.flags.is_generator or fp.flags.is_constructor or fp.flags.is_setter) return .unknown;

        var names = Names.init(self.arena.allocator());
        const scope: Scope = .{
            .mod = mod,
            .names = &names,
            .parent = outer,
            .this = if (hir.kindOf(node) == .arrow_fn and outer != null) outer.?.this else this,
        };
        for (hir_mod.fnParams(hir, node), 0..) |pid, i| {
            const pp = hir_mod.parameterOf(hir, pid);
            var t: Type = if (pp.type_annotation != none)
                try self.fromNode(mod, pp.type_annotation)
            else if (pp.default_value != none)
                try self.typeOf(&scope, pp.default_value)
            else if (i < given.len) given[i] else try self.expectedParam(mod, node, i);
            if (pp.flags.is_optional) t = .unknown;
            if (pp.flags.is_rest and t != .array) t = .unknown;
            try self.bind(&scope, &names, pp.name, t);
        }
        if (hir.kindOf(fp.body) != .block_stmt) return self.typeOf(&scope, fp.body);
        var result: Type = .pending;
        // A function that can reach its end also returns `undefined`.
        if (!try self.scan(&scope, &names, fp.body, &result)) return .unknown;
        return result;
    }

    /// Record the declarations in `id` and join its return values into `result`.
    /// Returns whether `id` never completes normally.
    fn scan(self: *StaticTypes, scope: *const Scope, names: *Names, id: NodeId, result: *Type) Error!bool {
        const hir = &scope.mod.hir;
        const sint = &scope.mod.sint;
        if (id == none) return false;
        switch (hir.kindOf(id)) {
            .block_stmt => {
                var ends = false;
                for (hir_mod.blockStmts(hir, id)) |s| {
                    if (try self.scan(scope, names, s, result)) ends = true;
                }
                return ends;
            },
            .return_stmt => {
                const value = hir_mod.returnOf(hir, id).value;
                result.* = try self.join(result.*, if (value == none) .nothing else try self.typeOf(scope, value));
                return true;
            },
            .throw_stmt => return true,
            .let_decl, .const_decl, .var_decl => {
                const vp = hir_mod.varDeclOf(hir, id);
                try self.bind(scope, names, vp.name, try self.variableType(scope, vp));
                return false;
            },
            .fn_decl => {
                const name = lower.identText(hir, sint, hir_mod.fnDeclOf(hir, id).name) orelse return false;
                try setName(names, name, try self.typeOf(scope, id));
                return false;
            },
            .if_stmt => {
                const p = hir_mod.ifOf(hir, id);
                const then_ends = try self.scan(scope, names, p.then_branch, result);
                const else_ends = try self.scan(scope, names, p.else_branch, result);
                return then_ends and else_ends;
            },
            .for_stmt => {
                const p = hir_mod.forStmtOf(hir, id);
                _ = try self.scan(scope, names, p.init, result);
                _ = try self.scan(scope, names, p.body, result);
                return false;
            },
            .while_stmt, .do_while_stmt => {
                _ = try self.scan(scope, names, hir_mod.whileOf(hir, id).body, result);
                return false;
            },
            .for_of_stmt, .for_in_stmt => {
                const p = hir_mod.forInOf(hir, id);
                const elem: Type = if (hir.kindOf(id) == .for_in_stmt) .string else elementOf(try self.typeOf(scope, p.source));
                const target = switch (hir.kindOf(p.target)) {
                    .let_decl, .const_decl, .var_decl => hir_mod.varDeclOf(hir, p.target).name,
                    else => p.target,
                };
                try self.bind(scope, names, target, elem);
                _ = try self.scan(scope, names, p.body, result);
                return false;
            },
            .labeled_stmt => {
                _ = try self.scan(scope, names, hir_mod.labeledStmtOf(hir, id).body, result);
                return false;
            },
            .try_stmt => {
                const p = hir_mod.tryOf(hir, id);
                try self.bind(scope, names, p.catch_param, .unknown);
                const block = try self.scan(scope, names, p.block, result);
                const caught = p.catch_block == none or try self.scan(scope, names, p.catch_block, result);
                const finally = try self.scan(scope, names, p.finally_block, result);
                return finally or (block and caught);
            },
            .switch_stmt => {
                const p = hir_mod.switchOf(hir, id);
                var has_default = false;
                var last_ends = false;
                var breaks = false;
                for (hir.childSlice(p.cases_start, p.cases_len)) |cid| {
                    const cp = hir_mod.switchCaseOf(hir, cid);
                    if (cp.value == none) has_default = true;
                    last_ends = false;
                    for (hir.childSlice(cp.stmts_start, cp.stmts_len)) |s| {
                        if (containsBreak(hir, s)) breaks = true;
                        if (try self.scan(scope, names, s, result)) last_ends = true;
                    }
                }
                return has_default and last_ends and !breaks;
            },
            else => return false,
        }
    }

    /// Whether `id` holds a `break`. One that only leaves an inner loop counts too, which is safe.
    fn containsBreak(hir: *const Hir, id: NodeId) bool {
        if (id == none) return false;
        return switch (hir.kindOf(id)) {
            .break_stmt => true,
            .block_stmt => for (hir_mod.blockStmts(hir, id)) |s| {
                if (containsBreak(hir, s)) break true;
            } else false,
            .if_stmt => containsBreak(hir, hir_mod.ifOf(hir, id).then_branch) or containsBreak(hir, hir_mod.ifOf(hir, id).else_branch),
            .return_stmt, .throw_stmt, .expression_stmt, .let_decl, .const_decl, .var_decl => false,
            .for_stmt, .while_stmt, .do_while_stmt, .for_of_stmt, .for_in_stmt, .labeled_stmt, .try_stmt, .switch_stmt => true,
            else => false,
        };
    }

    // ---- names ----

    fn setName(names: *Names, name: []const u8, t: Type) Error!void {
        const entry = try names.getOrPut(name);
        // Blocks are not told apart here, so a name declared twice needs the same type both times.
        entry.value_ptr.* = if (entry.found_existing and !entry.value_ptr.eql(t)) .unknown else settle(t);
    }

    /// Give the names in a binding (an identifier or a pattern) their types.
    fn bind(self: *StaticTypes, scope: *const Scope, names: *Names, target: NodeId, t: Type) Error!void {
        const hir = &scope.mod.hir;
        const sint = &scope.mod.sint;
        if (target == none) return;
        const kind = hir.kindOf(target);
        if (kind != .array_pattern and kind != .object_pattern) {
            if (lower.identText(hir, sint, target)) |name| try setName(names, name, t);
            return;
        }
        const elems = hir_mod.patternElements(hir, target);
        var i: usize = 0;
        while (i < elems.len) : (i += 1) {
            if (elems[i] == none or hir.kindOf(elems[i]) != .parameter) continue;
            var pp = hir_mod.parameterOf(hir, elems[i]);
            if (pp.flags.is_rest) {
                try self.bind(scope, names, pp.name, if (kind == .array_pattern) try self.withoutPositions(t) else .unknown);
                continue;
            }
            var part: Type = if (kind == .array_pattern) t.at(i) else .unknown;
            if (kind == .object_pattern) {
                const is_key = pp.flags.is_rename_binding_key or pp.flags.is_computed_binding_key;
                const key = if (pp.name != none) pp.name else pp.default_value;
                if (!pp.flags.is_computed_binding_key) {
                    if (lower.identText(hir, sint, key)) |n| part = try self.member(t, n);
                }
                if (is_key) {
                    i += 1;
                    if (i >= elems.len or elems[i] == none or hir.kindOf(elems[i]) != .parameter) continue;
                    pp = hir_mod.parameterOf(hir, elems[i]);
                }
            }
            if (pp.default_value != none) part = try self.join(part, try self.typeOf(scope, pp.default_value));
            try self.bind(scope, names, pp.name, part);
        }
    }

    /// The type a variable declaration gives its name.
    pub fn variableType(self: *StaticTypes, scope: *const Scope, vp: hir_mod.VarDeclPayload) Error!Type {
        if (vp.type_annotation != none) return self.fromNode(scope.mod, vp.type_annotation);
        if (vp.name != none and scope.mod.hir.kindOf(vp.name) == .array_pattern and vp.init != none and scope.mod.hir.kindOf(vp.init) == .array_literal) {
            const t = try self.literalTuple(scope, vp.init);
            if (t != .unknown) return t;
        }
        const t = settle(try self.typeOf(scope, vp.init));
        // `let x = null` says nothing about what is assigned later.
        return if (t == .nothing) .unknown else t;
    }

    /// The type of a module-level variable declaration.
    pub fn moduleVariable(self: *StaticTypes, decl: TypeNode) Error!Type {
        const key: Key = .{ .module = decl.mod.id, .node = decl.node };
        if (self.variable_types.get(key)) |t| return t;
        try self.variable_types.put(key, .unknown);
        var names = Names.init(self.arena.allocator());
        const t = try self.variableType(&.{ .mod = decl.mod, .names = &names }, hir_mod.varDeclOf(&decl.mod.hir, decl.node));
        try self.variable_types.put(key, t);
        return t;
    }

    fn nameType(self: *StaticTypes, scope: *const Scope, name: []const u8) Error!Type {
        if (std.mem.eql(u8, name, "this")) return if (scope.this != 0) .{ .class = scope.this } else .unknown;
        if (scope.local(name)) |t| return t;
        if (self.functions.get(name)) |found| {
            const decl = found orelse return .unknown;
            return .{ .function = try self.box(try self.inferResult(decl.mod, decl.node, null, 0)) };
        }
        if (self.variables.get(name)) |found| return self.moduleVariable(found orelse return .unknown);
        if (std.mem.eql(u8, name, "undefined")) return .nothing;
        if (std.mem.eql(u8, name, "NaN") or std.mem.eql(u8, name, "Infinity")) return .number;
        if (conversions.get(name)) |t| if (self.isGlobal(scope, name)) return .{ .function = try self.box(t) };
        return .unknown;
    }

    /// Global functions that turn any value into a primitive.
    pub const conversions = std.StaticStringMap(Type).initComptime(.{
        .{ "String", .string },     .{ "Boolean", .boolean }, .{ "isNaN", .boolean },
        .{ "isFinite", .boolean },  .{ "Number", .number },   .{ "parseInt", .number },
        .{ "parseFloat", .number },
    });

    /// Whether `name` refers to a global such as `Math`, not to something the program declares.
    pub fn isGlobal(self: *const StaticTypes, scope: *const Scope, name: []const u8) bool {
        return !std.mem.eql(u8, name, "this") and scope.local(name) == null and !self.functions.contains(name) and
            !self.variables.contains(name) and !self.classes.contains(name);
    }

    // ---- expressions ----

    /// The type of `id`, or `unknown`.
    pub fn expression(self: *StaticTypes, scope: *const Scope, id: NodeId) Error!Type {
        return settle(try self.typeOf(scope, id));
    }

    fn settle(t: Type) Type {
        return if (t == .pending) .unknown else t;
    }

    fn typeOf(self: *StaticTypes, scope: *const Scope, id: NodeId) Error!Type {
        const hir = &scope.mod.hir;
        const sint = &scope.mod.sint;
        if (id == none) return .unknown;
        return switch (hir.kindOf(id)) {
            .literal_number => .number,
            .literal_string, .template_literal => .string,
            .literal_bool => .boolean,
            .literal_null, .literal_undefined => .nothing,
            .identifier => self.nameType(scope, lower.identText(hir, sint, id) orelse return .unknown),
            .this_expr => if (scope.this != 0) .{ .class = scope.this } else .unknown,
            .non_null_expr => (try self.typeOf(scope, hir_mod.asExpressionOf(hir, id).expr)).present(),
            .satisfies_expr => self.typeOf(scope, hir_mod.asExpressionOf(hir, id).expr),
            .as_expr, .type_assertion => blk: {
                const p = hir_mod.asExpressionOf(hir, id);
                const t = try self.fromNode(scope.mod, p.type_node);
                break :blk if (t == .unknown and isConstAssertion(hir, sint, p.type_node)) try self.typeOf(scope, p.expr) else t;
            },
            .array_literal => self.settleElements(try self.arrayLiteral(scope, id)),
            .object_literal => self.objectLiteral(scope, id),
            .fn_decl, .fn_expr, .arrow_fn => .{ .function = try self.box(settle(try self.inferResult(scope.mod, id, scope, 0))) },
            .new_expr => blk: {
                const name = lower.identText(hir, sint, hir_mod.callOf(hir, id).callee) orelse break :blk .unknown;
                if (self.sema.class_to_shape.get(name)) |sid| break :blk .{ .class = sid };
                if (std.mem.eql(u8, name, "Map") and self.isGlobal(scope, name)) break :blk self.newMap(scope, id);
                if (std.mem.eql(u8, name, "Array") and self.isGlobal(scope, name)) break :blk self.arrayCall(scope, hir_mod.callArgs(hir, id));
                const kind = TypedKind.fromName(name) orelse break :blk .unknown;
                break :blk if (self.isGlobal(scope, name)) .{ .typed = kind } else .unknown;
            },
            .conditional => blk: {
                const p = hir_mod.conditionalOf(hir, id);
                const a = try self.typeOf(scope, p.then_branch);
                const b = try self.typeOf(scope, p.else_branch);
                if (a == .nothing and b == .string or a == .string and b == .nothing) break :blk .{ .maybe = try self.box(.string) };
                break :blk self.join(a, b);
            },
            .logical_op => blk: {
                const p = hir_mod.logicalOf(hir, id);
                const lhs = try self.typeOf(scope, p.lhs);
                break :blk self.join(if (p.op == .@"and") lhs else lhs.present(), try self.typeOf(scope, p.rhs));
            },
            .unary_op => blk: {
                const p = hir_mod.unaryOf(hir, id);
                break :blk switch (p.op) {
                    .not, .delete => .boolean,
                    .typeof => .string,
                    .void_ => .nothing,
                    .plus => .number,
                    // Of a bigint, these are bigints.
                    .neg, .bit_not => if (try self.typeOf(scope, p.operand) == .number) .number else .unknown,
                };
            },
            .binary_op => blk: {
                const p = hir_mod.binopOf(hir, id);
                switch (p.op) {
                    .eq, .neq, .eq_strict, .neq_strict, .lt, .le, .gt, .ge, .instanceof, .in => break :blk .boolean,
                    .comma => break :blk self.typeOf(scope, p.rhs),
                    .logical_or, .logical_and, .nullish_coalesce => break :blk .unknown,
                    else => {},
                }
                const l = try self.typeOf(scope, p.lhs);
                const r = try self.typeOf(scope, p.rhs);
                if (p.op == .add and (l == .string or r == .string)) break :blk .string;
                if (p.op == .add and (l == .mixed or r == .mixed)) break :blk .mixed;
                if (l == .number and r == .number) break :blk .number;
                break :blk if (l == .pending or r == .pending) .pending else .unknown;
            },
            .assignment => blk: {
                const p = hir_mod.assignmentOf(hir, id);
                break :blk if (p.op == null) self.typeOf(scope, p.value) else .unknown;
            },
            .member_access => blk: {
                const p = hir_mod.memberOf(hir, id);
                if (p.optional) break :blk .unknown;
                break :blk self.member(try self.typeOf(scope, p.object), sint.get(p.name));
            },
            .element_access => blk: {
                const p = hir_mod.elementOf(hir, id);
                if (p.optional) break :blk .unknown;
                const t = try self.typeOf(scope, p.object);
                if (t.present() == .tuple and hir.kindOf(p.index) == .literal_number) {
                    const index = hir_mod.literalNumberOf(hir, p.index);
                    if (index >= 0 and index < 1000 and @floor(index) == index) break :blk t.at(@intFromFloat(index));
                }
                break :blk elementOf(t);
            },
            .call_expr => self.callType(scope, id),
            else => .unknown,
        };
    }

    /// What indexing or iterating over `t` gives.
    fn elementOf(t: Type) Type {
        // `[key, value]`, which the places that iterate over a map take apart themselves.
        if (t.present() == .map) return if (t.present().map[0].mixesWith(t.present().map[1])) .{ .tuple = t.present().map } else .unknown;
        return if (t.present() == .string) .string else t.element();
    }

    fn isConstAssertion(hir: *const Hir, sint: anytype, node: NodeId) bool {
        if (node == none or hir.kindOf(node) != .type_ref) return false;
        return std.mem.eql(u8, sint.get(hir_mod.typeRefOf(hir, node).name), "const");
    }

    /// The type of an array literal. The elements of an empty one are `pending`, so that it goes
    /// with any other array next to it.
    fn arrayLiteral(self: *StaticTypes, scope: *const Scope, id: NodeId) Error!Type {
        const hir = &scope.mod.hir;
        if (self.expected_arrays.get(.{ .module = scope.mod.id, .node = id })) |t| return t;
        const p = hir_mod.arrayLiteralOf(hir, id);
        const elements = hir.childSlice(p.elements_start, p.elements_len);
        const types = try self.arena.allocator().alloc(Type, elements.len);
        var elem: Type = .pending;
        for (elements, types) |e, *t| {
            if (e == none) return self.arrayOf(.unknown);
            t.* = switch (hir.kindOf(e)) {
                .spread => blk: {
                    const source = try self.typeOf(scope, hir_mod.spreadOf(hir, e).expression);
                    break :blk if (source.present() == .map) .unknown else elementOf(source);
                },
                .array_literal => try self.arrayLiteral(scope, e),
                else => try self.typeOf(scope, e),
            };
            elem = try self.join(elem, t.*);
        }
        if (elem == .unknown and elementsMix(types)) return self.arrayOf(.mixed);
        if (elem == .nothing) return self.arrayOf(.mixed);
        if (elem == .maybe and elem.category() == .mixed) return self.arrayOf(.mixed);
        if (elem == .array and elem.array.* == .unknown) {
            // Rows of different kinds, such as `[[1, "a"], [2]]`, have to agree on boxed elements.
            for (types) |t| if (t.holdsMixed()) {
                const row = try self.arrayOf(.mixed);
                for (elements) |e| if (hir.kindOf(e) == .array_literal) {
                    try self.expected_arrays.put(.{ .module = scope.mod.id, .node = e }, row);
                };
                return self.arrayOf(row);
            };
        }
        return self.arrayOf(elem);
    }

    /// Whether elements of the types `types` are represented differently, and all types are known.
    fn elementsMix(types: []const Type) bool {
        var mixes = false;
        for (types, 0..) |t, i| {
            if (t == .pending) continue;
            if (t.category() == null) return false;
            for (types[0..i]) |other| if (t.mixesWith(other)) {
                mixes = true;
            };
        }
        return mixes;
    }

    /// The type of an array literal that is taken apart right away.
    fn literalTuple(self: *StaticTypes, scope: *const Scope, id: NodeId) Error!Type {
        const t = settle(try self.typeOf(scope, id));
        if (t != .array or t.array.* != .mixed) return .unknown;
        const hir = &scope.mod.hir;
        const p = hir_mod.arrayLiteralOf(hir, id);
        const elements = hir.childSlice(p.elements_start, p.elements_len);
        const types = try self.arena.allocator().alloc(Type, elements.len);
        for (types, elements) |*part, e| {
            if (hir.kindOf(e) == .spread) return .unknown;
            part.* = settle(try self.typeOf(scope, e));
        }
        return .{ .tuple = types };
    }

    /// A tuple as the array that its methods return.
    pub fn withoutPositions(self: *StaticTypes, t: Type) Error!Type {
        return if (t.present() == .tuple) self.arrayOf(.mixed) else t;
    }

    fn newMap(self: *StaticTypes, scope: *const Scope, id: NodeId) Error!Type {
        const hir = &scope.mod.hir;
        const type_args = hir_mod.callTypeArgs(hir, id);
        if (type_args.len == 2) return self.mapOf(try self.annotatedElement(scope.mod, type_args[0], 0), try self.annotatedElement(scope.mod, type_args[1], 0));
        const args = hir_mod.callArgs(hir, id);
        if (args.len != 1) return .unknown;
        if (hir.kindOf(args[0]) != .array_literal) {
            const t = try self.typeOf(scope, args[0]);
            return if (t == .map) t else .unknown;
        }
        var key: Type = .pending;
        var value: Type = .pending;
        const p = hir_mod.arrayLiteralOf(hir, args[0]);
        for (hir.childSlice(p.elements_start, p.elements_len)) |pair| {
            if (pair == none or hir.kindOf(pair) != .array_literal) return .unknown;
            const pp = hir_mod.arrayLiteralOf(hir, pair);
            const parts = hir.childSlice(pp.elements_start, pp.elements_len);
            if (parts.len != 2 or parts[0] == none or parts[1] == none) return .unknown;
            key = try self.join(key, try self.typeOf(scope, parts[0]));
            value = try self.join(value, if (hir.kindOf(parts[1]) == .array_literal) try self.arrayLiteral(scope, parts[1]) else try self.typeOf(scope, parts[1]));
        }
        if (key == .pending) return .unknown;
        return self.mapOf(settle(key), try self.settleElements(value));
    }

    /// The type of `Array(...)` and `new Array(...)`.
    fn arrayCall(self: *StaticTypes, scope: *const Scope, args: []const NodeId) Error!Type {
        const hir = &scope.mod.hir;
        const types = try self.arena.allocator().alloc(Type, args.len);
        var elem: Type = .pending;
        for (types, args) |*t, a| {
            if (hir.kindOf(a) == .spread) return .unknown;
            t.* = settle(try self.typeOf(scope, a));
            elem = try self.join(elem, t.*);
        }
        if (args.len == 1 and (elem == .number or elem == .unknown)) return self.arrayOf(.opaque_element);
        if (elem == .unknown and elementsMix(types)) return self.arrayOf(.mixed);
        return self.arrayOf(settle(elem));
    }

    fn settleElements(self: *StaticTypes, t: Type) Error!Type {
        return if (t == .array) self.arrayOf(try self.settleElements(t.array.*)) else settle(t);
    }

    fn objectLiteral(self: *StaticTypes, scope: *const Scope, id: NodeId) Error!Type {
        const hir = &scope.mod.hir;
        const p = hir_mod.objectLiteralOf(hir, id);
        var fields: std.ArrayListUnmanaged(Field) = .empty;
        for (hir.childSlice(p.props_start, p.props_len)) |prop| {
            if (hir.kindOf(prop) == .spread) {
                const t = try self.typeOf(scope, hir_mod.spreadOf(hir, prop).expression);
                if (t != .literal) return .unknown;
                for (t.literal) |f| try self.setField(&fields, f.name, f.type);
                continue;
            }
            if (hir.kindOf(prop) != .object_property) return .unknown;
            const op = hir_mod.objectPropertyOf(hir, prop);
            if (op.is_computed) return .unknown;
            const name = lower.identText(hir, &scope.mod.sint, op.key) orelse continue;
            try self.setField(&fields, name, settle(try self.typeOf(scope, op.value)));
        }
        return .{ .literal = fields.items };
    }

    fn setField(self: *StaticTypes, fields: *std.ArrayListUnmanaged(Field), name: []const u8, t: Type) Error!void {
        for (fields.items) |*f| {
            if (!std.mem.eql(u8, f.name, name)) continue;
            f.type = t;
            return;
        }
        try fields.append(self.arena.allocator(), .{ .name = name, .type = t });
    }

    /// The type of a value that is either an `a` or a `b`.
    fn join(self: *StaticTypes, a: Type, b: Type) Error!Type {
        if (a == .pending) return b;
        if (b == .pending or a.eql(b)) return a;
        if ((a == .maybe or b == .maybe) and a.present().eql(b.present())) return if (a == .maybe) a else b;
        if (a == .class and b == .class) {
            var cur: ?sema_mod.ShapeId = a.class;
            var depth: u8 = 0;
            while (cur != null and depth < 32) : (depth += 1) {
                if (self.isSubclass(b.class, cur.?)) return .{ .class = cur.? };
                cur = (self.shapeOf(cur.?) orelse break).parent_shape;
            }
            return .unknown;
        }
        // An array of boxed values is not one of anything else.
        if (a.holdsMixed() and b.holdsMixed()) return self.arrayOf(.mixed);
        if (a == .array and b == .array) return self.arrayOf(try self.join(a.array.*, b.array.*));
        if (a == .literal and b == .literal) {
            var fields: std.ArrayListUnmanaged(Field) = .empty;
            for (a.literal) |f| {
                const other = literalField(b.literal, f.name) orelse continue;
                try fields.append(self.arena.allocator(), .{ .name = f.name, .type = settle(try self.join(f.type, other)) });
            }
            return .{ .literal = fields.items };
        }
        return .unknown;
    }

    fn isSubclass(self: *const StaticTypes, sid: sema_mod.ShapeId, base: sema_mod.ShapeId) bool {
        var cur: ?sema_mod.ShapeId = sid;
        var depth: u8 = 0;
        while (cur != null and depth < 32) : (depth += 1) {
            if (cur.? == base) return true;
            cur = (self.shapeOf(cur.?) orelse return false).parent_shape;
        }
        return false;
    }

    // ---- calls ----

    /// What callback `id` returns when it receives arguments of the types `given`.
    pub fn callbackResult(self: *StaticTypes, scope: *const Scope, id: NodeId, given: []const Type) Error!Type {
        if (id == none) return .unknown;
        const t = if (scope.mod.hir.kindOf(id) == .arrow_fn or scope.mod.hir.kindOf(id) == .fn_expr)
            try self.computeResult(scope.mod, id, scope, 0, given)
        else if (self.isMathFunction(scope, id))
            .number
        else switch (try self.typeOf(scope, id)) {
            .function => |result| result.*,
            else => .unknown,
        };
        return settle(t);
    }

    /// Whether `id` is a function of the global `Math`, passed as a value.
    pub fn isMathFunction(self: *const StaticTypes, scope: *const Scope, id: NodeId) bool {
        const hir = &scope.mod.hir;
        if (id == none or hir.kindOf(id) != .member_access) return false;
        const name = lower.identText(hir, &scope.mod.sint, hir_mod.memberOf(hir, id).object) orelse return false;
        return std.mem.eql(u8, name, "Math") and self.isGlobal(scope, name);
    }

    const string_methods = std.StaticStringMap(Type).initComptime(.{
        .{ "toUpperCase", .string }, .{ "toLowerCase", .string }, .{ "trim", .string },
        .{ "trimStart", .string },   .{ "trimEnd", .string },     .{ "slice", .string },
        .{ "substring", .string },   .{ "substr", .string },      .{ "charAt", .string },
        .{ "repeat", .string },      .{ "padStart", .string },    .{ "padEnd", .string },
        .{ "replace", .string },     .{ "replaceAll", .string },  .{ "concat", .string },
        .{ "toString", .string },    .{ "indexOf", .number },     .{ "lastIndexOf", .number },
        .{ "charCodeAt", .number },  .{ "search", .number },      .{ "localeCompare", .number },
        .{ "includes", .boolean },   .{ "startsWith", .boolean }, .{ "endsWith", .boolean },
    });
    const array_methods = std.StaticStringMap(Type).initComptime(.{
        .{ "join", .string },        .{ "toString", .string },  .{ "includes", .boolean },
        .{ "some", .boolean },       .{ "every", .boolean },    .{ "indexOf", .number },
        .{ "lastIndexOf", .number }, .{ "findIndex", .number }, .{ "findLastIndex", .number },
        .{ "push", .number },        .{ "unshift", .number },   .{ "forEach", .nothing },
    });
    const same_array_methods = std.StaticStringMap(void).initComptime(.{
        .{"filter"},   .{"slice"},      .{"reverse"}, .{"sort"},
        .{"toSorted"}, .{"toReversed"}, .{"splice"},  .{"fill"},
    });
    const typed_array_methods = std.StaticStringMap(void).initComptime(.{ .{"subarray"}, .{"copyWithin"}, .{"with"} });
    const typed_array_makers = std.StaticStringMap(void).initComptime(.{ .{"from"}, .{"of"}, .{"fromHex"}, .{"fromBase64"} });
    const element_methods = std.StaticStringMap(void).initComptime(.{
        .{"find"}, .{"findLast"}, .{"at"}, .{"pop"}, .{"shift"},
    });

    fn callType(self: *StaticTypes, scope: *const Scope, id: NodeId) Error!Type {
        const hir = &scope.mod.hir;
        const sint = &scope.mod.sint;
        const call = hir_mod.callOf(hir, id);
        const args = hir_mod.callArgs(hir, id);
        if (call.optional or call.callee == none) return .unknown;
        if (hir.kindOf(call.callee) != .member_access) {
            const name = lower.identText(hir, sint, call.callee) orelse "";
            if (name.len > 0 and self.isGlobal(scope, name)) {
                if (std.mem.eql(u8, name, "Array")) return self.arrayCall(scope, args);
                return conversions.get(name) orelse .unknown;
            }
            const callee = (try self.typeOf(scope, call.callee)).present();
            return if (callee == .function) callee.function.* else .unknown;
        }

        const mp = hir_mod.memberOf(hir, call.callee);
        const name = sint.get(mp.name);
        if (mp.optional) return .unknown;
        if (lower.identText(hir, sint, mp.object)) |oname| {
            if (scope.local(oname) == null) {
                if (self.sema.class_to_shape.contains(oname)) return self.staticResult(oname, name);
                if (self.isGlobal(scope, oname)) {
                    if (TypedKind.fromName(oname)) |kind| return if (typed_array_makers.has(name)) .{ .typed = kind } else .unknown;
                    if (std.mem.eql(u8, oname, "Math")) return .number;
                    if (std.mem.eql(u8, oname, "JSON") and std.mem.eql(u8, name, "stringify")) return .string;
                    if (std.mem.eql(u8, oname, "Object") and std.mem.eql(u8, name, "keys")) return self.arrayOf(.string);
                    if (std.mem.eql(u8, oname, "Array") and std.mem.eql(u8, name, "isArray")) return .boolean;
                    if (std.mem.eql(u8, oname, "Number")) return if (std.mem.startsWith(u8, name, "is")) .boolean else .number;
                    return .unknown;
                }
            }
        }
        const object = try self.withoutPositions((try self.typeOf(scope, mp.object)).present());
        switch (object) {
            .map => |types| {
                const holds_pointers = switch (types[1].present()) {
                    .array, .typed, .tuple, .class, .declared, .literal => true,
                    else => false,
                };
                if (std.mem.eql(u8, name, "get") and holds_pointers) return .{ .maybe = try self.box(types[1].present()) };
                if (std.mem.eql(u8, name, "getOrInsert") and holds_pointers) return types[1];
                if (std.mem.eql(u8, name, "values") and holds_pointers) return self.arrayOf(types[1]);
                if (std.mem.eql(u8, name, "set")) return object;
                return if (std.mem.eql(u8, name, "has") or std.mem.eql(u8, name, "delete")) .boolean else .unknown;
            },
            .string => {
                if (std.mem.eql(u8, name, "split")) return self.arrayOf(.string);
                return string_methods.get(name) orelse .unknown;
            },
            .number => {
                return if (std.mem.startsWith(u8, name, "to")) .string else .unknown;
            },
            .boolean => return if (std.mem.eql(u8, name, "toString")) .string else .unknown,
            .array, .typed => {
                if (array_methods.get(name)) |t| return t;
                if (object == .array and object.array.* == .opaque_element and args.len == 1 and std.mem.eql(u8, name, "fill")) {
                    const t = settle(try self.typeOf(scope, args[0]));
                    return self.arrayOf(if (t == .unknown) .opaque_element else if (t.category() == .empty) .mixed else t);
                }
                if (object == .typed and typed_array_methods.has(name)) return object;
                if (same_array_methods.has(name)) return object;
                if (element_methods.has(name)) return object.element();
                if (args.len == 0) return .unknown;
                if (std.mem.eql(u8, name, "concat")) {
                    for (args) |arg| {
                        const t = if (hir.kindOf(arg) == .spread) .unknown else try self.typeOf(scope, arg);
                        if (!t.eql(object) and !t.eql(object.element())) return .unknown;
                    }
                    return object;
                }
                if (object == .typed and std.mem.eql(u8, name, "map")) return object;
                if (std.mem.eql(u8, name, "map")) return self.arrayOf(try self.callbackResult(scope, args[0], &.{ object.element(), .number, object }));
                if (std.mem.eql(u8, name, "reduce") or std.mem.eql(u8, name, "reduceRight")) {
                    const start = if (args.len > 1) try self.typeOf(scope, args[1]) else object.element();
                    const next = try self.callbackResult(scope, args[0], &.{ start, object.element(), .number, object });
                    return if (start.eql(next)) start else .unknown;
                }
                return .unknown;
            },
            .class => {
                const method = try self.member(object, name);
                return if (method == .function) method.function.* else .unknown;
            },
            .pending => return .pending,
            else => return .unknown,
        }
    }

    fn staticResult(self: *StaticTypes, class_name: []const u8, name: []const u8) Error!Type {
        const decl = (self.classes.get(class_name) orelse return .unknown) orelse return .unknown;
        const hir = &decl.mod.hir;
        for (hir_mod.classMembers(hir, decl.node)) |m| {
            var node = m;
            var key: NodeId = none;
            var is_static = false;
            if (hir.kindOf(m) == .object_property) {
                const op = hir_mod.objectPropertyOf(hir, m);
                if (!op.is_method) continue;
                node = op.value;
                key = op.key;
                is_static = op.is_static;
            }
            if (!isFunction(hir, node)) continue;
            const fp = hir_mod.fnDeclOf(hir, node);
            if (!is_static and !fp.flags.is_static) continue;
            const own_name = lower.identText(hir, &decl.mod.sint, if (key != none) key else fp.name) orelse continue;
            if (std.mem.eql(u8, own_name, name)) return self.inferResult(decl.mod, node, null, 0);
        }
        return .unknown;
    }

    fn isFunction(hir: *const Hir, id: NodeId) bool {
        if (id == none) return false;
        return switch (hir.kindOf(id)) {
            .fn_decl, .fn_expr, .arrow_fn => true,
            else => false,
        };
    }
};

test "StaticTypes infers results from annotations and bodies" {
    const testing = std.testing;
    const src =
        \\interface P { x: number; name: string; next?: P; }
        \\class A { n: number = 1; tag() { return "a" + this.n; } }
        \\class B extends A {}
        \\class C extends A {}
        \\function text(s: string) { return s + "!"; }
        \\function picks(b: boolean) { if (b) { return "t"; } return "f"; }
        \\function falls(b: boolean) { if (b) return "t"; }
        \\function maybe(b: boolean) { return b ? "t" : null; }
        \\function deep(n: number) { if (n === 0) return "."; return deep(n - 1); }
        \\function names(ps: P[]) { return ps.map((p) => p.name); }
        \\function made(w: number) { return { w: w, t: "k" }; }
        \\function made_w() { return made(1).w; }
        \\function either(b: boolean) { return b ? new B() : new C(); }
        \\function tagged() { const a = either(true); return a.tag(); }
        \\function any_of(x: any) { return x; }
        \\function opt(p: P) { return p.next; }
        \\async function later() { return "s"; }
        \\function filled(a: string, b = "-", c = a + b) { return c; }
        \\class D { s: string = "d"; up() { return this.s.toUpperCase(); } }
        \\function upper() { return new D().up(); }
        \\function mixes() { return [1, "a"]; }
        \\function united(xs: (string | number)[]) { return xs; }
        \\function numbered(xs: (number | null)[]) { return xs; }
        \\function linked(xs: (P | null)[]) { return xs; }
        \\function pair(): [string, number] { return ["a", 1]; }
        \\function second() { return pair()[1]; }
        \\function twins(): [number, number] { return [1, 2]; }
        \\function rows(m: Map<string, number[]>) { return m.get("a"); }
        \\function sized() { return Array(3); }
    ;
    var graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "types.ts", src);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(testing.allocator, &graph);
    defer sema.deinit();
    var types = try StaticTypes.init(testing.allocator, &graph, &sema);
    defer types.deinit();

    const Tag = std.meta.Tag(Type);
    const expected = std.StaticStringMap(Tag).initComptime(.{
        .{ "text", .string },   .{ "picks", .string },   .{ "falls", .unknown },
        .{ "maybe", .maybe },   .{ "deep", .string },    .{ "names", .array },
        .{ "made", .literal },  .{ "made_w", .number },  .{ "either", .class },
        .{ "tagged", .string }, .{ "any_of", .unknown }, .{ "opt", .unknown },
        .{ "later", .unknown }, .{ "upper", .string },   .{ "filled", .string },
        .{ "mixes", .array },   .{ "united", .array },   .{ "numbered", .array },
        .{ "linked", .array },  .{ "pair", .tuple },     .{ "second", .number },
        .{ "twins", .array },   .{ "rows", .maybe },     .{ "sized", .array },
    });
    const mod = &graph.modules.items[graph.init_order.items[0]];
    var seen: usize = 0;
    for (hir_mod.blockStmts(&mod.hir, mod.root)) |s| {
        if (mod.hir.kindOf(s) != .fn_decl) continue;
        const name = lower.identText(&mod.hir, &mod.sint, hir_mod.fnDeclOf(&mod.hir, s).name).?;
        const t = try types.resultOf(mod, s, null, 0);
        seen += 1;
        testing.expectEqual(expected.get(name).?, std.meta.activeTag(t)) catch |err| {
            std.debug.print("result of {s}\n", .{name});
            return err;
        };
        const holds_mixed = for ([_][]const u8{ "mixes", "united", "numbered", "pair" }) |mixed| {
            if (std.mem.eql(u8, name, mixed)) break true;
        } else false;
        try testing.expectEqual(holds_mixed, t.holdsMixed());
        if (std.mem.eql(u8, name, "names")) try testing.expect(t.array.* == .string);
        if (std.mem.eql(u8, name, "either")) try testing.expectEqual(sema.class_to_shape.get("A").?, t.class);
    }
    try testing.expectEqual(expected.keys().len, seen);
}
