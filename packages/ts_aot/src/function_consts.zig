//! Turns constants that hold a function into function declarations.
//!
//! `const f = (x: number) => x + 1` at the top of a module is a value that the initializer of
//! the module makes. Other functions, class methods and modules cannot reach it there, so a call
//! to it had nothing to link to. Written as `function f(x: number) { return x + 1; }` they can,
//! and the variables it uses are shared the way they are for every other function.
//!
//! Only constants that need this change. One stays a value where its meaning could change:
//! functions are found by name in the whole program, so a name that is declared twice says too
//! little, and a parameter of unknown type would be taken for a number.

const std = @import("std");
const hir_mod = @import("hir");
const HttpParams = @import("http_params.zig").HttpParams;
const lower = @import("lower.zig");
const mg = @import("module_graph.zig");

const NodeId = hir_mod.NodeId;
const none = hir_mod.none_node_id;
const Names = std.StringHashMapUnmanaged(void);

pub fn declare(gpa: std.mem.Allocator, graph: *mg.ModuleGraph) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var c: Collector = .{ .allocator = arena.allocator(), .graph = graph };
    for (graph.modules.items) |*mod| {
        if (mod.kind != .json and mod.root != none and mod.hir.kindOf(mod.root) == .block_stmt) try c.collectConstants(mod);
    }
    if (c.constants.items.len == 0) return;

    for (graph.modules.items) |*mod| {
        if (mod.kind != .json and mod.root != none) try c.scan(mod, mod.root, false);
    }
    var http = try HttpParams.collect(gpa, graph);
    defer http.deinit();
    for (c.constants.items) |*constant| constant.can_change = try c.canChange(constant, &http);
    while (c.dropUnreachable()) {}
    c.findNeeded();
    for (c.constants.items) |*constant| if (constant.can_change and constant.is_needed) change(constant);
}

const Constant = struct {
    mod: *mg.LoadedModule,
    /// The declaration, and its place among the statements of the module.
    node: NodeId,
    index: usize,
    name: []const u8,
    /// What the function refers to by name.
    uses: *const Names,
    can_change: bool = false,
    is_needed: bool = false,
};

const Collector = struct {
    allocator: std.mem.Allocator,
    graph: *mg.ModuleGraph,
    constants: std.ArrayListUnmanaged(Constant) = .empty,
    /// How often the program declares a name, in any scope.
    declared: std.StringHashMapUnmanaged(u32) = .empty,
    /// How many modules have a variable of this name at the top.
    module_variables: std.StringHashMapUnmanaged(u32) = .empty,
    /// Names that modules import from each other.
    imported: Names = .empty,
    /// What each statement at the top of a module refers to by name.
    statement_uses: std.AutoHashMapUnmanaged(mg.ModuleId, []Names) = .empty,

    fn text(mod: *const mg.LoadedModule, node: NodeId) ?[]const u8 {
        return lower.identText(&mod.hir, &mod.sint, node);
    }

    fn count(self: *Collector, counts: *std.StringHashMapUnmanaged(u32), name: []const u8) !void {
        const entry = try counts.getOrPutValue(self.allocator, name, 0);
        entry.value_ptr.* += 1;
    }

    fn statements(mod: *const mg.LoadedModule) []const NodeId {
        return hir_mod.blockStmts(&mod.hir, mod.root);
    }

    fn collectConstants(self: *Collector, mod: *mg.LoadedModule) !void {
        const hir = &mod.hir;
        const all_uses = try self.allocator.alloc(Names, statements(mod).len);
        try self.statement_uses.put(self.allocator, mod.id, all_uses);
        for (statements(mod), all_uses, 0..) |statement, *uses, index| {
            const node = lower.unwrapExport(hir, statement);
            uses.* = .empty;
            try self.scanUses(mod, node, uses);
            if (node == none) continue;
            switch (hir.kindOf(node)) {
                .let_decl, .const_decl, .var_decl => {},
                else => continue,
            }
            const decl = hir_mod.varDeclOf(hir, node);
            const name = text(mod, decl.name) orelse continue;
            try self.count(&self.module_variables, name);
            if (hir.kindOf(node) != .const_decl or decl.init == none or decl.is_ambient or decl.is_using or decl.is_await_using) continue;
            switch (hir.kindOf(decl.init)) {
                .arrow_fn => {},
                // The name of a function expression is only known inside it.
                .fn_expr => if (hir_mod.fnDeclOf(hir, decl.init).name != none) continue,
                else => continue,
            }
            if (hir_mod.fnDeclOf(hir, decl.init).flags.is_generator) continue;
            try self.constants.append(self.allocator, .{ .mod = mod, .node = node, .index = index, .name = name, .uses = uses });
        }
    }

    /// The nodes inside `node`, those of classes and destructured names included.
    fn children(self: *Collector, mod: *const mg.LoadedModule, node: NodeId, out: *std.ArrayListUnmanaged(NodeId)) !void {
        const hir = &mod.hir;
        switch (hir.kindOf(node)) {
            .class_decl, .class_expr => for (hir_mod.classMembers(hir, node)) |member| {
                const is_property = hir.kindOf(member) == .object_property;
                try out.append(self.allocator, if (is_property) hir_mod.objectPropertyOf(hir, member).value else member);
            },
            // An element of a pattern.
            .parameter => {
                const element = hir_mod.parameterOf(hir, node);
                try out.appendSlice(self.allocator, &.{ element.name, element.default_value });
            },
            else => try lower.appendChildren(self.allocator, hir, node, out),
        }
    }

    fn scanUses(self: *Collector, mod: *const mg.LoadedModule, node: NodeId, uses: *Names) !void {
        if (node == none) return;
        if (text(mod, node)) |name| return uses.put(self.allocator, name, {});
        var inner: std.ArrayListUnmanaged(NodeId) = .empty;
        try self.children(mod, node, &inner);
        for (inner.items) |child| try self.scanUses(mod, child, uses);
    }

    /// Counts the names that are declared in `node`. All names in a pattern are, when it declares.
    fn scan(self: *Collector, mod: *const mg.LoadedModule, node: NodeId, in_pattern: bool) !void {
        if (node == none) return;
        const hir = &mod.hir;
        switch (hir.kindOf(node)) {
            .identifier => if (in_pattern) try self.count(&self.declared, text(mod, node).?),
            .let_decl, .const_decl, .var_decl => try self.declareName(mod, hir_mod.varDeclOf(hir, node).name),
            .class_decl, .class_expr => try self.declareName(mod, hir_mod.classOf(hir, node).name),
            .enum_decl => try self.declareName(mod, hir_mod.enumOf(hir, node).name),
            .fn_decl, .fn_expr, .arrow_fn => {
                try self.declareName(mod, hir_mod.fnDeclOf(hir, node).name);
                for (hir_mod.fnParams(hir, node)) |param| try self.declareName(mod, hir_mod.parameterOf(hir, param).name);
            },
            .try_stmt => try self.scan(mod, hir_mod.tryOf(hir, node).catch_param, true),
            .import_decl => return self.scanImport(mod, node),
            else => {},
        }
        var inner: std.ArrayListUnmanaged(NodeId) = .empty;
        try self.children(mod, node, &inner);
        const declares = switch (hir.kindOf(node)) {
            .array_pattern, .object_pattern => true,
            .parameter, .object_property, .spread => in_pattern,
            else => false,
        };
        for (inner.items) |child| try self.scan(mod, child, declares);
    }

    /// Patterns are met again among the children of what declares them.
    fn declareName(self: *Collector, mod: *const mg.LoadedModule, node: NodeId) !void {
        if (text(mod, node)) |name| try self.count(&self.declared, name);
    }

    fn scanImport(self: *Collector, mod: *const mg.LoadedModule, node: NodeId) !void {
        const hir = &mod.hir;
        const import = hir_mod.importOf(hir, node);
        try self.declareName(mod, import.default_binding);
        try self.declareName(mod, import.namespace_binding);
        const is_module = for (mod.imports.items) |edge| {
            if (std.mem.eql(u8, edge.specifier, mod.sint.get(import.module))) break edge.target_module != null;
        } else false;
        for (hir_mod.importNamed(hir, node)) |specifier| {
            if (hir.kindOf(specifier) != .import_specifier) continue;
            const names = hir_mod.importSpecifierOf(hir, specifier);
            const local = if (names.local != 0) names.local else names.imported;
            if (is_module and local == names.imported)
                try self.imported.put(self.allocator, mod.sint.get(local), {})
            else
                try self.count(&self.declared, mod.sint.get(local));
        }
    }

    fn canChange(self: *Collector, constant: *const Constant, http: *const HttpParams) !bool {
        const mod = constant.mod;
        const hir = &mod.hir;
        if (self.declared.get(constant.name) != 1) return false;
        const decl = hir_mod.varDeclOf(hir, constant.node);
        const given: []const NodeId = if (functionType(hir, decl.type_annotation)) |t| hir.childSlice(t.params_start, t.params_len) else &.{};
        for (hir_mod.fnParams(hir, decl.init), 0..) |id, i| {
            const param = hir_mod.parameterOf(hir, id);
            if (param.type_annotation != none or param.default_value != none) continue;
            if (http.get(mod.id, decl.init, i) != null) continue;
            if (i >= given.len or param.flags.is_rest or hir.kindOf(given[i]) != .parameter) return false;
            const type_param = hir_mod.parameterOf(hir, given[i]);
            if (type_param.type_annotation == none or type_param.flags.is_rest) return false;
        }
        // A function shares the variables of its module by name, one for the whole program, and
        // cannot use those that are taken out of an object or array.
        for (statements(mod)) |statement| {
            const node = lower.unwrapExport(hir, statement);
            if (node == none) continue;
            switch (hir.kindOf(node)) {
                .let_decl, .const_decl, .var_decl => {},
                else => continue,
            }
            const name_node = hir_mod.varDeclOf(hir, node).name;
            if (text(mod, name_node)) |name| {
                if (constant.uses.contains(name) and self.module_variables.get(name).? > 1) return false;
            } else {
                var names: Names = .empty;
                try self.scanUses(mod, name_node, &names);
                var it = names.keyIterator();
                while (it.next()) |name| if (constant.uses.contains(name.*)) return false;
            }
        }
        return true;
    }

    fn functionType(hir: *const hir_mod.Hir, node: NodeId) ?hir_mod.FnTypePayload {
        if (node == none or hir.kindOf(node) != .fn_type) return null;
        const t = hir_mod.fnTypeOf(hir, node);
        return if (t.type_params_len == 0) t else null;
    }

    /// A function that uses a constant that stays a value has to stay next to it.
    fn dropUnreachable(self: *Collector) bool {
        var dropped = false;
        for (self.constants.items) |*constant| {
            if (!constant.can_change) continue;
            for (self.constants.items) |*used| {
                if (used.can_change or used.mod != constant.mod or !constant.uses.contains(used.name)) continue;
                constant.can_change = false;
                dropped = true;
                break;
            }
        }
        return dropped;
    }

    /// Finds the constants that something uses which cannot reach them: functions, methods, other
    /// modules, and what comes before them, which includes the function itself.
    fn findNeeded(self: *Collector) void {
        for (self.constants.items) |*constant| {
            const mod = constant.mod;
            if (self.imported.contains(constant.name)) {
                for (mod.exports.items) |binding| {
                    if (std.mem.eql(u8, binding.name, constant.name)) constant.is_needed = true;
                }
            }
            for (statements(mod), self.statement_uses.get(mod.id).?, 0..) |statement, *uses, index| {
                if (constant.is_needed) break;
                if (!uses.contains(constant.name)) continue;
                const kind = mod.hir.kindOf(lower.unwrapExport(&mod.hir, statement));
                constant.is_needed = kind == .fn_decl or kind == .class_decl or index <= constant.index;
            }
        }
        var found = true;
        while (found) {
            found = false;
            for (self.constants.items) |*user| {
                if (!user.can_change or !user.is_needed) continue;
                for (self.constants.items) |*constant| {
                    if (constant.is_needed or constant.mod != user.mod or !user.uses.contains(constant.name)) continue;
                    constant.is_needed = true;
                    found = true;
                }
            }
        }
    }
};

/// Makes the declaration of the constant the declaration of a function. It stays the same node, so
/// what refers to it, such as an export, still does.
fn change(constant: *const Constant) void {
    const hir = &constant.mod.hir;
    const decl = hir_mod.varDeclOf(hir, constant.node);
    const payload = hir.payloads.items[decl.init];
    const function = &hir.fn_decl_payloads.items[payload];
    if (Collector.functionType(hir, decl.type_annotation)) |t| {
        const given = hir.childSlice(t.params_start, t.params_len);
        for (hir_mod.fnParams(hir, decl.init), 0..) |id, i| {
            const param = &hir.parameter_payloads.items[hir.payloads.items[id]];
            if (param.type_annotation != none or i >= given.len or hir.kindOf(given[i]) != .parameter) continue;
            param.type_annotation = hir_mod.parameterOf(hir, given[i]).type_annotation;
        }
        if (function.return_type == none) function.return_type = t.return_type;
    }
    function.name = decl.name;
    function.flags.is_arrow = false;
    hir.kinds.items[constant.node] = .fn_decl;
    hir.payloads.items[constant.node] = payload;
    // An export that only its own module uses counts as unused, but this one is needed.
    for (constant.mod.exports.items) |*binding| {
        if (binding.node_id == constant.node) binding.is_reachable = true;
    }
}

const testing = std.testing;

test "constants that hold a function become declarations where something cannot reach them" {
    const src =
        \\const twice = (x: number) => x * 2;
        \\function run(n: number) { return twice(n); }
        \\const shout = (s: string) => s + "!";
        \\class A { say(s: string) { return shout(s); } }
        \\const factorial = (n: number): number => n <= 1 ? 1 : n * factorial(n - 1);
        \\const early = (n: number) => late(n) + 1;
        \\const late = function (n: number) { return n * 2; };
        \\const typed: (s: string) => number = (s) => s.length;
        \\function useTyped() { return typed("ab"); }
        \\const plain = (n: number) => n + 1;
        \\console.log(plain(1), early(2));
        \\const unknown = (x) => x;
        \\function useUnknown() { return unknown("a"); }
        \\const hidden = (n: number) => n;
        \\function useHidden(hidden: (n: number) => number) { return hidden(1); }
        \\const { part } = { part: 1 };
        \\const usesPart = () => part;
        \\const usesUsesPart = () => usesPart();
        \\function useParts() { return usesUsesPart(); }
        \\let later = (n: number) => n;
        \\function useLater() { return later(1); }
        \\const { taken } = { taken: 1 };
        \\const again = (n: number) => n;
        \\function useAgain() { const [again] = [1]; return again; }
    ;
    var graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "consts.ts", src);
    defer graph.deinit();
    const mod = &graph.modules.items[0];
    var functions: std.ArrayListUnmanaged(u8) = .empty;
    defer functions.deinit(testing.allocator);
    for (hir_mod.blockStmts(&mod.hir, mod.root)) |statement| {
        if (mod.hir.kindOf(statement) != .fn_decl) continue;
        const name = Collector.text(mod, hir_mod.fnDeclOf(&mod.hir, statement).name).?;
        if (std.mem.startsWith(u8, name, "use") or std.mem.eql(u8, name, "run")) continue;
        try functions.appendSlice(testing.allocator, name);
        try functions.append(testing.allocator, ' ');
    }
    try testing.expectEqualStrings("twice shout factorial late typed ", functions.items);
}
