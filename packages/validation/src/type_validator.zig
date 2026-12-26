//! Type-Driven Runtime Validator Generator for Trust Boundaries (`validate<T>`, #789).
//!
//! Lowers TypeScript HIR type declarations and `validate<T>(x)` / `assertValid<T>(x)`
//! calls into specialized, zero-allocation runtime JavaScript type guards supporting:
//! - Primitives: `string`, `number`, `boolean`, `bigint`, `null`, `undefined`,
//!   `unknown`, `any`, `void`, `never`, `object`
//! - Literal types: string, numeric (positive & negative), boolean
//! - Objects, interfaces, and nested types (with optional `prop?: T` and `readonly`)
//! - Discriminated unions (O(1) tag-dispatch fast path) and general unions (`A | B`)
//! - Intersections (`A & B`)
//! - Arrays (`T[]`, `Array<T>`, `ReadonlyArray<T>`)
//! - Tuples (`[string, number, boolean?]`)
//! - Named recursive and non-recursive `interface` / `type` aliases

const std = @import("std");
const hir_mod = @import("hir");
const Hir = hir_mod.Hir;
const NodeId = hir_mod.NodeId;
const StringInterner = @import("string_interner").Interner;
const ts_lexer = @import("ts_lexer");
const ts_parser = @import("ts_parser");

pub const GeneratorError = error{
    ParseFailed,
    UnknownType,
    UnsupportedType,
    RecursionLimitExceeded,
} || std.mem.Allocator.Error;

const NamedDecl = union(enum) {
    type_alias: NodeId,
    interface_decl: NodeId,
};

pub const GuardGenerator = struct {
    allocator: std.mem.Allocator,
    hir: *const Hir,
    sint: *const StringInterner,
    root: NodeId,
    decls: std.StringHashMap(NamedDecl),
    /// Emitted helper function declarations for recursive named types.
    helpers: std.ArrayList(u8),
    emitted_helpers: std.StringHashMap(void),
    /// Active expansion stack for cycle detection.
    expanding: std.StringHashMap(void),
    temp_counter: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, hir: *const Hir, sint: *const StringInterner, root: NodeId) !GuardGenerator {
        var self = GuardGenerator{
            .allocator = allocator,
            .hir = hir,
            .sint = sint,
            .root = root,
            .decls = std.StringHashMap(NamedDecl).init(allocator),
            .helpers = std.ArrayList(u8).empty,
            .emitted_helpers = std.StringHashMap(void).init(allocator),
            .expanding = std.StringHashMap(void).init(allocator),
        };
        errdefer self.deinit();
        try self.indexTopLevelDecls();
        return self;
    }

    pub fn deinit(self: *GuardGenerator) void {
        self.decls.deinit();
        self.helpers.deinit(self.allocator);
        self.emitted_helpers.deinit();
        self.expanding.deinit();
    }

    fn identText(self: *const GuardGenerator, id: NodeId) ?[]const u8 {
        if (id == hir_mod.none_node_id) return null;
        if (self.hir.kindOf(id) != .identifier) return null;
        return self.sint.get(hir_mod.identifierOf(self.hir, id).name);
    }

    fn indexTopLevelDecls(self: *GuardGenerator) !void {
        const bp = self.hir.block_payloads.items[self.hir.payloads.items[self.root]];
        for (self.hir.childSlice(bp.stmts_start, bp.stmts_len)) |stmt| {
            try self.indexDeclNode(stmt);
        }
    }

    fn indexDeclNode(self: *GuardGenerator, node: NodeId) !void {
        switch (self.hir.kindOf(node)) {
            .type_alias_decl => {
                const ta = hir_mod.typeAliasOf(self.hir, node);
                if (self.identText(ta.name)) |name| {
                    try self.decls.put(name, .{ .type_alias = ta.aliased });
                }
            },
            .interface_decl => {
                const iface = hir_mod.interfaceOf(self.hir, node);
                if (self.identText(iface.name)) |name| {
                    try self.decls.put(name, .{ .interface_decl = node });
                }
            },
            .export_decl => {
                const ep = hir_mod.exportOf(self.hir, node);
                if (ep.decl != hir_mod.none_node_id) {
                    try self.indexDeclNode(ep.decl);
                }
            },
            else => {},
        }
    }

    fn nextVar(self: *GuardGenerator, buf: *[24]u8) []const u8 {
        const n = self.temp_counter;
        self.temp_counter += 1;
        return std.fmt.bufPrint(buf, "_v{d}", .{n}) catch "_v";
    }

    /// Generate a standalone JS predicate function `function is_<Name>(v) { return ...; }`
    /// for a named `type` or `interface` declared in the parsed HIR.
    pub fn emitNamedValidator(self: *GuardGenerator, type_name: []const u8) GeneratorError![]u8 {
        const decl = self.decls.get(type_name) orelse return error.UnknownType;
        var expr = std.ArrayList(u8).empty;
        defer expr.deinit(self.allocator);

        switch (decl) {
            .type_alias => |aliased| try self.emitCheckExpr(&expr, aliased, "v", 0),
            .interface_decl => |iface_id| try self.emitInterfaceCheck(&expr, iface_id, "v", 0),
        }

        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.allocator);
        if (self.helpers.items.len > 0) {
            try out.appendSlice(self.allocator, self.helpers.items);
        }
        try out.print(self.allocator, "function validate_{s}(v) {{ return {s}; }}\n", .{ type_name, expr.items });
        return out.toOwnedSlice(self.allocator);
    }

    /// Generate an inline JS boolean expression checking `value_expr` against `type_node`.
    pub fn emitGuardForTypeNode(self: *GuardGenerator, type_node: NodeId, value_expr: []const u8) GeneratorError![]u8 {
        var expr = std.ArrayList(u8).empty;
        defer expr.deinit(self.allocator);
        try self.emitCheckExpr(&expr, type_node, value_expr, 0);
        return expr.toOwnedSlice(self.allocator);
    }

    /// Rewrite all `validate<T>(arg)` and `assertValid<T>(arg)` call expressions in `source`
    /// into specialized inline runtime guards.
    pub fn lowerValidateCalls(allocator: std.mem.Allocator, source: []const u8) GeneratorError![]u8 {
        var sint = StringInterner.init(allocator) catch return error.OutOfMemory;
        defer sint.deinit();
        var hir = try Hir.init(allocator);
        defer hir.deinit();

        var scanner = ts_lexer.Scanner.init(allocator, source);
        defer scanner.deinit(allocator);
        var tokens = scanner.tokenize(allocator) catch return error.ParseFailed;
        defer tokens.deinit(allocator);

        var parser = ts_parser.Parser.init(allocator, &hir, &sint, source, tokens.items);
        defer parser.deinit();
        const root = parser.parseSourceFile() catch return error.ParseFailed;
        if (parser.diagnostics.items.len > 0) return error.ParseFailed;

        var gen = try GuardGenerator.init(allocator, &hir, &sint, root);
        defer gen.deinit();

        const Replacement = struct {
            start: u32,
            end: u32,
            text: []u8,
        };
        var replacements = std.ArrayList(Replacement).empty;
        defer {
            for (replacements.items) |r| allocator.free(r.text);
            replacements.deinit(allocator);
        }

        const total_nodes = hir.nodeCount();
        var id: NodeId = 1;
        while (id < total_nodes) : (id += 1) {
            if (hir.kindOf(id) != .call_expr) continue;
            const cp = hir_mod.callOf(&hir, id);
            const cname = gen.identText(cp.callee) orelse continue;
            const is_validate = std.mem.eql(u8, cname, "validate");
            const is_assert = std.mem.eql(u8, cname, "assertValid");
            if (!is_validate and !is_assert) continue;

            const targs = hir_mod.callTypeArgs(&hir, id);
            const args = hir_mod.callArgs(&hir, id);
            if (targs.len != 1 or args.len != 1) continue;

            const arg_span = hir.spanOf(args[0]);
            const arg_src = source[arg_span.start..arg_span.end];
            const guard = try gen.emitGuardForTypeNode(targs[0], "_v");
            defer allocator.free(guard);

            const call_span = hir.spanOf(id);
            const lowered = if (is_validate)
                try std.fmt.allocPrint(allocator, "((_v) => ({s}))({s})", .{ guard, arg_src })
            else
                try std.fmt.allocPrint(allocator, "((_v) => {{ if (!({s})) throw new TypeError(\"Validation failed for trust boundary\"); return _v; }})({s})", .{ guard, arg_src });
            errdefer allocator.free(lowered);

            try replacements.append(allocator, .{
                .start = call_span.start,
                .end = call_span.end,
                .text = lowered,
            });
        }

        // Sort replacements by start offset ascending.
        std.mem.sort(Replacement, replacements.items, {}, struct {
            fn lessThan(_: void, a: Replacement, b: Replacement) bool {
                return a.start < b.start;
            }
        }.lessThan);

        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        if (gen.helpers.items.len > 0) {
            try out.appendSlice(allocator, gen.helpers.items);
        }
        var cursor: usize = 0;
        for (replacements.items) |r| {
            if (r.start < cursor) continue;
            try out.appendSlice(allocator, source[cursor..r.start]);
            try out.appendSlice(allocator, r.text);
            cursor = r.end;
        }
        try out.appendSlice(allocator, source[cursor..]);
        return out.toOwnedSlice(allocator);
    }

    fn emitCheckExpr(self: *GuardGenerator, out: *std.ArrayList(u8), type_node: NodeId, val: []const u8, depth: usize) GeneratorError!void {
        if (depth > 48) return error.RecursionLimitExceeded;
        if (type_node == hir_mod.none_node_id) {
            try out.appendSlice(self.allocator, "true");
            return;
        }

        switch (self.hir.kindOf(type_node)) {
            .type_ref => try self.emitTypeRefCheck(out, type_node, val, depth),
            .readonly_type => {
                const rp = self.hir.readonly_type_payloads.items[self.hir.payloads.items[type_node]];
                try self.emitCheckExpr(out, rp.operand, val, depth + 1);
            },
            .type_literal => {
                const lp = self.hir.literal_type_payloads.items[self.hir.payloads.items[type_node]];
                try self.emitLiteralTypeCheck(out, lp, val);
            },
            .literal_string => {
                const s = self.sint.get(hir_mod.literalStringOf(self.hir, type_node).value);
                try out.print(self.allocator, "({s} === ", .{val});
                try appendJsString(out, self.allocator, s);
                try out.append(self.allocator, ')');
            },
            .literal_number => {
                const num = hir_mod.literalNumberOf(self.hir, type_node);
                try out.print(self.allocator, "({s} === {d})", .{ val, num });
            },
            .literal_bool => {
                const b = hir_mod.literalBoolOf(self.hir, type_node);
                try out.print(self.allocator, "({s} === {s})", .{ val, if (b) "true" else "false" });
            },
            .literal_null => try out.print(self.allocator, "({s} === null)", .{val}),
            .literal_undefined => try out.print(self.allocator, "({s} === undefined)", .{val}),
            .object_type => try self.emitObjectTypeCheck(out, type_node, val, depth),
            .array_type => {
                const ap = self.hir.array_type_payloads.items[self.hir.payloads.items[type_node]];
                try self.emitArrayCheck(out, ap.element, val, depth);
            },
            .tuple_type => try self.emitTupleCheck(out, type_node, val, depth),
            .union_type => try self.emitUnionCheck(out, type_node, val, depth),
            .intersection_type => try self.emitIntersectionCheck(out, type_node, val, depth),
            .optional_type => {
                const op = self.hir.optional_type_payloads.items[self.hir.payloads.items[type_node]];
                try out.print(self.allocator, "({s} === undefined || ", .{val});
                try self.emitCheckExpr(out, op.operand, val, depth + 1);
                try out.append(self.allocator, ')');
            },
            else => return error.UnsupportedType,
        }
    }

    fn emitLiteralTypeCheck(self: *GuardGenerator, out: *std.ArrayList(u8), lp: hir_mod.LiteralTypePayload, val: []const u8) GeneratorError!void {
        switch (self.hir.kindOf(lp.literal)) {
            .literal_string => {
                const s = self.sint.get(hir_mod.literalStringOf(self.hir, lp.literal).value);
                try out.print(self.allocator, "({s} === ", .{val});
                try appendJsString(out, self.allocator, s);
                try out.append(self.allocator, ')');
            },
            .literal_number => {
                const raw = hir_mod.literalNumberOf(self.hir, lp.literal);
                const num = if (lp.negative) -raw else raw;
                try out.print(self.allocator, "({s} === {d})", .{ val, num });
            },
            .literal_bool => {
                const b = hir_mod.literalBoolOf(self.hir, lp.literal);
                try out.print(self.allocator, "({s} === {s})", .{ val, if (b) "true" else "false" });
            },
            .literal_null => try out.print(self.allocator, "({s} === null)", .{val}),
            else => return error.UnsupportedType,
        }
    }

    fn emitTypeRefCheck(self: *GuardGenerator, out: *std.ArrayList(u8), type_node: NodeId, val: []const u8, depth: usize) GeneratorError!void {
        const tr = hir_mod.typeRefOf(self.hir, type_node);
        const name = self.sint.get(tr.name);
        const type_args = self.hir.childSlice(tr.args_start, tr.args_len);

        // Built-in TypeScript primitive & standard generic types
        if (std.mem.eql(u8, name, "string")) {
            try out.print(self.allocator, "(typeof {s} === \"string\")", .{val});
            return;
        }
        if (std.mem.eql(u8, name, "number")) {
            try out.print(self.allocator, "(typeof {s} === \"number\" && Number.isFinite({s}))", .{ val, val });
            return;
        }
        if (std.mem.eql(u8, name, "boolean")) {
            try out.print(self.allocator, "(typeof {s} === \"boolean\")", .{val});
            return;
        }
        if (std.mem.eql(u8, name, "bigint")) {
            try out.print(self.allocator, "(typeof {s} === \"bigint\")", .{val});
            return;
        }
        if (std.mem.eql(u8, name, "null")) {
            try out.print(self.allocator, "({s} === null)", .{val});
            return;
        }
        if (std.mem.eql(u8, name, "undefined") or std.mem.eql(u8, name, "void")) {
            try out.print(self.allocator, "({s} === undefined)", .{val});
            return;
        }
        if (std.mem.eql(u8, name, "unknown") or std.mem.eql(u8, name, "any")) {
            try out.appendSlice(self.allocator, "true");
            return;
        }
        if (std.mem.eql(u8, name, "never")) {
            try out.appendSlice(self.allocator, "false");
            return;
        }
        if (std.mem.eql(u8, name, "object")) {
            try out.print(self.allocator, "(typeof {s} === \"object\" && {s} !== null)", .{ val, val });
            return;
        }
        if ((std.mem.eql(u8, name, "Array") or std.mem.eql(u8, name, "ReadonlyArray")) and type_args.len == 1) {
            try self.emitArrayCheck(out, type_args[0], val, depth);
            return;
        }
        if (std.mem.eql(u8, name, "Record") and type_args.len == 2) {
            var key_buf: [24]u8 = undefined;
            var val_buf: [24]u8 = undefined;
            const kv = self.nextVar(&key_buf);
            const vv = self.nextVar(&val_buf);
            try out.print(self.allocator, "(typeof {s} === \"object\" && {s} !== null && !Array.isArray({s}) && Object.entries({s}).every(([{s}, {s}]) => (", .{ val, val, val, val, kv, vv });
            try self.emitCheckExpr(out, type_args[0], kv, depth + 1);
            try out.appendSlice(self.allocator, " && ");
            try self.emitCheckExpr(out, type_args[1], vv, depth + 1);
            try out.appendSlice(self.allocator, ")))");
            return;
        }

        // User-declared `type` alias or `interface`
        const decl = self.decls.get(name) orelse return error.UnknownType;
        if (self.expanding.contains(name)) {
            // Recursive self-reference -> emit a named helper function once and call it!
            try self.ensureHelperFunction(name, decl);
            try out.print(self.allocator, "__home_is_{s}({s})", .{ name, val });
            return;
        }

        try self.expanding.put(name, {});
        defer _ = self.expanding.remove(name);

        switch (decl) {
            .type_alias => |aliased| try self.emitCheckExpr(out, aliased, val, depth + 1),
            .interface_decl => |iface_id| try self.emitInterfaceCheck(out, iface_id, val, depth + 1),
        }
    }

    fn ensureHelperFunction(self: *GuardGenerator, name: []const u8, decl: NamedDecl) GeneratorError!void {
        if (self.emitted_helpers.contains(name)) return;
        try self.emitted_helpers.put(name, {});
        var body = std.ArrayList(u8).empty;
        defer body.deinit(self.allocator);
        switch (decl) {
            .type_alias => |aliased| try self.emitCheckExpr(&body, aliased, "v", 0),
            .interface_decl => |iface_id| try self.emitInterfaceCheck(&body, iface_id, "v", 0),
        }
        try self.helpers.print(self.allocator, "function __home_is_{s}(v) {{ return {s}; }}\n", .{ name, body.items });
    }

    fn emitInterfaceCheck(self: *GuardGenerator, out: *std.ArrayList(u8), iface_id: NodeId, val: []const u8, depth: usize) GeneratorError!void {
        const members = hir_mod.interfaceMembers(self.hir, iface_id);
        const extends_list = hir_mod.interfaceExtends(self.hir, iface_id);
        try out.print(self.allocator, "(typeof {s} === \"object\" && {s} !== null && !Array.isArray({s})", .{ val, val, val });
        for (extends_list) |parent_ref| {
            try out.appendSlice(self.allocator, " && ");
            try self.emitCheckExpr(out, parent_ref, val, depth + 1);
        }
        try self.emitMemberListChecks(out, members, val, depth);
        try out.append(self.allocator, ')');
    }

    fn emitObjectTypeCheck(self: *GuardGenerator, out: *std.ArrayList(u8), obj_id: NodeId, val: []const u8, depth: usize) GeneratorError!void {
        const op = self.hir.object_type_payloads.items[self.hir.payloads.items[obj_id]];
        const members = self.hir.childSlice(op.members_start, op.members_len);
        try out.print(self.allocator, "(typeof {s} === \"object\" && {s} !== null && !Array.isArray({s})", .{ val, val, val });
        try self.emitMemberListChecks(out, members, val, depth);
        try out.append(self.allocator, ')');
    }

    fn appendJsEscapedString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
        try out.append(allocator, '"');
        for (s) |c| {
            switch (c) {
                '"' => try out.appendSlice(allocator, "\\\""),
                '\\' => try out.appendSlice(allocator, "\\\\"),
                '\n' => try out.appendSlice(allocator, "\\n"),
                '\r' => try out.appendSlice(allocator, "\\r"),
                '\t' => try out.appendSlice(allocator, "\\t"),
                else => if (c < 0x20) {
                    try out.print(allocator, "\\u{x:0>4}", .{c});
                } else {
                    try out.append(allocator, c);
                },
            }
        }
        try out.append(allocator, '"');
    }

    fn emitMemberListChecks(self: *GuardGenerator, out: *std.ArrayList(u8), members: []const NodeId, val: []const u8, depth: usize) GeneratorError!void {
        for (members) |mid| {
            if (self.hir.kindOf(mid) != .interface_member) continue;
            const mp = self.hir.interface_member_payloads.items[self.hir.payloads.items[mid]];
            if (mp.is_method) continue;
            const prop = self.sint.get(mp.name);
            // Always escape property name as a JS string literal and guard
            // with `Object.prototype.hasOwnProperty.call(...)` to prevent JS
            // code injection AND prototype-chain bypass (`toString`, `__proto__`).
            var key_lit = std.ArrayList(u8).empty;
            defer key_lit.deinit(self.allocator);
            try appendJsEscapedString(self.allocator, &key_lit, prop);

            const prop_expr = try std.fmt.allocPrint(self.allocator, "{s}[{s}]", .{ val, key_lit.items });
            defer self.allocator.free(prop_expr);

            if (mp.is_optional) {
                try out.print(self.allocator, " && (!Object.prototype.hasOwnProperty.call({s}, {s}) || {s} === undefined || ", .{ val, key_lit.items, prop_expr });
                try self.emitCheckExpr(out, mp.type_node, prop_expr, depth + 1);
                try out.append(self.allocator, ')');
            } else {
                try out.print(self.allocator, " && Object.prototype.hasOwnProperty.call({s}, {s}) && ", .{ val, key_lit.items });
                try self.emitCheckExpr(out, mp.type_node, prop_expr, depth + 1);
            }
        }
    }

    fn emitArrayCheck(self: *GuardGenerator, out: *std.ArrayList(u8), elem_node: NodeId, val: []const u8, depth: usize) GeneratorError!void {
        var elem_buf: [24]u8 = undefined;
        const ev = self.nextVar(&elem_buf);
        // Fast for-loop avoids `.every()` closure allocation on hot trust boundaries.
        try out.print(self.allocator, "(Array.isArray({s}) && (() => {{ for (let _i = 0; _i < {s}.length; _i++) {{ const {s} = {s}[_i]; if (!(", .{ val, val, ev, val });
        try self.emitCheckExpr(out, elem_node, ev, depth + 1);
        try out.appendSlice(self.allocator, ")) return false; } return true; })())");
    }

    fn emitTupleCheck(self: *GuardGenerator, out: *std.ArrayList(u8), tuple_id: NodeId, val: []const u8, depth: usize) GeneratorError!void {
        const tp = self.hir.tuple_type_payloads.items[self.hir.payloads.items[tuple_id]];
        const elems = self.hir.childSlice(tp.elements_start, tp.elements_len);
        var min_len: usize = 0;
        for (elems) |e| {
            if (self.hir.kindOf(e) != .optional_type) min_len += 1;
        }
        if (min_len == elems.len) {
            try out.print(self.allocator, "(Array.isArray({s}) && {s}.length === {d}", .{ val, val, elems.len });
        } else {
            try out.print(self.allocator, "(Array.isArray({s}) && {s}.length >= {d} && {s}.length <= {d}", .{ val, val, min_len, val, elems.len });
        }
        for (elems, 0..) |e, i| {
            const elem_expr = try std.fmt.allocPrint(self.allocator, "{s}[{d}]", .{ val, i });
            defer self.allocator.free(elem_expr);
            if (self.hir.kindOf(e) == .optional_type) {
                const op = self.hir.optional_type_payloads.items[self.hir.payloads.items[e]];
                try out.print(self.allocator, " && ({s}.length <= {d} || {s} === undefined || ", .{ val, i, elem_expr });
                try self.emitCheckExpr(out, op.operand, elem_expr, depth + 1);
                try out.append(self.allocator, ')');
            } else {
                try out.appendSlice(self.allocator, " && ");
                try self.emitCheckExpr(out, e, elem_expr, depth + 1);
            }
        }
        try out.append(self.allocator, ')');
    }

    /// Resolve a member node down to an object/interface member slice for discriminant analysis.
    fn resolveMembersForDiscriminant(self: *const GuardGenerator, node: NodeId) ?[]const NodeId {
        return self.resolveMembersForDiscriminantDepth(node, 0);
    }

    fn resolveMembersForDiscriminantDepth(self: *const GuardGenerator, node: NodeId, depth: usize) ?[]const NodeId {
        if (depth >= 32) return null;
        return switch (self.hir.kindOf(node)) {
            .object_type => blk: {
                const op = self.hir.object_type_payloads.items[self.hir.payloads.items[node]];
                break :blk self.hir.childSlice(op.members_start, op.members_len);
            },
            .type_ref => blk: {
                const name = self.sint.get(hir_mod.typeRefOf(self.hir, node).name);
                const decl = self.decls.get(name) orelse break :blk null;
                break :blk switch (decl) {
                    .interface_decl => |iid| hir_mod.interfaceMembers(self.hir, iid),
                    .type_alias => |aliased| self.resolveMembersForDiscriminantDepth(aliased, depth + 1),
                };
            },
            else => null,
        };
    }

    fn stringLiteralOfTypeNode(self: *const GuardGenerator, node: NodeId) ?[]const u8 {
        return switch (self.hir.kindOf(node)) {
            .type_literal => blk: {
                const lp = self.hir.literal_type_payloads.items[self.hir.payloads.items[node]];
                if (self.hir.kindOf(lp.literal) == .literal_string) {
                    break :blk self.sint.get(hir_mod.literalStringOf(self.hir, lp.literal).value);
                }
                break :blk null;
            },
            .literal_string => self.sint.get(hir_mod.literalStringOf(self.hir, node).value),
            else => null,
        };
    }

    fn findCommonDiscriminant(self: *const GuardGenerator, members: []const NodeId) ?[]const u8 {
        if (members.len < 2) return null;
        const first_props = self.resolveMembersForDiscriminant(members[0]) orelse return null;
        for (first_props) |pid| {
            if (self.hir.kindOf(pid) != .interface_member) continue;
            const mp = self.hir.interface_member_payloads.items[self.hir.payloads.items[pid]];
            if (mp.is_optional or mp.is_method) continue;
            if (self.stringLiteralOfTypeNode(mp.type_node) == null) continue;
            const candidate = self.sint.get(mp.name);

            var all_have_literal = true;
            for (members[1..]) |other| {
                const other_props = self.resolveMembersForDiscriminant(other) orelse {
                    all_have_literal = false;
                    break;
                };
                var found = false;
                for (other_props) |opid| {
                    if (self.hir.kindOf(opid) != .interface_member) continue;
                    const omp = self.hir.interface_member_payloads.items[self.hir.payloads.items[opid]];
                    if (omp.is_optional or omp.is_method) continue;
                    if (std.mem.eql(u8, self.sint.get(omp.name), candidate) and self.stringLiteralOfTypeNode(omp.type_node) != null) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    all_have_literal = false;
                    break;
                }
            }
            if (all_have_literal) return candidate;
        }
        return null;
    }

    fn emitUnionCheck(self: *GuardGenerator, out: *std.ArrayList(u8), union_id: NodeId, val: []const u8, depth: usize) GeneratorError!void {
        const up = self.hir.union_type_payloads.items[self.hir.payloads.items[union_id]];
        const members = self.hir.childSlice(up.members_start, up.members_len);
        if (members.len == 0) {
            try out.appendSlice(self.allocator, "false");
            return;
        }

        // Fast path: discriminated union -> emit O(1) switch on discriminant tag!
        if (self.findCommonDiscriminant(members)) |disc_key| {
            try out.print(self.allocator, "(typeof {s} === \"object\" && {s} !== null && !Array.isArray({s}) && (() => {{ switch ({s}.{s}) {{ ", .{ val, val, val, val, disc_key });
            for (members) |m| {
                const props = self.resolveMembersForDiscriminant(m).?;
                var tag_lit: []const u8 = "";
                for (props) |pid| {
                    if (self.hir.kindOf(pid) != .interface_member) continue;
                    const mp = self.hir.interface_member_payloads.items[self.hir.payloads.items[pid]];
                    if (std.mem.eql(u8, self.sint.get(mp.name), disc_key)) {
                        tag_lit = self.stringLiteralOfTypeNode(mp.type_node).?;
                        break;
                    }
                }
                try out.appendSlice(self.allocator, "case ");
                try appendJsString(out, self.allocator, tag_lit);
                try out.appendSlice(self.allocator, ": return (true");
                try self.emitMemberListChecks(out, props, val, depth + 1);
                try out.appendSlice(self.allocator, "); ");
            }
            try out.appendSlice(self.allocator, "default: return false; } })())");
            return;
        }

        // General union: short-circuit OR across all variants.
        try out.append(self.allocator, '(');
        for (members, 0..) |m, i| {
            if (i > 0) try out.appendSlice(self.allocator, " || ");
            try self.emitCheckExpr(out, m, val, depth + 1);
        }
        try out.append(self.allocator, ')');
    }

    fn emitIntersectionCheck(self: *GuardGenerator, out: *std.ArrayList(u8), inter_id: NodeId, val: []const u8, depth: usize) GeneratorError!void {
        const ip = self.hir.intersection_type_payloads.items[self.hir.payloads.items[inter_id]];
        const members = self.hir.childSlice(ip.members_start, ip.members_len);
        try out.append(self.allocator, '(');
        for (members, 0..) |m, i| {
            if (i > 0) try out.appendSlice(self.allocator, " && ");
            try self.emitCheckExpr(out, m, val, depth + 1);
        }
        try out.append(self.allocator, ')');
    }
};

fn appendJsString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, ch),
        }
    }
    try out.append(allocator, '"');
}

// ============================================================================
// Tests (#789)
// ============================================================================

test "type_validator #789: lowers validate<T> and assertValid<T> across full fixture matrix and verifies in JS" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const ts_source =
        \\type Role = "admin" | "member" | "guest";
        \\interface Address {
        \\  city: string;
        \\  zip?: string;
        \\}
        \\interface User {
        \\  id: number;
        \\  name: string;
        \\  role: Role;
        \\  active: boolean;
        \\  tags: string[];
        \\  coords: [number, number, string?];
        \\  address: Address;
        \\}
        \\type ApiEvent =
        \\  | { kind: "created"; user: User }
        \\  | { kind: "deleted"; id: number; reason?: string };
        \\type IdOrLabel = number | string;
        \\type NamedEntity = { id: number } & { label: string };
        \\interface TreeNode {
        \\  value: number;
        \\  next?: TreeNode;
        \\}
        \\
        \\function checkAll() {
        \\  const validUser = {
        \\    id: 1, name: "Ada", role: "admin", active: true,
        \\    tags: ["ts", "home"], coords: [10, 20], address: { city: "London" }
        \\  };
        \\  const badUserRole = { ...validUser, role: "superuser" };
        \\  const badUserTuple = { ...validUser, coords: [10, "nope"] };
        \\  const badUserNested = { ...validUser, address: { city: 123 } };
        \\  const badUserMissing = { id: 1, name: "Ada" };
        \\
        \\  const ev1 = { kind: "created", user: validUser };
        \\  const ev2 = { kind: "deleted", id: 9, reason: "cleanup" };
        \\  const badEv = { kind: "deleted", id: "nine" };
        \\  const badEvTag = { kind: "unknown", id: 1 };
        \\
        \\  const results = [
        \\    validate<User>(validUser) === true,
        \\    validate<User>(badUserRole) === false,
        \\    validate<User>(badUserTuple) === false,
        \\    validate<User>(badUserNested) === false,
        \\    validate<User>(badUserMissing) === false,
        \\    validate<User>(null) === false,
        \\    validate<User>([]) === false,
        \\    validate<ApiEvent>(ev1) === true,
        \\    validate<ApiEvent>(ev2) === true,
        \\    validate<ApiEvent>(badEv) === false,
        \\    validate<ApiEvent>(badEvTag) === false,
        \\    validate<IdOrLabel>(42) === true,
        \\    validate<IdOrLabel>("ok") === true,
        \\    validate<IdOrLabel>(true) === false,
        \\    validate<NamedEntity>({ id: 1, label: "x" }) === true,
        \\    validate<NamedEntity>({ id: 1 }) === false,
        \\    validate<TreeNode>({ value: 1, next: { value: 2 } }) === true,
        \\    validate<TreeNode>({ value: 1, next: { value: "bad" } }) === false,
        \\  ];
        \\  const asserted = assertValid<NamedEntity>({ id: 7, label: "ok" });
        \\  if (asserted.id !== 7) throw new Error("assertValid return mismatch");
        \\  let threw = false;
        \\  try { assertValid<NamedEntity>({ id: "bad", label: "ok" }); } catch (e) { threw = e instanceof TypeError; }
        \\  results.push(threw);
        \\  if (results.some((r) => !r)) throw new Error("Matrix failure: " + JSON.stringify(results));
        \\  console.log("VALIDATE_MATRIX_PASS:" + results.length);
        \\}
        \\checkAll();
    ;

    const lowered = try GuardGenerator.lowerValidateCalls(allocator, ts_source);
    defer allocator.free(lowered);

    // Discriminated union ApiEvent must emit O(1) switch dispatch on `.kind`.
    try testing.expect(std.mem.indexOf(u8, lowered, "switch (_v.kind)") != null);
    // Recursive TreeNode must emit helper function `__home_is_TreeNode`.
    try testing.expect(std.mem.indexOf(u8, lowered, "function __home_is_TreeNode(v)") != null);
    // No raw `validate<` or `assertValid<` calls remain.
    try testing.expect(std.mem.indexOf(u8, lowered, "validate<") == null);
    try testing.expect(std.mem.indexOf(u8, lowered, "assertValid<") == null);

    // Execute the lowered TypeScript in Bun/Node to empirically verify all 19 matrix assertions!
    var threaded = std.Io.Threaded.init(allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const tmp_ts = "/tmp/home_789_validate_matrix.ts";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_ts, .data = lowered });
    defer std.Io.Dir.cwd().deleteFile(io, tmp_ts) catch {};

    const run = try std.process.run(allocator, io, .{
        .argv = &.{ "bun", tmp_ts },
    });
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
    try testing.expectEqualStrings("VALIDATE_MATRIX_PASS:19\n", run.stdout);
}
