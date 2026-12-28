//! TypeId → TS-source renderer.
//!
//! Produces a TS-shaped string from an interned TypeId. Used by the
//! LSP for hover/completion display, by the .d.ts emitter when a
//! function lacks a return-type annotation (so the inferred type
//! still shows up in the declaration file), and by tooling that
//! wants a human-readable type string.
//!
//! Output mirrors how `tsc` formats types — `string`, `(a: T) => U`,
//! `{ x: number; y: string }`, `A | B`, etc. Recursion is depth-
//! capped so cyclic / deeply-nested types degrade to `…` rather than
//! recursing forever.

const std = @import("std");
const string_interner = @import("string_interner");
const types = @import("types.zig");
const interner_mod = @import("interner.zig");
const number_literal = @import("number_literal.zig");

pub const RenderError = error{ OutOfMemory, CyclicStructure };

const max_depth: u32 = 8;

const RenderContext = struct {
    stack: std.ArrayListUnmanaged(types.TypeId) = .empty,

    fn deinit(self: *RenderContext, gpa: std.mem.Allocator) void {
        self.stack.deinit(gpa);
    }

    fn contains(self: *const RenderContext, id: types.TypeId) bool {
        for (self.stack.items) |seen| {
            if (seen == id) return true;
        }
        return false;
    }
};

/// Render `id` into a freshly allocated string the caller owns.
pub fn renderType(
    gpa: std.mem.Allocator,
    ti: *const interner_mod.Interner,
    sint: *const string_interner.Interner,
    id: types.TypeId,
) RenderError![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    var ctx: RenderContext = .{};
    defer ctx.deinit(gpa);
    try renderTypeIntoCtx(&buf, gpa, ti, sint, id, 0, &ctx);
    return buf.toOwnedSlice(gpa);
}

/// Escape a string-literal payload for diagnostic display so that
/// control characters mirror tsc's `getLiteralText` output. tsc maps
/// CR/LF/tab/etc. to their `\x` escape sequences and leaves other
/// printable characters untouched; without this, an interned literal
/// containing a real newline (e.g. from a template-string source)
/// would render as `'AB
/// C'` instead of the `'AB\nC'` tsc emits. Backslashes are passed
/// through unchanged because some upstream-aligned lowering paths
/// intern source-form literal-type text where the `\r` / `\n` escapes
/// are still literal `\` + letter sequences — re-escaping them here
/// would double them and break the
/// `stringLiteralTypesWithTemplateStrings02` baseline.
fn appendEscapedStringLiteral(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    s: []const u8,
) RenderError!void {
    for (s) |c| {
        switch (c) {
            '\n' => try buf.appendSlice(gpa, "\\n"),
            '\r' => try buf.appendSlice(gpa, "\\r"),
            '\t' => try buf.appendSlice(gpa, "\\t"),
            8 => try buf.appendSlice(gpa, "\\b"),
            12 => try buf.appendSlice(gpa, "\\f"),
            11 => try buf.appendSlice(gpa, "\\v"),
            0 => try buf.appendSlice(gpa, "\\0"),
            '"' => try buf.appendSlice(gpa, "\\\""),
            else => try buf.append(gpa, c),
        }
    }
}

fn isSimpleIdent(name: []const u8) bool {
    if (name.len == 0) return false;
    const c0 = name[0];
    if (!((c0 >= 'a' and c0 <= 'z') or (c0 >= 'A' and c0 <= 'Z') or c0 == '_' or c0 == '$')) return false;
    for (name[1..]) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '$')) return false;
    }
    return true;
}

/// Append the TS source representation of `id` to `buf`.
pub fn renderTypeInto(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    ti: *const interner_mod.Interner,
    sint: *const string_interner.Interner,
    id: types.TypeId,
    depth: u32,
) RenderError!void {
    var ctx: RenderContext = .{};
    defer ctx.deinit(gpa);
    try renderTypeIntoCtx(buf, gpa, ti, sint, id, depth, &ctx);
}

fn renderTypeIntoCtx(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    ti: *const interner_mod.Interner,
    sint: *const string_interner.Interner,
    id: types.TypeId,
    depth: u32,
    ctx: *RenderContext,
) RenderError!void {
    if (depth > max_depth) {
        try buf.appendSlice(gpa, "…");
        return;
    }
    const flags = ti.pool.flagsOf(id);
    const tracks_children = flags.is_object_type or flags.is_signature or flags.is_union or flags.is_intersection or
        flags.is_tuple or flags.is_conditional or flags.is_mapped or flags.is_indexed_access or
        flags.is_keyof or flags.is_template_literal or flags.is_string_mapping or
        flags.is_instantiation or flags.is_generic_definition;
    if (tracks_children) {
        if (ctx.contains(id)) return error.CyclicStructure;
        try ctx.stack.append(gpa, id);
    }
    defer {
        if (tracks_children) _ = ctx.stack.pop();
    }
    // Union and intersection flags OR-merge their constituents' flags, so
    // dispatch compound types BEFORE checking `is_literal`, `is_object_type`,
    // `is_signature`, or primitive flags (otherwise a union like `"a" | "b"`
    // or `{ x: number } | null` would index into the wrong payload table!).
    if (flags.is_union) {
        // Render order mirrors tsc: regular members in their
        // interner order first, then `null`, then `undefined`.
        const members = ti.unionMembers(id);
        var first = true;
        var has_null = false;
        var has_undefined = false;
        for (members) |m| {
            const mf = ti.pool.flagsOf(m);
            if (mf.is_null and !mf.is_union and !mf.is_intersection) {
                has_null = true;
                continue;
            }
            if (mf.is_undefined and !mf.is_union and !mf.is_intersection) {
                has_undefined = true;
                continue;
            }
            if (!first) try buf.appendSlice(gpa, " | ");
            const needs_parens = (mf.is_signature and !mf.is_union and !mf.is_intersection);
            if (needs_parens) try buf.append(gpa, '(');
            try renderTypeIntoCtx(buf, gpa, ti, sint, m, depth + 1, ctx);
            if (needs_parens) try buf.append(gpa, ')');
            first = false;
        }
        if (has_null) {
            if (!first) try buf.appendSlice(gpa, " | ");
            try buf.appendSlice(gpa, "null");
            first = false;
        }
        if (has_undefined) {
            if (!first) try buf.appendSlice(gpa, " | ");
            try buf.appendSlice(gpa, "undefined");
        }
        return;
    }
    if (flags.is_intersection) {
        const members = ti.intersectionMembers(id);
        for (members, 0..) |m, i| {
            if (i > 0) try buf.appendSlice(gpa, " & ");
            const mf = ti.pool.flagsOf(m);
            const needs_parens = mf.is_union or (mf.is_signature and !mf.is_intersection);
            if (needs_parens) try buf.append(gpa, '(');
            try renderTypeIntoCtx(buf, gpa, ti, sint, m, depth + 1, ctx);
            if (needs_parens) try buf.append(gpa, ')');
        }
        return;
    }
    if (flags.is_any) return buf.appendSlice(gpa, "any");
    if (flags.is_unknown) return buf.appendSlice(gpa, "unknown");
    if (flags.is_never) return buf.appendSlice(gpa, "never");
    if (flags.is_void) return buf.appendSlice(gpa, "void");
    if (flags.is_null) return buf.appendSlice(gpa, "null");
    if (flags.is_undefined) return buf.appendSlice(gpa, "undefined");
    if (flags.is_literal) {
        // Enum-member literals (`Choice.Yes`) display by their
        // qualified name, not their underlying value — matching tsc's
        // node-builder which renders an enum-literal type as
        // `Enum.Member`.
        if (flags.is_enum_literal) {
            if (ti.enumLiteralInfo(id)) |info| {
                try buf.appendSlice(gpa, sint.get(info.enum_name));
                try buf.append(gpa, '.');
                try buf.appendSlice(gpa, sint.get(info.member_name));
                return;
            }
        }
        const lit = ti.literalOf(id);
        switch (lit) {
            .string_lit => |sid| {
                try buf.append(gpa, '"');
                try appendEscapedStringLiteral(buf, gpa, sint.get(sid));
                try buf.append(gpa, '"');
            },
            .number_lit => |bits| {
                const v: f64 = @bitCast(bits);
                var nbuf: [64]u8 = undefined;
                const formatted = number_literal.format(&nbuf, v) catch "NaN";
                try buf.appendSlice(gpa, formatted);
            },
            .boolean_lit => |b| try buf.appendSlice(gpa, if (b) "true" else "false"),
            .symbol_lit => try buf.appendSlice(gpa, "unique symbol"),
            .bigint_lit => |sid| {
                try buf.appendSlice(gpa, sint.get(sid));
                try buf.append(gpa, 'n');
            },
        }
        return;
    }
    if (flags.is_object_type) {
        const payload = ti.pool.object_type_payloads.items[ti.pool.payloadOf(id)];
        const members = ti.pool.object_member_pool.items[payload.members_start .. payload.members_start + payload.members_len];
        try buf.appendSlice(gpa, "{ ");
        var emitted_any = false;
        for (members) |m| {
            if (emitted_any) try buf.appendSlice(gpa, "; ");
            emitted_any = true;
            const member_name = sint.get(m.name);
            // `__call` / `__construct` are the internal member names used
            // for an object type's call/construct signatures. tsc renders
            // them as anonymous signatures (`(x: number): number`,
            // `new (x: number): C`) with no member name. Without this the
            // internal `__call` token leaks into TS2322/TS2345 prose.
            const is_call_sig = std.mem.eql(u8, member_name, "__call");
            const is_construct_sig = std.mem.eql(u8, member_name, "__construct");
            if ((is_call_sig or is_construct_sig) and ti.isSignature(m.type)) {
                const sig_payload = ti.pool.signature_payloads.items[ti.pool.payloadOf(m.type)];
                if (sig_payload.is_abstract_construct) try buf.appendSlice(gpa, "abstract ");
                if (is_construct_sig or sig_payload.is_construct) try buf.appendSlice(gpa, "new ");
                try buf.append(gpa, '(');
                var param_emitted = false;
                if (sig_payload.has_this_type and sig_payload.this_type != types.Primitive.none) {
                    try buf.appendSlice(gpa, "this: ");
                    try renderTypeIntoCtx(buf, gpa, ti, sint, sig_payload.this_type, depth + 1, ctx);
                    param_emitted = true;
                }
                const sig_params = ti.signatureParams(m.type);
                for (sig_params) |p| {
                    if (param_emitted) try buf.appendSlice(gpa, ", ");
                    try renderTypeIntoCtx(buf, gpa, ti, sint, p, depth + 1, ctx);
                    param_emitted = true;
                }
                try buf.appendSlice(gpa, "): ");
                if (ti.signatureReturn(m.type)) |ret| {
                    try renderTypeIntoCtx(buf, gpa, ti, sint, ret, depth + 1, ctx);
                } else {
                    try buf.appendSlice(gpa, "void");
                }
                continue;
            }
            if (m.is_readonly and !m.is_namespace_export) try buf.appendSlice(gpa, "readonly ");
            if (m.key_type != types.Primitive.none) {
                try buf.append(gpa, '[');
                try buf.appendSlice(gpa, member_name);
                try buf.append(gpa, ']');
            } else if (isSimpleIdent(member_name)) {
                try buf.appendSlice(gpa, member_name);
            } else {
                try buf.append(gpa, '"');
                try appendEscapedStringLiteral(buf, gpa, member_name);
                try buf.append(gpa, '"');
            }
            if (m.is_optional) try buf.append(gpa, '?');
            // Render method-shorthand members as `name(params): ret`
            // so error messages mirror upstream tsc — `{ f(): void }`
            // stays in that shape instead of widening to property
            // form `{ f: () => void }`.
            if (m.is_method and ti.isSignature(m.type)) {
                const sig_payload = ti.pool.signature_payloads.items[ti.pool.payloadOf(m.type)];
                try buf.append(gpa, '(');
                var param_emitted = false;
                if (sig_payload.has_this_type and sig_payload.this_type != types.Primitive.none) {
                    try buf.appendSlice(gpa, "this: ");
                    try renderTypeIntoCtx(buf, gpa, ti, sint, sig_payload.this_type, depth + 1, ctx);
                    param_emitted = true;
                }
                const sig_params = ti.signatureParams(m.type);
                for (sig_params) |p| {
                    if (param_emitted) try buf.appendSlice(gpa, ", ");
                    try renderTypeIntoCtx(buf, gpa, ti, sint, p, depth + 1, ctx);
                    param_emitted = true;
                }
                try buf.appendSlice(gpa, "): ");
                if (ti.signatureReturn(m.type)) |ret| {
                    try renderTypeIntoCtx(buf, gpa, ti, sint, ret, depth + 1, ctx);
                } else {
                    try buf.appendSlice(gpa, "void");
                }
            } else {
                try buf.appendSlice(gpa, ": ");
                try renderTypeIntoCtx(buf, gpa, ti, sint, m.type, depth + 1, ctx);
            }
        }
        const str_idx = ti.objectStringIndex(id);
        if (str_idx != types.Primitive.none) {
            if (emitted_any) try buf.appendSlice(gpa, "; ");
            emitted_any = true;
            try buf.appendSlice(gpa, "[x: string]: ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, str_idx, depth + 1, ctx);
        }
        const num_idx = ti.objectNumberIndex(id);
        if (num_idx != types.Primitive.none) {
            if (emitted_any) try buf.appendSlice(gpa, "; ");
            emitted_any = true;
            try buf.appendSlice(gpa, "[x: number]: ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, num_idx, depth + 1, ctx);
        }
        const sym_idx = ti.objectSymbolIndex(id);
        if (sym_idx != types.Primitive.none) {
            if (emitted_any) try buf.appendSlice(gpa, "; ");
            try buf.appendSlice(gpa, "[x: symbol]: ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, sym_idx, depth + 1, ctx);
        }
        try buf.appendSlice(gpa, " }");
        return;
    }
    if (flags.is_signature) {
        const sig_payload = ti.pool.signature_payloads.items[ti.pool.payloadOf(id)];
        if (sig_payload.is_abstract_construct) try buf.appendSlice(gpa, "abstract ");
        if (sig_payload.is_construct) try buf.appendSlice(gpa, "new ");
        try buf.append(gpa, '(');
        var param_emitted = false;
        if (sig_payload.has_this_type and sig_payload.this_type != types.Primitive.none) {
            try buf.appendSlice(gpa, "this: ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, sig_payload.this_type, depth + 1, ctx);
            param_emitted = true;
        }
        const params = ti.signatureParams(id);
        for (params) |p| {
            if (param_emitted) try buf.appendSlice(gpa, ", ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, p, depth + 1, ctx);
            param_emitted = true;
        }
        try buf.appendSlice(gpa, ") => ");
        if (ti.signatureReturn(id)) |ret| {
            try renderTypeIntoCtx(buf, gpa, ti, sint, ret, depth + 1, ctx);
        } else {
            try buf.appendSlice(gpa, "void");
        }
        return;
    }
    if (flags.is_tuple) {
        const pi = ti.pool.payloadOf(id);
        if (pi < ti.pool.tuple_payloads.items.len) {
            const tp = ti.pool.tuple_payloads.items[pi];
            const elems = ti.pool.tuple_element_pool.items[tp.elements_start .. tp.elements_start + tp.elements_len];
            try buf.append(gpa, '[');
            for (elems, 0..) |e, i| {
                if (i > 0) try buf.appendSlice(gpa, ", ");
                if (e.is_rest) try buf.appendSlice(gpa, "...");
                try renderTypeIntoCtx(buf, gpa, ti, sint, e.type, depth + 1, ctx);
                if (e.is_optional) try buf.append(gpa, '?');
            }
            try buf.append(gpa, ']');
            return;
        }
    }
    if (flags.is_keyof) {
        const pi = ti.pool.payloadOf(id);
        if (pi < ti.pool.keyof_payloads.items.len) {
            try buf.appendSlice(gpa, "keyof ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, ti.pool.keyof_payloads.items[pi].operand, depth + 1, ctx);
            return;
        }
    }
    if (flags.is_indexed_access) {
        const pi = ti.pool.payloadOf(id);
        if (pi < ti.pool.indexed_access_payloads.items.len) {
            const ia = ti.pool.indexed_access_payloads.items[pi];
            try renderTypeIntoCtx(buf, gpa, ti, sint, ia.object, depth + 1, ctx);
            try buf.append(gpa, '[');
            try renderTypeIntoCtx(buf, gpa, ti, sint, ia.index, depth + 1, ctx);
            try buf.append(gpa, ']');
            return;
        }
    }
    if (flags.is_conditional) {
        if (ti.conditionalPayloadOrNull(id)) |c| {
            try renderTypeIntoCtx(buf, gpa, ti, sint, c.check_type, depth + 1, ctx);
            try buf.appendSlice(gpa, " extends ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, c.extends_type, depth + 1, ctx);
            try buf.appendSlice(gpa, " ? ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, c.true_branch, depth + 1, ctx);
            try buf.appendSlice(gpa, " : ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, c.false_branch, depth + 1, ctx);
            return;
        }
    }
    if (flags.is_mapped) {
        if (ti.mappedPayloadOrNull(id)) |m| {
            try buf.appendSlice(gpa, "{ ");
            if (m.readonly == .add) try buf.appendSlice(gpa, "readonly ") else if (m.readonly == .remove) try buf.appendSlice(gpa, "-readonly ");
            try buf.append(gpa, '[');
            if (m.key_parameter != types.Primitive.none and ti.pool.flagsOf(m.key_parameter).is_type_parameter) {
                const kp = ti.pool.type_parameter_payloads.items[ti.pool.payloadOf(m.key_parameter)];
                try buf.appendSlice(gpa, sint.get(kp.name));
            } else {
                try buf.append(gpa, 'K');
            }
            try buf.appendSlice(gpa, " in ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, m.constraint, depth + 1, ctx);
            try buf.append(gpa, ']');
            if (m.optional == .add) try buf.append(gpa, '?') else if (m.optional == .remove) try buf.appendSlice(gpa, "-?");
            try buf.appendSlice(gpa, ": ");
            try renderTypeIntoCtx(buf, gpa, ti, sint, m.template, depth + 1, ctx);
            try buf.appendSlice(gpa, " }");
            return;
        }
    }
    if (flags.is_template_literal) {
        const texts = ti.templateLiteralTexts(id);
        const tys = ti.templateLiteralTypes(id);
        try buf.append(gpa, '`');
        for (texts, 0..) |tid, i| {
            try buf.appendSlice(gpa, sint.get(tid));
            if (i < tys.len) {
                try buf.appendSlice(gpa, "${");
                try renderTypeIntoCtx(buf, gpa, ti, sint, tys[i], depth + 1, ctx);
                try buf.append(gpa, '}');
            }
        }
        try buf.append(gpa, '`');
        return;
    }
    if (flags.is_string_mapping) {
        const sm = ti.stringMappingPayload(id);
        const name = switch (sm.kind) {
            .uppercase => "Uppercase<",
            .lowercase => "Lowercase<",
            .capitalize => "Capitalize<",
            .uncapitalize => "Uncapitalize<",
        };
        try buf.appendSlice(gpa, name);
        try renderTypeIntoCtx(buf, gpa, ti, sint, sm.inner, depth + 1, ctx);
        try buf.append(gpa, '>');
        return;
    }
    if (flags.is_instantiation) {
        const pi = ti.pool.payloadOf(id);
        if (pi < ti.pool.instantiation_payloads.items.len) {
            const inst = ti.pool.instantiation_payloads.items[pi];
            try renderTypeIntoCtx(buf, gpa, ti, sint, inst.origin, depth + 1, ctx);
            const args = ti.pool.type_arg_pool.items[inst.args_start .. inst.args_start + inst.args_len];
            if (args.len > 0) {
                try buf.append(gpa, '<');
                for (args, 0..) |arg, i| {
                    if (i > 0) try buf.appendSlice(gpa, ", ");
                    try renderTypeIntoCtx(buf, gpa, ti, sint, arg, depth + 1, ctx);
                }
                try buf.append(gpa, '>');
            }
            return;
        }
    }
    if (flags.is_generic_definition) {
        const pi = ti.pool.payloadOf(id);
        if (pi < ti.pool.generic_definition_payloads.items.len) {
            const def = ti.pool.generic_definition_payloads.items[pi];
            if (def.body != types.Primitive.none) {
                try renderTypeIntoCtx(buf, gpa, ti, sint, def.body, depth + 1, ctx);
                return;
            }
        }
    }
    if (flags.is_string) return buf.appendSlice(gpa, "string");
    if (flags.is_number) return buf.appendSlice(gpa, "number");
    if (flags.is_boolean) return buf.appendSlice(gpa, "boolean");
    if (flags.is_bigint) return buf.appendSlice(gpa, "bigint");
    if (flags.is_symbol) return buf.appendSlice(gpa, "symbol");
    if (flags.is_object) return buf.appendSlice(gpa, "object");
    if (flags.is_type_parameter) {
        // Type parameters carry the original name in their payload.
        const tp = ti.pool.type_parameter_payloads.items[ti.pool.payloadOf(id)];
        try buf.appendSlice(gpa, sint.get(tp.name));
        return;
    }
    // Fallthrough — unknown shape, emit `any` so downstream stays
    // syntactically valid.
    try buf.appendSlice(gpa, "any");
}

const T = std.testing;

test "renderType: primitives" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const out = try renderType(T.allocator, &ti, &sint, types.Primitive.string_t);
    defer T.allocator.free(out);
    try T.expectEqualStrings("string", out);
}

test "renderType: union" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const u = try ti.internUnion(&.{ types.Primitive.number_t, types.Primitive.string_t });
    const out = try renderType(T.allocator, &ti, &sint, u);
    defer T.allocator.free(out);
    // Members are sorted by TypeId, so the order is interner-deterministic.
    // Both members must show up, separated by ` | `.
    try T.expect(std.mem.indexOf(u8, out, "number") != null);
    try T.expect(std.mem.indexOf(u8, out, "string") != null);
    try T.expect(std.mem.indexOf(u8, out, " | ") != null);
}

test "renderType: enum-member literal renders as Enum.Member" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const choice = try sint.intern("Choice");
    const yes = try sint.intern("Yes");
    const t = try ti.internEnumNumberLiteral(0, choice, yes);
    const out = try renderType(T.allocator, &ti, &sint, t);
    defer T.allocator.free(out);
    try T.expectEqualStrings("Choice.Yes", out);

    // A string-valued enum member renders the same qualified way,
    // never the raw string value.
    const dir = try sint.intern("Direction");
    const up = try sint.intern("Up");
    const up_val = try sint.intern("UP");
    const st = try ti.internEnumStringLiteral(up_val, dir, up);
    const out2 = try renderType(T.allocator, &ti, &sint, st);
    defer T.allocator.free(out2);
    try T.expectEqualStrings("Direction.Up", out2);
}

test "renderType: enum-member literal is distinct from its bare literal" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const choice = try sint.intern("Choice");
    const yes = try sint.intern("Yes");
    const no = try sint.intern("No");
    const bare0 = try ti.internNumberLiteral(0);
    const choice_yes = try ti.internEnumNumberLiteral(0, choice, yes);
    const choice_no = try ti.internEnumNumberLiteral(0, choice, no);
    // `Choice.Yes` is not the same interned type as the bare `0`, even
    // though they share the underlying value, and a sibling member with
    // the same value (`Choice.No = 0`) is also distinct.
    try T.expect(choice_yes != bare0);
    try T.expect(choice_yes != choice_no);
    try T.expect(ti.isEnumLiteral(choice_yes));
    try T.expect(!ti.isEnumLiteral(bare0));
    // The same member accessed twice collapses to one id (tsc's
    // `enumLiteralTypes` cache keyed on enum + value).
    const choice_yes_again = try ti.internEnumNumberLiteral(0, choice, yes);
    try T.expectEqual(choice_yes, choice_yes_again);
}

test "renderType: union renders undefined and null after non-nullish members" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const u = try ti.internUnion(&.{ types.Primitive.undefined_t, types.Primitive.number_t });
    const out = try renderType(T.allocator, &ti, &sint, u);
    defer T.allocator.free(out);
    try T.expectEqualStrings("number | undefined", out);

    const u_nu = try ti.internUnion(&.{ types.Primitive.null_t, types.Primitive.undefined_t, types.Primitive.string_t });
    const out2 = try renderType(T.allocator, &ti, &sint, u_nu);
    defer T.allocator.free(out2);
    try T.expectEqualStrings("string | null | undefined", out2);
}

test "renderType: object with method-shorthand member" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const sig = try ti.internSignature(&.{}, types.Primitive.void_t, false);
    const f_name = try sint.intern("f");
    const obj = try ti.internObjectType(&.{
        .{ .name = f_name, .type = sig, .is_optional = false, .is_readonly = false, .is_method = true },
    });
    const out = try renderType(T.allocator, &ti, &sint, obj);
    defer T.allocator.free(out);
    try T.expectEqualStrings("{ f(): void }", out);
}

test "renderType: __call/__construct members render as anonymous signatures" {
    // The internal `__call` / `__construct` member names must not leak
    // into user-facing prose; tsc renders them as `(params): ret` and
    // `new (params): ret`. Mirrors functionLiterals.ts where the
    // overloaded call-signature object type appears in TS2322 prose.
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const call_sig = try ti.internSignature(&.{types.Primitive.number_t}, types.Primitive.number_t, false);
    const call_name = try sint.intern("__call");
    const obj = try ti.internObjectType(&.{
        .{ .name = call_name, .type = call_sig, .is_optional = false, .is_readonly = false, .is_method = true },
    });
    const out = try renderType(T.allocator, &ti, &sint, obj);
    defer T.allocator.free(out);
    try T.expectEqualStrings("{ (number): number }", out);

    const ctor_sig = try ti.internSignature(&.{}, types.Primitive.void_t, false);
    const ctor_name = try sint.intern("__construct");
    const ctor_obj = try ti.internObjectType(&.{
        .{ .name = ctor_name, .type = ctor_sig, .is_optional = false, .is_readonly = false, .is_method = true },
    });
    const out2 = try renderType(T.allocator, &ti, &sint, ctor_obj);
    defer T.allocator.free(out2);
    try T.expectEqualStrings("{ new (): void }", out2);
}

test "renderType: object with property-form function member stays arrow" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const sig = try ti.internSignature(&.{}, types.Primitive.void_t, false);
    const f_name = try sint.intern("f");
    const obj = try ti.internObjectType(&.{
        .{ .name = f_name, .type = sig, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const out = try renderType(T.allocator, &ti, &sint, obj);
    defer T.allocator.free(out);
    try T.expectEqualStrings("{ f: () => void }", out);
}

test "renderType: cyclic anonymous object reports TS5088-class failure" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const next_name = try sint.intern("next");
    const obj = try ti.internObjectType(&.{
        .{ .name = next_name, .type = types.Primitive.none, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const payload = ti.pool.object_type_payloads.items[ti.pool.payloadOf(obj)];
    ti.pool.object_member_pool.items[payload.members_start].type = obj;
    try T.expectError(error.CyclicStructure, renderType(T.allocator, &ti, &sint, obj));
}

test "renderType: string literal with control chars escapes like tsc" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    // A literal payload whose raw interned text contains a real
    // newline must render with `\n` rather than the bare control
    // character — otherwise TS2322 prose breaks across multiple
    // diagnostic lines. Mirrors
    // `stringLiteralTypesWithTemplateStrings02.ts(1,5)`.
    const sid = try sint.intern("AB\nC");
    const lit = try ti.internStringLiteral(sid);
    const out = try renderType(T.allocator, &ti, &sint, lit);
    defer T.allocator.free(out);
    try T.expectEqualStrings("\"AB\\nC\"", out);

    const sid2 = try sint.intern("AB\r\nC");
    const lit2 = try ti.internStringLiteral(sid2);
    const out2 = try renderType(T.allocator, &ti, &sint, lit2);
    defer T.allocator.free(out2);
    try T.expectEqualStrings("\"AB\\r\\nC\"", out2);
}

test "renderType: signature" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    const sig = try ti.internSignature(
        &.{ types.Primitive.number_t, types.Primitive.string_t },
        types.Primitive.boolean_t,
        false,
    );
    const out = try renderType(T.allocator, &ti, &sint, sig);
    defer T.allocator.free(out);
    try T.expectEqualStrings("(number, string) => boolean", out);
}

test "renderType: union of literals and parenthesized signatures/unions" {
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();

    const s_a = try ti.internStringLiteral(try sint.intern("a"));
    const s_b = try ti.internStringLiteral(try sint.intern("b"));
    const u_lits = try ti.internUnion(&.{ s_a, s_b });
    const out_lits = try renderType(T.allocator, &ti, &sint, u_lits);
    defer T.allocator.free(out_lits);
    try T.expectEqualStrings("\"a\" | \"b\"", out_lits);

    const sig = try ti.internSignature(&.{}, types.Primitive.void_t, false);
    const sig_or_null = try ti.internUnion(&.{ sig, types.Primitive.null_t });
    const out_sig = try renderType(T.allocator, &ti, &sint, sig_or_null);
    defer T.allocator.free(out_sig);
    try T.expectEqualStrings("(() => void) | null", out_sig);

    const a_or_b = try ti.internUnion(&.{ types.Primitive.string_t, types.Primitive.number_t });
    const inter = try ti.internIntersection(&.{ a_or_b, types.Primitive.object_t });
    const out_inter = try renderType(T.allocator, &ti, &sint, inter);
    defer T.allocator.free(out_inter);
    try T.expectEqualStrings("object & (string | number)", out_inter);
}
