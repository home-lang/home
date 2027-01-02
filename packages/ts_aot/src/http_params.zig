//! Finds the parameters that receive the `req` and `res` of an HTTP server.
//!
//! The runtime calls the handler of a server with values of its own: a request is an
//! object, and a response is a number that stands for it. What a program does with such a
//! number only compiles to the right calls where the compiler knows that it is a response.
//! So this starts at the function given to `http.createServer`, written in place or by
//! name, and follows `req` and `res` through calls that pass them on by name.
//!
//! A function is found by its name, in the module of the call or else in the others. A
//! name that several functions have there says nothing.

const std = @import("std");
const hir_mod = @import("hir");
const ir = @import("ir.zig");
const lower = @import("lower.zig");
const mg = @import("module_graph.zig");

const NodeId = hir_mod.NodeId;
const none = hir_mod.none_node_id;

pub const HttpParam = enum {
    request,
    response,

    /// How the runtime passes it, whatever the program says about the parameter.
    pub fn valType(self: HttpParam) ir.ValType {
        return switch (self) {
            .request => .nanbox_t,
            .response => .i64_t,
        };
    }
};

pub const HttpParams = struct {
    const Key = struct { module: mg.ModuleId, function: NodeId, index: usize };

    found: std.AutoHashMap(Key, HttpParam),

    pub fn deinit(self: *HttpParams) void {
        self.found.deinit();
    }

    pub fn get(self: *const HttpParams, module: mg.ModuleId, function: NodeId, index: usize) ?HttpParam {
        return self.found.get(.{ .module = module, .function = function, .index = index });
    }

    pub fn collect(gpa: std.mem.Allocator, graph: *const mg.ModuleGraph) !HttpParams {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var c: Collector = .{ .allocator = arena.allocator(), .graph = graph, .params = .{ .found = .init(gpa) } };
        errdefer c.params.deinit();

        // Most programs have no server.
        for (graph.modules.items) |*mod| {
            if (std.mem.indexOf(u8, mod.source, "createServer") != null) break;
        } else return c.params;

        for (graph.modules.items) |*mod| {
            if (mod.kind == .json or mod.root == none) continue;
            try c.scan(mod, mod.root);
        }
        for (c.handlers.items) |handler| {
            const function = c.functionOf(handler.mod, handler.node) orelse continue;
            try c.add(function, 0, .request);
            try c.add(function, 1, .response);
        }
        while (c.queue.pop()) |param| try c.follow(param.function, param.function.node, param.name, param.kind);
        return c.params;
    }
};

const Function = struct { mod: *const mg.LoadedModule, node: NodeId };

const Collector = struct {
    allocator: std.mem.Allocator,
    graph: *const mg.ModuleGraph,
    params: HttpParams,
    /// By module and name; `null` for a name that several functions of the module have.
    functions: std.StringHashMapUnmanaged(std.AutoArrayHashMapUnmanaged(mg.ModuleId, ?Function)) = .empty,
    /// What `http.createServer` is called with.
    handlers: std.ArrayListUnmanaged(Function) = .empty,
    queue: std.ArrayListUnmanaged(struct { function: Function, name: []const u8, kind: HttpParam }) = .empty,

    fn isFunction(mod: *const mg.LoadedModule, node: NodeId) bool {
        if (node == none) return false;
        return switch (mod.hir.kindOf(node)) {
            .fn_decl, .fn_expr, .arrow_fn => true,
            else => false,
        };
    }

    fn scan(self: *Collector, mod: *const mg.LoadedModule, node: NodeId) !void {
        if (node == none) return;
        const hir = &mod.hir;
        switch (hir.kindOf(node)) {
            .fn_decl => try self.declare(mod, hir_mod.fnDeclOf(hir, node).name, node),
            .let_decl, .const_decl, .var_decl => {
                const decl = hir_mod.varDeclOf(hir, node);
                if (isFunction(mod, decl.init)) try self.declare(mod, decl.name, decl.init);
            },
            .call_expr => if (lower.isCreateHttpServer(hir, &mod.sint, node)) {
                const args = hir_mod.callArgs(hir, node);
                if (args.len > 0) try self.handlers.append(self.allocator, .{ .mod = mod, .node = args[0] });
            },
            else => {},
        }
        var children: std.ArrayListUnmanaged(NodeId) = .empty;
        if (hir.kindOf(node) == .class_decl) {
            for (hir_mod.classMembers(hir, node)) |member| {
                const value = if (hir.kindOf(member) == .object_property) hir_mod.objectPropertyOf(hir, member).value else member;
                // A method is not called by its name alone, so only what it contains counts.
                if (isFunction(mod, value))
                    try lower.appendChildren(self.allocator, hir, value, &children)
                else
                    try children.append(self.allocator, value);
            }
        } else try lower.appendChildren(self.allocator, hir, node, &children);
        for (children.items) |child| try self.scan(mod, child);
    }

    fn declare(self: *Collector, mod: *const mg.LoadedModule, name_node: NodeId, node: NodeId) !void {
        const name = lower.identText(&mod.hir, &mod.sint, name_node) orelse return;
        const named = try self.functions.getOrPutValue(self.allocator, name, .empty);
        const entry = try named.value_ptr.getOrPut(self.allocator, mod.id);
        entry.value_ptr.* = if (entry.found_existing) null else .{ .mod = mod, .node = node };
    }

    /// The function `node` is, or names.
    fn functionOf(self: *const Collector, mod: *const mg.LoadedModule, node: NodeId) ?Function {
        if (isFunction(mod, node)) return .{ .mod = mod, .node = node };
        const name = lower.identText(&mod.hir, &mod.sint, node) orelse return null;
        const named = self.functions.get(name) orelse return null;
        if (named.get(mod.id)) |function| return function;
        return if (named.count() == 1) named.values()[0] else null;
    }

    fn add(self: *Collector, function: Function, index: usize, kind: HttpParam) !void {
        const hir = &function.mod.hir;
        const params = hir_mod.fnParams(hir, function.node);
        if (index >= params.len) return;
        const param = hir_mod.parameterOf(hir, params[index]);
        if (param.flags.is_rest) return;
        const entry = try self.params.found.getOrPut(.{ .module = function.mod.id, .function = function.node, .index = index });
        if (entry.found_existing) return;
        entry.value_ptr.* = kind;
        const name = lower.identText(hir, &function.mod.sint, param.name) orelse return;
        try self.queue.append(self.allocator, .{ .function = function, .name = name, .kind = kind });
    }

    /// Adds the parameters that receive the variable `name` of `function` below `node`.
    fn follow(self: *Collector, function: Function, node: NodeId, name: []const u8, kind: HttpParam) !void {
        if (node == none) return;
        const mod = function.mod;
        const hir = &mod.hir;
        if (node != function.node and isFunction(mod, node)) {
            // A parameter of the same name hides the variable.
            for (hir_mod.fnParams(hir, node)) |pid| {
                const inner = lower.identText(hir, &mod.sint, hir_mod.parameterOf(hir, pid).name) orelse continue;
                if (std.mem.eql(u8, inner, name)) return;
            }
        }
        if (hir.kindOf(node) == .call_expr) {
            if (self.functionOf(mod, hir_mod.callOf(hir, node).callee)) |callee| {
                for (hir_mod.callArgs(hir, node), 0..) |arg, i| {
                    if (hir.kindOf(arg) == .spread) break;
                    const passed = lower.identText(hir, &mod.sint, arg) orelse continue;
                    if (std.mem.eql(u8, passed, name)) try self.add(callee, i, kind);
                }
            }
        }
        var children: std.ArrayListUnmanaged(NodeId) = .empty;
        try lower.appendChildren(self.allocator, hir, node, &children);
        for (children.items) |child| try self.follow(function, child, name, kind);
    }
};
