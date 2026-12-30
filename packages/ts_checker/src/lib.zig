//! Built-in lib types — minimal `lib.d.ts` substitute.
//!
//! TypeScript ships a sizable `lib.es*.d.ts` declaring `String`,
//! `Array<T>`, `Object`, etc. We don't yet parse those files; instead
//! this module hard-codes a small subset of common members so that
//! everyday code (`s.length`, `s.toUpperCase()`, `arr.push(x)`,
//! `Object.keys(o)`) typechecks instead of falling through to `any`.
//!
//! Scope is intentionally small. Anything more elaborate (full
//! generic instantiation of `Array.prototype.map<U>`, the dozens of
//! string methods, regex / iterator types, …) is a follow-up. For
//! now `map` / `flatMap` / `filter` / `forEach` use loose signatures that accept
//! a callback and return `any[]` / `any[]` / `T[]` / `void` respectively. The
//! arity-and-existence check still fires; sharper inference of `U`
//! is deferred until the generic-instantiation work lands here.
//!
//! All types are interned lazily on first use so initialization
//! cost is paid only when checking touches strings/arrays/Object.

const std = @import("std");
const types = @import("types.zig");
const interner_mod = @import("interner.zig");
const string_interner = @import("string_interner");

pub const TypeId = types.TypeId;
pub const StringId = types.StringId;

const array_proto_member_names = std.StaticStringMap(void).initComptime(.{
    .{ "length", {} },
    .{ "toString", {} },
    .{ "toLocaleString", {} },
    .{ "push", {} },
    .{ "pop", {} },
    .{ "map", {} },
    .{ "flatMap", {} },
    .{ "filter", {} },
    .{ "forEach", {} },
    .{ "every", {} },
    .{ "some", {} },
    .{ "includes", {} },
    .{ "indexOf", {} },
    .{ "slice", {} },
    .{ "join", {} },
    .{ "find", {} },
    .{ "concat", {} },
    .{ "reverse", {} },
    .{ "sort", {} },
    .{ "toSorted", {} },
    .{ "toReversed", {} },
    .{ "toSpliced", {} },
    .{ "with", {} },
    .{ "values", {} },
    .{ "keys", {} },
    .{ "entries", {} },
    .{ "Symbol.iterator", {} },
    .{ "reduce", {} },
    .{ "reduceRight", {} },
    .{ "findIndex", {} },
    .{ "findLast", {} },
    .{ "findLastIndex", {} },
    .{ "lastIndexOf", {} },
    .{ "at", {} },
    .{ "flat", {} },
    .{ "fill", {} },
    .{ "copyWithin", {} },
    .{ "shift", {} },
    .{ "unshift", {} },
    .{ "splice", {} },
    .{ "Symbol.unscopables", {} },
});

/// True iff `name` is one of the synthetic members built by `arrayProto` / `readonlyArrayProto`.
/// Callers checking a single property name can skip materializing the full ~40-method prototype
/// object for non-array names (such as numeric tuple indices `"0"`, `"1"`, or user object fields).
pub fn hasArrayProtoMemberName(name: []const u8) bool {
    return array_proto_member_names.has(name);
}

/// The `extends` type of a built-in conditional and its `infer` placeholder.
pub const InferencePattern = struct {
    pattern: TypeId = types.Primitive.none,
    inferred: TypeId = types.Primitive.none,
};

/// Cache of pre-built lib types. Lives on `Checker` and is populated
/// lazily by the `*Proto*` accessors below.
pub const LibCache = struct {
    /// `String.prototype` shape — non-generic, parameterised over
    /// `string` itself. Built once and reused for every `string`-typed
    /// member access.
    string_proto: TypeId = types.Primitive.none,
    /// Apparent prototype object types for primitives (0=string, 1=number,
    /// 2=boolean, 3=symbol, 4=bigint) combining their prototype with inherited
    /// `Object.prototype` members for structural assignability checks.
    apparent_primitive_protos: [5]TypeId = @splat(types.Primitive.none),
    /// ES2020 String overloads that accept Intl.LocalesArgument.
    string_intl_protos: [2]TypeId = @splat(types.Primitive.none),
    /// `Number.prototype` shape — common formatting/conversion
    /// methods on the primitive `number` receiver.
    number_proto: TypeId = types.Primitive.none,
    /// `Symbol` global-object (boxed) shape — the apparent type of the
    /// `symbol` primitive. Built once and reused so `var x: Symbol`
    /// resolves (instead of `unknown`) and `symbol` boxes into it.
    symbol_proto: TypeId = types.Primitive.none,
    /// `Object` global — `keys / values / entries / assign`. Built
    /// once on first access.
    /// The generic type a call of `Object.freeze`, `seal` or
    /// `preventExtensions` last used. The checker builds it.
    object_call_signature: TypeId = types.Primitive.none,
    object_global: TypeId = types.Primitive.none,
    object_entries_parameter: TypeId = types.Primitive.none,
    object_entries_signature: TypeId = types.Primitive.none,
    object_values_signature: TypeId = types.Primitive.none,
    object_entries_tuple: TypeId = types.Primitive.none,
    object_entries_fallback_tuple: TypeId = types.Primitive.none,
    /// The `ThisType<any>` marker inside `Object.defineProperty`'s
    /// descriptor parameter. Object types are not deduplicated, so the
    /// checker registers this exact id as a marker.
    object_descriptor_this_marker: TypeId = types.Primitive.none,
    /// `RegExpMatchArray` and `RegExpExecArray`. Object types are not
    /// deduplicated, so every producer shares these ids.
    regexp_match_array: TypeId = types.Primitive.none,
    regexp_exec_array: TypeId = types.Primitive.none,
    /// `TemplateStringsArray`, shared for the same reason.
    template_strings_array: TypeId = types.Primitive.none,
    promise_rejected_result: TypeId = types.Primitive.none,
    /// The `extends` signature and `infer` placeholder of `Parameters`,
    /// `ReturnType`, `ConstructorParameters` and `InstanceType`.
    function_utility_patterns: [4]InferencePattern = @splat(.{}),
    /// `PromiseLike<infer V>`, the test behind an unresolved `Awaited<T>`.
    awaited_pattern: InferencePattern = .{},
    /// `Array` global — static helpers such as `isArray`.
    array_global: TypeId = types.Primitive.none,
    /// `Math` global — `PI`, `E`, `abs`, `floor`, etc. Built once on
    /// first access.
    math_global: TypeId = types.Primitive.none,
    /// `console` global — `log`, `error`, `warn`, `info`. Built once
    /// on first access.
    console_global: TypeId = types.Primitive.none,
    /// `Number` global — `MAX_VALUE`, `isInteger`, etc. Built once
    /// on first access.
    number_global: TypeId = types.Primitive.none,
    /// `JSON` global — `parse(text, reviver?)` / `stringify(value,
    /// replacer?, space?)`. Built once on first access.
    json_global: TypeId = types.Primitive.none,
    /// `String` global — `fromCharCode`, `fromCodePoint`, `raw`.
    string_global: TypeId = types.Primitive.none,
    /// `Boolean` global — call/construct coercion shape.
    boolean_global: TypeId = types.Primitive.none,
    /// `BigInt` global — call coercion + `asIntN` / `asUintN`.
    bigint_global: TypeId = types.Primitive.none,
    /// Element-type → `Array<T>.prototype` shape mapping. Cached so a
    /// repeated `T[]` member access doesn't re-intern the dozen-ish
    /// methods on every lookup.
    array_proto_by_elem: std.AutoHashMapUnmanaged(struct { elem: TypeId, flat_elem: TypeId, concat_item: TypeId }, TypeId) = .empty,
    /// `ReadonlyArray<T>` has a distinct method surface. It shares many
    /// non-mutating signatures with `Array<T>`, but never inherits mutation
    /// members merely because both types have a numeric index signature.
    readonly_array_proto_by_elem: std.AutoHashMapUnmanaged(struct { elem: TypeId, flat_elem: TypeId, concat_item: TypeId }, TypeId) = .empty,
    /// Every synthetic `flat` signature handed to a receiver, mutable or
    /// readonly. The signature's return type carries the default depth of 1,
    /// so a call that passes an explicit depth has to recompute it; the
    /// checker uses this set to recognize its own member rather than a
    /// user-declared `flat`. Object types are not interned by structure, so
    /// comparing against a freshly rebuilt prototype is not reliable.
    flat_signatures: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    /// Element type -> the `ConcatArray<T>` stand-in handed to `concat`.
    /// Object types are not interned by structure, so minting one per member
    /// lookup would both grow the pool and move interner storage while a
    /// caller holds a live member slice.
    concat_item_by_elem: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty,
    /// Iterator-helper signature -> the element type the receiver yields.
    /// TypeScript overloads `filter` and `find` on a type predicate and
    /// `reduce` on the presence of an initial value; the checker resolves
    /// those at the call site, where the argument and the arity are known,
    /// and needs to recognize its own synthetic member first.
    iterator_filter_signatures: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty,
    iterator_find_signatures: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty,
    iterator_reduce_signatures: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty,
    /// `Array.of` / `Array.from` signature identities. Both are declared
    /// generic in lib.d.ts, so their results come from the arguments; the
    /// checker recognizes its own static here and resolves the element type
    /// at the call site.
    array_of_signature: TypeId = types.Primitive.none,
    array_from_signature: TypeId = types.Primitive.none,
    /// Call-site specializations of those two statics, minted once the
    /// source argument's type is known. A mapped `from` still depends on its
    /// callback, which is only checked afterwards, so the call has to be
    /// recognizable again at the tail. Signatures are not interned by
    /// structure, so each mint is a distinct identity.
    array_of_call_signatures: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    array_from_mapped_signatures: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    /// The binders of those two statics, so the checker can register them as
    /// the signatures' type parameters and an explicit type argument list
    /// instantiates them the ordinary way.
    array_of_type_param: TypeId = types.Primitive.none,
    array_from_type_params: [2]TypeId = .{ types.Primitive.none, types.Primitive.none },
    /// Signature identities for the built-in `Array.sort` callback, whose
    /// declaration uses `(a: T, b: T) => number` rather than synthesized
    /// positional names. The checker reads this only for diagnostics.
    sort_comparator_signatures: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    /// Parameter names for synthesized lib signatures, rendered in overload
    /// and signature diagnostics (`'(size: number): string'`). Values are
    /// static, so only the map itself is owned.
    lib_param_names: std.AutoHashMapUnmanaged(TypeId, []const []const u8) = .empty,
    /// `BigInt`'s apparent interface, the surface of a `bigint` (#995).
    bigint_proto: TypeId = types.Primitive.none,
    /// `Boolean`'s declared members only — `valueOf` — which is what `keyof
    /// boolean` reads (#995). Property access on a boolean gets `toString`
    /// from the `Object` prototype fallback, as in TypeScript.
    boolean_proto: TypeId = types.Primitive.none,
    /// `every`'s predicate overload returns `this is S[]` (or readonly
    /// `S[]`). The signature's runtime return type is boolean, so retain
    /// the otherwise-erased S binder for the checker's predicate metadata.
    every_guard_type_params: std.AutoHashMapUnmanaged(TypeId, TypeId) = .empty,
    /// lib.es2019.array declares `flatMap<U, This = undefined>` and carries
    /// `This` through both the callback receiver and optional thisArg. Its
    /// synthetic signature needs both binders, not only result `U`.
    flat_map_type_params: std.AutoHashMapUnmanaged(TypeId, FlatMapSignatureInfo) = .empty,

    pub fn deinit(self: *LibCache, gpa: std.mem.Allocator) void {
        self.array_proto_by_elem.deinit(gpa);
        self.readonly_array_proto_by_elem.deinit(gpa);
        self.sort_comparator_signatures.deinit(gpa);
        self.lib_param_names.deinit(gpa);
        self.every_guard_type_params.deinit(gpa);
        self.flat_map_type_params.deinit(gpa);
        self.flat_signatures.deinit(gpa);
        self.concat_item_by_elem.deinit(gpa);
        self.iterator_filter_signatures.deinit(gpa);
        self.iterator_find_signatures.deinit(gpa);
        self.iterator_reduce_signatures.deinit(gpa);
        self.array_of_call_signatures.deinit(gpa);
        self.array_from_mapped_signatures.deinit(gpa);
    }
};

pub const FlatMapSignatureInfo = struct {
    type_params: [2]TypeId,
    readonly_callback_array: TypeId,
};

fn optionalStringChoices(ti: *interner_mod.Interner, sint: *string_interner.Interner, choices: []const []const u8) !TypeId {
    var members: [32]TypeId = undefined;
    std.debug.assert(choices.len < members.len);
    for (choices, 0..) |choice, index| members[index] = try ti.internStringLiteral(try sint.intern(choice));
    members[choices.len] = types.Primitive.undefined_t;
    return ti.internUnion(members[0 .. choices.len + 1]);
}

/// Build (or fetch from cache) the `String.prototype` member shape.
/// All methods are typed against the concrete `string` primitive —
/// generics aren't needed here.
/// Build a fixed-arity tuple type `[E0, E1, …]` using the same
/// structural encoding the checker's `internTupleFromTypes` produces:
/// an object type carrying numeric-named members (`"0"`, `"1"`, …),
/// a `readonly length` number-literal, and a `number`-key index
/// signature whose value is the union of the element types. Keeping
/// the encoding identical means tuples built here are
/// indistinguishable (for assignability / element access) from tuples
/// the checker synthesizes for tuple literals, and `substituteType`
/// rewrites a `U` appearing inside an element through the object-type
/// path it already walks. Used to give `Object.entries` its precise
/// `[string, T][]` element shape.
pub fn internTuple(
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    elems: []const TypeId,
) !TypeId {
    // Our use sites build small (2-element) tuples; cap the stack
    // buffer at 16 elements + the trailing `length` member.
    std.debug.assert(elems.len <= 16);
    var all: [17]types.ObjectMember = undefined;
    for (elems, 0..) |t, i| {
        var nbuf: [12]u8 = undefined;
        const name_str = std.fmt.bufPrint(&nbuf, "{d}", .{i}) catch unreachable;
        const name = try sint.intern(name_str);
        all[i] = .{
            .name = name,
            .type = t,
            .is_optional = false,
            .is_readonly = false,
            .is_method = false,
        };
    }
    const length_id = try sint.intern("length");
    const length_t = ti.internNumberLiteral(@floatFromInt(elems.len)) catch types.Primitive.number_t;
    all[elems.len] = .{
        .name = length_id,
        .type = length_t,
        .is_optional = false,
        .is_readonly = true,
        .is_method = false,
    };
    const elem_union: TypeId = if (elems.len == 0)
        types.Primitive.never
    else if (elems.len == 1)
        elems[0]
    else
        ti.internUnion(elems) catch types.Primitive.any;
    return ti.internObjectTypeWithIndex(all[0 .. elems.len + 1], types.Primitive.none, elem_union);
}

/// Build the `RegExpMatchArray` shape — upstream
/// `interface RegExpMatchArray extends Array<string>` with the extra
/// `index?: number`, `input?: string`, and a guaranteed `0: string`
/// member (the whole match). Encoded as a `string[]`-shaped object
/// (number-key index → `string`, `length: number`) augmented with the
/// three extra members, so it remains assignable where `string[]` is
/// expected while also exposing `m.index` / `m.input` / `m[0]`. Used by
/// `String.prototype.match`'s precise `RegExpMatchArray | null` return.
pub fn internRegExpMatchArray(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.regexp_match_array != types.Primitive.none) return cache.regexp_match_array;
    const string_t = types.Primitive.string_t;
    const number_t = types.Primitive.number_t;
    const groups_t = try ti.internObjectTypeWithIndex(&.{}, string_t, types.Primitive.none);
    const members = [_]types.ObjectMember{
        .{ .name = try sint.intern("length"), .type = number_t, .is_optional = false, .is_readonly = false, .is_method = false },
        // `index?: number` — start offset of the match in the input.
        .{ .name = try sint.intern("index"), .type = number_t, .is_optional = true, .is_readonly = false, .is_method = false },
        // `input?: string` — copy of the searched string.
        .{ .name = try sint.intern("input"), .type = string_t, .is_optional = true, .is_readonly = false, .is_method = false },
        // `0: string` — the whole-match capture, always present.
        .{ .name = try sint.intern("0"), .type = string_t, .is_optional = false, .is_readonly = false, .is_method = false },
        // Added by lib.es2018.regexp.d.ts for named capture groups.
        .{ .name = try sint.intern("groups"), .type = groups_t, .is_optional = true, .is_readonly = false, .is_method = false },
    };
    // Number-key index → `string` mirrors `extends Array<string>`.
    cache.regexp_match_array = try ti.internObjectTypeWithIndex(&members, types.Primitive.none, string_t);
    return cache.regexp_match_array;
}

/// Build the `RegExpExecArray` shape. It shares the indexed string and
/// named-capture members of `RegExpMatchArray`, but `index` and `input` are
/// required on successful `RegExp.prototype.exec` results.
pub fn internRegExpExecArray(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.regexp_exec_array != types.Primitive.none) return cache.regexp_exec_array;
    const string_t = types.Primitive.string_t;
    const number_t = types.Primitive.number_t;
    const groups_t = try ti.internObjectTypeWithIndex(&.{}, string_t, types.Primitive.none);
    const members = [_]types.ObjectMember{
        .{ .name = try sint.intern("length"), .type = number_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("index"), .type = number_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("input"), .type = string_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("0"), .type = string_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("groups"), .type = groups_t, .is_optional = true, .is_readonly = false, .is_method = false },
    };
    cache.regexp_exec_array = try ti.internObjectTypeWithIndex(&members, types.Primitive.none, string_t);
    return cache.regexp_exec_array;
}

/// Build the iterator-object shape introduced by the modern iterable libs.
/// Unlike a plain `Iterator<T>`, `IteratorObject<T>` is self-iterable and
/// inherits `Disposable`; its async counterpart inherits `AsyncDisposable`.
pub fn iteratorObjectType(
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    elem: TypeId,
    is_async: bool,
) !TypeId {
    return iteratorObjectTypeWithReturn(ti, sint, elem, types.Primitive.undefined_t, is_async);
}

pub fn iteratorResultType(
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    yield_type: TypeId,
    return_type: TypeId,
) !TypeId {
    const value_id = try sint.intern("value");
    const done_id = try sint.intern("done");
    const yielded = try ti.internObjectType(&[_]types.ObjectMember{
        .{ .name = value_id, .type = yield_type, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = done_id, .type = types.Primitive.false_lit, .is_optional = true, .is_readonly = false, .is_method = false },
    });
    const completed = try ti.internObjectType(&[_]types.ObjectMember{
        .{ .name = value_id, .type = return_type, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = done_id, .type = types.Primitive.true_lit, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    return ti.internUnion(&.{ yielded, completed });
}

pub fn iteratorObjectTypeWithReturn(
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    elem: TypeId,
    return_type: TypeId,
    is_async: bool,
) !TypeId {
    const result_t = try iteratorResultType(ti, sint, elem, return_type);
    const next_result_t = if (is_async) types.Primitive.any else result_t;
    const next_sig = try ti.internSignature(&[_]TypeId{}, next_result_t, false);
    const iterator_sig = try ti.internSignature(&[_]TypeId{}, types.Primitive.any, false);
    const dispose_sig = try ti.internSignature(&[_]TypeId{}, if (is_async) types.Primitive.any else types.Primitive.void_t, false);
    // `readonly [Symbol.toStringTag]: string` is declared alongside the
    // helper methods on `IteratorObject` / `AsyncIteratorObject`. The nominal
    // key keeps `it[Symbol.toStringTag]` out of the numeric index signature.
    const to_string_tag = try sint.intern("Symbol.toStringTag");
    const members = [_]types.ObjectMember{
        .{ .name = try sint.intern("next"), .type = next_sig, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern(if (is_async) "Symbol.asyncIterator" else "Symbol.iterator"), .type = iterator_sig, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern(if (is_async) "Symbol.asyncDispose" else "Symbol.dispose"), .type = dispose_sig, .is_optional = false, .is_readonly = false, .is_method = true },
        .{
            .name = to_string_tag,
            .key_type = try ti.internUniqueSymbol(.{ .name = to_string_tag }),
            .type = types.Primitive.string_t,
            .is_optional = false,
            .is_readonly = true,
            .is_method = false,
        },
    };
    return ti.internObjectTypeWithIndex(&members, types.Primitive.none, elem);
}

/// Build (or fetch from cache) the `String.prototype` member shape.
/// All methods are typed against the concrete `string` primitive —
/// generics aren't needed here.
const param_names_name = [_][]const u8{"name"};
const param_names_color = [_][]const u8{"color"};
const param_names_size = [_][]const u8{"size"};
const param_names_url = [_][]const u8{"url"};

pub fn stringProto(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    gpa: std.mem.Allocator,
    rest_set: *std.AutoHashMapUnmanaged(TypeId, void),
) !TypeId {
    if (cache.string_proto != types.Primitive.none) return cache.string_proto;

    const string_t = types.Primitive.string_t;
    const number_t = types.Primitive.number_t;
    const boolean_t = types.Primitive.boolean_t;
    const any_t = types.Primitive.any;

    // `string[]` for `split`'s return.
    const string_arr = try ti.internArrayType(sint, string_t);

    // `(): string`
    const sig_void_string = try ti.internSignature(&[_]TypeId{}, string_t, false);
    var number_or_undefined_members = [_]TypeId{ number_t, types.Primitive.undefined_t };
    const optional_number_t = try ti.internUnion(&number_or_undefined_members);

    // `(s: string, position?: number): boolean` — used by `includes`,
    // `startsWith`, `endsWith`. Upstream signatures all take an
    // optional second-arg position offset; we declared just `(s)`,
    // tripping TS2554 on `s.startsWith("x", 0)` etc.
    const sig_str_pos_bool = try ti.internSignature(&[_]TypeId{ string_t, optional_number_t }, boolean_t, false);
    // `(s: string): boolean` — legacy single-arg form, kept for
    // tests that only need the simple shape.
    const sig_str_bool = try ti.internSignature(&[_]TypeId{string_t}, boolean_t, false);
    _ = sig_str_bool;
    // `(s: string, fromIndex?: number): number` — used by `indexOf`.
    // Optional fromIndex matches upstream and our `lastIndexOf`.
    const sig_str_num = try ti.internSignature(&[_]TypeId{ string_t, optional_number_t }, number_t, false);
    // `(i: number): string`
    const sig_num_string = try ti.internSignature(&[_]TypeId{number_t}, string_t, false);
    // `split(separator: string | RegExp, limit?: number): string[]`.
    // The separator accepts both `string` and `RegExp`; model it as `any`
    // like `match`/`replace` so regex literals don't spuriously fail.
    const sig_split = try ti.internSignature(&[_]TypeId{ any_t, optional_number_t }, string_arr, false);
    // `slice(start?: number, end?: number): string` / `substring(start: number, end?: number): string`.
    const sig_slice = try ti.internSignature(&[_]TypeId{ optional_number_t, optional_number_t }, string_t, false);
    const sig_substring = try ti.internSignature(&[_]TypeId{ number_t, optional_number_t }, string_t, false);
    // `concat(...strs: string[]): string` — rest accepting any number
    // of additional strings. Registered in `rest_set` so call sites
    // expand to 0+ string args.
    const sig_str_string = try ti.internSignature(&[_]TypeId{string_arr}, string_t, false);
    try rest_set.put(gpa, sig_str_string, {});

    // `(pos: number): number` — used by `charCodeAt` (returns the
    // UTF-16 code unit at the given index, NaN if out of range).
    const sig_num_num = try ti.internSignature(&[_]TypeId{number_t}, number_t, false);

    const undef_t = types.Primitive.undefined_t;
    const string_or_undefined_t = try ti.internUnion(&[_]TypeId{ string_t, undef_t });
    const number_or_undefined_t = optional_number_t;

    // `replace(pattern: string | RegExp, replacement): string`. The
    // pattern accepts both `string` and `RegExp`; modeled as `any` so
    // `s.replace(/re/, "x")` and `s.replace("a", "b")` both resolve.
    // A replacer callback receives the full match, capture slots, offset,
    // and source string. Keep the capture slots loose while preserving a
    // callable contextual type so unannotated callback parameters do not
    // spuriously report TS7006.
    const replace_callback = try ti.internSignature(
        &[_]TypeId{ string_t, any_t, any_t, any_t, number_t, string_t },
        string_t,
        false,
    );
    const replace_value = try ti.internUnion(&[_]TypeId{ string_t, replace_callback });
    const sig_replace = try ti.internSignature(&[_]TypeId{ any_t, replace_value }, string_t, false);
    // `match(regexp: string | RegExp): RegExpMatchArray | null`.
    const regexp_match_array = try internRegExpMatchArray(cache, ti, sint);
    const regexp_match_result = try ti.internUnion(&[_]TypeId{ regexp_match_array, types.Primitive.null_t });
    const sig_match = try ti.internSignature(&[_]TypeId{any_t}, regexp_match_result, false);
    // `matchAll(regexp): RegExpStringIterator<RegExpExecArray>` — Home models
    // iterables as arrays on the iteration path, so `RegExpExecArray[]`
    // is the closest faithful approximation (each yielded match has the
    // precise shape). Better than `any` for `for (const m of s.matchAll(...))`.
    const match_array_arr = try ti.internArrayType(sint, try internRegExpExecArray(cache, ti, sint));
    const sig_match_all = try ti.internSignature(&[_]TypeId{any_t}, match_array_arr, false);
    // `search(pattern): number`.
    const sig_search = try ti.internSignature(&[_]TypeId{any_t}, number_t, false);
    // `padStart(maxLength: number, fillString?: string): string` /
    // `padEnd(...)`.
    const sig_pad = try ti.internSignature(&[_]TypeId{ number_t, string_or_undefined_t }, string_t, false);
    // `at(index: number): string | undefined` (es2022).
    const sig_at = try ti.internSignature(&[_]TypeId{number_t}, string_or_undefined_t, false);
    // `codePointAt(pos: number): number | undefined` (es2015).
    const sig_code_point_at = try ti.internSignature(&[_]TypeId{number_t}, number_or_undefined_t, false);
    // `normalize(form?: string): string` (es2015).
    const sig_normalize = try ti.internSignature(&[_]TypeId{string_or_undefined_t}, string_t, false);
    // The ES5 Intl overload retains its closed option domains.
    const optional_boolean = try ti.internUnion(&.{ boolean_t, types.Primitive.undefined_t });
    const collator_options = try ti.internObjectType(&.{
        .{ .name = try sint.intern("usage"), .type = try optionalStringChoices(ti, sint, &.{ "sort", "search" }), .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("localeMatcher"), .type = try optionalStringChoices(ti, sint, &.{ "lookup", "best fit" }), .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("numeric"), .type = optional_boolean, .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("caseFirst"), .type = try optionalStringChoices(ti, sint, &.{ "upper", "lower", "false" }), .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("sensitivity"), .type = try optionalStringChoices(ti, sint, &.{ "base", "accent", "case", "variant" }), .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("collation"), .type = try optionalStringChoices(ti, sint, &.{ "big5han", "compat", "default", "dict", "direct", "ducet", "emoji", "eor", "gb2312", "phonebk", "phonetic", "pinyin", "reformed", "searchjl", "stroke", "trad", "unihan", "zhuyin" }), .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("ignorePunctuation"), .type = optional_boolean, .is_optional = true, .is_readonly = false, .is_method = false },
    });
    const locales = try ti.internUnion(&.{ string_t, string_arr, types.Primitive.undefined_t });
    const optional_collator = try ti.internUnion(&.{ collator_options, types.Primitive.undefined_t });
    const sig_locale_compare = try ti.internSignature(&.{ string_t, locales, optional_collator }, number_t, false);
    // lib.es2020.string's Intl.LocalesArgument overload is library-gated:
    // Checker.stringPrototype adds it only when es2020.string is selected.
    const sig_locale_compare_simple = try ti.internSignature(&.{string_t}, number_t, false);
    // `lastIndexOf(searchString: string, position?: number): number`.
    const sig_last_index_of = try ti.internSignature(&[_]TypeId{ string_t, number_or_undefined_t }, number_t, false);
    // `substr(from: number, length?: number): string`.
    const sig_substr = try ti.internSignature(&[_]TypeId{ number_t, number_or_undefined_t }, string_t, false);
    // `padStart` etc. plus `valueOf(): string` / `toString(): string`.
    const sig_to_string = sig_void_string;
    // One signature per named HTML method, because each carries its own
    // parameter name. Sharing `sig_num_string` would rename `charAt`'s
    // parameter, and `sig_str_string` is `concat`'s rest signature.
    const sig_anchor = try ti.internSignature(&[_]TypeId{string_t}, string_t, false);
    try cache.lib_param_names.put(gpa, sig_anchor, &param_names_name);
    const sig_fontcolor = try ti.internSignature(&[_]TypeId{string_t}, string_t, false);
    try cache.lib_param_names.put(gpa, sig_fontcolor, &param_names_color);
    const sig_fontsize_number = try ti.internSignature(&[_]TypeId{number_t}, string_t, false);
    try cache.lib_param_names.put(gpa, sig_fontsize_number, &param_names_size);
    const sig_fontsize_string = try ti.internSignature(&[_]TypeId{string_t}, string_t, false);
    try cache.lib_param_names.put(gpa, sig_fontsize_string, &param_names_size);
    const sig_link = try ti.internSignature(&[_]TypeId{string_t}, string_t, false);
    try cache.lib_param_names.put(gpa, sig_link, &param_names_url);
    // `[Symbol.iterator](): StringIterator<string>` (`lib.es2015.iterable`).
    // Keyed by its unique symbol so `keyof string` carries `unique symbol`
    // rather than a `"Symbol.iterator"` string literal (#995). Iteration
    // itself does not read this member: `iterableElementType` answers
    // `string` for a string operand before any member lookup.
    const string_iterator = try iteratorObjectType(ti, sint, string_t, false);
    const sig_string_iterator = try ti.internSignature(&[_]TypeId{}, string_iterator, false);

    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("length"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("charAt"), .type = sig_num_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("charCodeAt"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toUpperCase"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toLowerCase"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        // Locale-aware case variants — tsc declares them as
        // `toLocaleUpperCase(locales?: ...): string` /
        // `toLocaleLowerCase(locales?: ...): string`; we model the
        // parameterless form which still satisfies the 0-arg call
        // sites that show up in conformance fixtures. Without these,
        // `s.toLocaleLowerCase()` on a `string` value wrongly trips
        // TS2339. Pins `spreadObjectOrFalsy.ts:44`.
        .{ .name = try sint.intern("toLocaleUpperCase"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toLocaleLowerCase"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("startsWith"), .type = sig_str_pos_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("endsWith"), .type = sig_str_pos_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("includes"), .type = sig_str_pos_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("split"), .type = sig_split, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("indexOf"), .type = sig_str_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("slice"), .type = sig_slice, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("substring"), .type = sig_substring, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("trim"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        // `concat` is `(...strs: string[]): string`; modeled as the
        // common single-arg form `(s: string): string` until rest
        // params land in lib types.
        .{ .name = try sint.intern("concat"), .type = sig_str_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("repeat"), .type = sig_num_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("replace"), .type = sig_replace, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("replaceAll"), .type = sig_replace, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("match"), .type = sig_match, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("matchAll"), .type = sig_match_all, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("search"), .type = sig_search, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("padStart"), .type = sig_pad, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("padEnd"), .type = sig_pad, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("trimStart"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("trimEnd"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("at"), .type = sig_at, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("codePointAt"), .type = sig_code_point_at, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("normalize"), .type = sig_normalize, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("localeCompare"), .type = sig_locale_compare_simple, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("localeCompare"), .type = sig_locale_compare, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("lastIndexOf"), .type = sig_last_index_of, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("substr"), .type = sig_substr, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("valueOf"), .type = sig_to_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toString"), .type = sig_to_string, .is_optional = false, .is_readonly = false, .is_method = true },
        // `lib.es2015.core.d.ts` HTML methods, in declaration order. Without
        // them a valid `"x".bold()` was TS2551 with the self-contradicting
        // suggestion "Did you mean 'bold'?" from
        // `closestPropertyMemberName`'s own list of these names (#1001).
        .{ .name = try sint.intern("anchor"), .type = sig_anchor, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("big"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("blink"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("bold"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("fixed"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("fontcolor"), .type = sig_fontcolor, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("fontsize"), .type = sig_fontsize_number, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("fontsize"), .type = sig_fontsize_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("italics"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("link"), .type = sig_link, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("small"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("strike"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("sub"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("sup"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        // `lib.es2019.string.d.ts` aliases of `trimStart` / `trimEnd`.
        .{ .name = try sint.intern("trimLeft"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("trimRight"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{
            .name = try sint.intern("Symbol.iterator"),
            .key_type = try ti.internUniqueSymbol(.{ .name = try sint.intern("Symbol.iterator") }),
            .type = sig_string_iterator,
            .is_optional = false,
            .is_readonly = false,
            .is_method = true,
        },
    };
    // (concat is actually `(...strs: string[]): string`; we model the
    // common single-arg form. Will be replaced once rest params land
    // in lib types.)
    // No `readonly [index: number]: string` here, although `lib.es5.d.ts`
    // declares one. Home models `T[]` structurally as
    // `{ length: number; [n: number]: T }`, so an index on this shared proto
    // makes `string` assignable to `string[]` — the relation cannot tell an
    // array from an array-like object without array provenance it does not
    // have. `keyof` adds the `number` key this index would contribute
    // (`collectKeyofBroadIndexKeys`, #995).
    cache.string_proto = try ti.internObjectType(&m);
    return cache.string_proto;
}

/// Build (or fetch from cache) the `Number.prototype` member shape.
pub fn numberProto(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.number_proto != types.Primitive.none) return cache.number_proto;

    const number_t = types.Primitive.number_t;
    const string_t = types.Primitive.string_t;

    const sig_void_string = try ti.internSignature(&[_]TypeId{}, string_t, false);
    _ = sig_void_string;
    var number_or_undefined_members = [_]TypeId{ number_t, types.Primitive.undefined_t };
    const optional_number_t = try ti.internUnion(&number_or_undefined_members);
    const sig_num_string = try ti.internSignature(&[_]TypeId{optional_number_t}, string_t, false);
    const sig_void_number = try ti.internSignature(&[_]TypeId{}, number_t, false);
    // `toString(radix?: number): string` — optional radix lets
    // `(255).toString(16)` round-trip without TS2554. Upstream lib
    // declares the same shape on `Number.prototype`.
    const sig_to_string = sig_num_string;
    // `toLocaleString(locales?: string | string[], options?: Intl.NumberFormatOptions): string`
    // from `lib.es5.d.ts`. It was reachable only through the `Object`
    // prototype fallback, so `keyof number` lacked it (#995).
    const string_arr = try ti.internArrayType(sint, string_t);
    const optional_locales = try ti.internUnion(&.{ string_t, string_arr, types.Primitive.undefined_t });
    const optional_options = try ti.internUnion(&.{ types.Primitive.object_t, types.Primitive.undefined_t });
    const sig_to_locale_string = try ti.internSignature(&.{ optional_locales, optional_options }, string_t, false);

    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("toString"), .type = sig_to_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toLocaleString"), .type = sig_to_locale_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toFixed"), .type = sig_num_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toExponential"), .type = sig_num_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toPrecision"), .type = sig_num_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("valueOf"), .type = sig_void_number, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.number_proto = try ti.internObjectType(&m);
    return cache.number_proto;
}

/// Build (or fetch from cache) the boxed `Symbol` shape — the apparent
/// type of the `symbol` primitive. tsc's `Symbol` interface exposes
/// `toString(): string`, `valueOf(): symbol`, and (es2019) a
/// `description: string | undefined`. `description` is modeled optional
/// so the `symbol`→`Symbol` boxing check — which only requires the
/// universal `toString`/`valueOf` — succeeds, matching tsc (`symbol` is
/// assignable to `Symbol`, but `Symbol` is not assignable to `symbol`).
pub fn symbolProto(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.symbol_proto != types.Primitive.none) return cache.symbol_proto;

    const string_t = types.Primitive.string_t;
    const symbol_t = types.Primitive.symbol_t;
    const string_or_undefined_t = try ti.internUnion(&[_]TypeId{ string_t, types.Primitive.undefined_t });
    const sig_void_string = try ti.internSignature(&[_]TypeId{}, string_t, false);
    const sig_void_symbol = try ti.internSignature(&[_]TypeId{}, symbol_t, false);

    // `lib.es2015.symbol.wellknown.d.ts`: `[Symbol.toPrimitive](hint: string):
    // symbol` and `readonly [Symbol.toStringTag]: string`. Keyed by the same
    // unique symbols the `Symbol` constructor gives its well-known values,
    // which are deduplicated by name, so `keyof symbol` accepts
    // `Symbol.toPrimitive` (#995).
    const to_primitive = try sint.intern("Symbol.toPrimitive");
    const to_string_tag = try sint.intern("Symbol.toStringTag");
    const sig_to_primitive = try ti.internSignature(&[_]TypeId{string_t}, symbol_t, false);

    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("toString"), .type = sig_void_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("valueOf"), .type = sig_void_symbol, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("description"), .type = string_or_undefined_t, .is_optional = true, .is_readonly = true, .is_method = false },
        .{ .name = to_primitive, .key_type = try ti.internUniqueSymbol(.{ .name = to_primitive }), .type = sig_to_primitive, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = to_string_tag, .key_type = try ti.internUniqueSymbol(.{ .name = to_string_tag }), .type = string_t, .is_optional = false, .is_readonly = true, .is_method = false },
    };
    cache.symbol_proto = try ti.internObjectType(&m);
    return cache.symbol_proto;
}

/// lib.es2015.symbol.wellknown.d.ts maps each Array/ReadonlyArray key to an
/// optional boolean. The resulting type is an object, not a homomorphic array:
/// `length` and the methods are boolean flags, with a numeric flag index.
fn arrayUnscopablesFlags(
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    gpa: std.mem.Allocator,
    array_members: []const types.ObjectMember,
) !TypeId {
    var flag_members: std.ArrayListUnmanaged(types.ObjectMember) = .empty;
    defer flag_members.deinit(gpa);
    // A mapped type enumerates each distinct keyof property once, in the
    // merged lib declaration order. The synthetic prototype stores overloads
    // as repeated members and has a different order, so copy neither its
    // duplicates nor its storage order into the mapped result.
    const declared_order = [_][]const u8{
        "length",      "toString", "toLocaleString", "pop",     "push",            "concat",   "join",
        "reverse",     "shift",    "slice",          "sort",    "splice",          "unshift",  "indexOf",
        "lastIndexOf", "every",    "some",           "forEach", "map",             "filter",   "reduce",
        "reduceRight", "find",     "findIndex",      "fill",    "copyWithin",      "entries",  "keys",
        "values",      "includes", "flatMap",        "flat",    "at",              "findLast", "findLastIndex",
        "toReversed",  "toSorted", "toSpliced",      "with",    "Symbol.iterator",
    };
    for (declared_order) |name| {
        const member = for (array_members) |candidate| {
            if (std.mem.eql(u8, sint.get(candidate.name), name)) break candidate;
        } else if (std.mem.eql(u8, name, "toString") or std.mem.eql(u8, name, "toLocaleString"))
            types.ObjectMember{ .name = try sint.intern(name), .type = types.Primitive.boolean_t, .is_optional = true, .is_readonly = false, .is_method = false }
        else
            continue;
        try flag_members.append(gpa, .{
            .name = member.name,
            .type = types.Primitive.boolean_t,
            .is_optional = true,
            .is_readonly = member.is_readonly,
            .is_method = false,
        });
    }
    // Retain future prototype additions after the known lib members.
    for (array_members) |member| {
        if (for (flag_members.items) |flag| {
            if (flag.name == member.name) break true;
        } else false) continue;
        try flag_members.append(gpa, .{
            .name = member.name,
            .type = types.Primitive.boolean_t,
            .is_optional = true,
            .is_readonly = member.is_readonly,
            .is_method = false,
        });
    }
    try flag_members.append(gpa, .{
        .name = try sint.intern("Symbol.unscopables"),
        .key_type = try ti.internUniqueSymbol(.{ .name = try sint.intern("Symbol.unscopables") }),
        .type = types.Primitive.boolean_t,
        .is_optional = true,
        .is_readonly = true,
        .is_method = false,
    });
    const flag_type = try ti.internUnion(&.{ types.Primitive.boolean_t, types.Primitive.undefined_t });
    return ti.internObjectTypeWithIndexAndSymbol(flag_members.items, types.Primitive.none, flag_type, types.Primitive.none);
}

/// Build (or fetch from cache) the `Array<T>.prototype` member shape
/// for a given element type. The shape mirrors what `internArrayType`
/// already produces (`length: number`, `[i: number]: T`) plus the
/// common mutation / iteration / search methods.
///
/// Generic callback methods are inferred at the call site: `map<U>` /
/// `flatMap<U>` carry a fresh result type-parameter `U` (bound from the
/// callback's return type), `reduce(cb)` returns `T`, and `reduce<U>`
/// infers `U` from its initial-value argument. `filter` / `slice` /
/// `concat` / `reverse` / `sort` preserve `T[]`. The checker supplies the
/// default-depth `flat()` element after evaluating array provenance.
pub fn arrayProto(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    gpa: std.mem.Allocator,
    elem: TypeId,
    flat_elem: TypeId,
    /// `concat` accepts `ConcatArray<T>`, whose index signature is readonly,
    /// so a readonly array is a legal argument even on a mutable receiver.
    /// `none` falls back to the mutable `T[]`.
    concat_item: TypeId,
    rest_set: *std.AutoHashMapUnmanaged(TypeId, void),
) !TypeId {
    if (cache.array_proto_by_elem.get(.{ .elem = elem, .flat_elem = flat_elem, .concat_item = concat_item })) |cached| return cached;

    const number_t = types.Primitive.number_t;
    const boolean_t = types.Primitive.boolean_t;
    const string_t = types.Primitive.string_t;
    const undef_t = types.Primitive.undefined_t;
    const void_t = types.Primitive.void_t;
    const any_t = types.Primitive.any;
    const unknown_t = types.Primitive.unknown;
    const optional_number_t = try ti.internUnion(&[_]TypeId{ number_t, undef_t });
    const sig_to_string = try ti.internSignature(&[_]TypeId{}, string_t, false);

    // `T[]` itself — used as both receiver and return type for
    // `slice`, `filter`, `concat`, `reverse`, `sort`.
    const arr_t = try ti.internArrayType(sint, elem);
    // `T | undefined` — return for `pop`, `find`.
    const t_or_undef = try ti.internUnion(&[_]TypeId{ elem, undef_t });

    // A result type-parameter `U` for the generic callback
    // methods (`map<U>`, `flatMap<U>`, `reduce<U>`). Unconstrained with
    // no default, so call-site inference (inferFromPair on the callback
    // return for map/flatMap, or on `reduce`'s initial-value argument)
    // is what binds it. The array-proto shape is cached per element type;
    // #962 tracks the remaining cross-declaration collision for a separate
    // in-source generic named `U`.
    const u_tp = try ti.internTypeParameter(try sint.intern("U"), types.Primitive.none, types.Primitive.none);
    // `U[]` — return type for the generic `map` / `flatMap`.
    const u_arr = try ti.internArrayType(sint, u_tp);

    // Callback signatures.
    // `(value: T, index: number, array: T[]) => U` — used by map. The callback's return
    // type drives inference of `U`: a string-returning callback makes
    // `arr.map(...)` resolve to `string[]` instead of `any[]`.
    const cb_t_u = try ti.internSignature(&[_]TypeId{ elem, number_t, arr_t }, u_tp, false);
    // lib.es2019.array declares `flatMap<U, This = undefined>`; the
    // callback's `this` is inferred from the optional second argument.
    const flat_map_this_tp = try ti.internFreshTypeParameterWithVariance(
        try sint.intern("This"),
        types.Primitive.none,
        undef_t,
        .bivariant,
    );
    const optional_flat_map_this = try ti.internUnion(&.{ flat_map_this_tp, undef_t });
    // The callback returns a scalar or ReadonlyArray<U>. The readonly
    // container is distinct from the mutable U[] result of flatMap itself.
    const readonly_u_arr = try ti.internObjectTypeWithIndex(&.{.{
        .name = try sint.intern("length"),
        .type = number_t,
        .is_optional = false,
        .is_readonly = true,
        .is_method = false,
    }}, types.Primitive.none, u_tp);
    const u_or_u_arr = try ti.internUnion(&[_]TypeId{ u_tp, readonly_u_arr });
    const cb_t_u_or_arr = try ti.internSignatureWithThisType(
        &[_]TypeId{ elem, number_t, arr_t },
        u_or_u_arr,
        false,
        false,
        flat_map_this_tp,
    );
    // `(value: T, index: number, array: T[]) => unknown` — used by filter / find, matching lib.d.ts
    // predicate overloads that accept truthy non-boolean returns. Current
    // lib.d.ts uses the same return type for every / some.
    const cb_t_unknown = try ti.internSignature(&[_]TypeId{ elem, number_t, arr_t }, unknown_t, false);
    // lib.es5.d.ts places the type-predicate filter overload before the
    // ordinary unknown-returning callback. The checker records its predicate
    // metadata when the synthetic member is resolved.
    const narrowed_tp = try ti.internFreshTypeParameterWithVariance(
        try sint.intern("S"),
        elem,
        types.Primitive.none,
        .bivariant,
    );
    const narrowed_arr = try ti.internArrayType(sint, narrowed_tp);
    const narrowed_or_undef = try ti.internUnion(&[_]TypeId{ narrowed_tp, undef_t });
    const cb_t_guard = try ti.internSignature(&[_]TypeId{ elem, number_t, arr_t }, boolean_t, false);
    // `(value: T, index: number, array: T[]) => void` — used by forEach.
    const cb_t_void = try ti.internSignature(&[_]TypeId{ elem, number_t, arr_t }, void_t, false);
    // `(a: T, b: T) => number` — used by sort.
    const cb_tt_num = try ti.internSignature(&[_]TypeId{ elem, elem }, number_t, false);
    try cache.sort_comparator_signatures.put(gpa, cb_tt_num, {});
    // `(prev: T, cur: T, index: number, array: T[]) => T` — no-initial-value reducer callback
    // for reduce / reduceRight. This overload returns the array element
    // type, matching lib.d.ts and the compiler corpus' `genericReduce`.
    const cb_reduce_no_init = try ti.internSignature(&[_]TypeId{ elem, elem, number_t, arr_t }, elem, false);
    // `(prev: U, cur: T, index: number, array: T[]) => U` — reducer
    // callback for reduce / reduceRight.
    const cb_reduce = try ti.internSignature(&[_]TypeId{ u_tp, elem, number_t, arr_t }, u_tp, false);

    // Method signatures.
    // `push(...items: T[]): number` accepts both zero/multiple scalar
    // arguments and an array spread. Keep the parameter array-shaped and
    // register the signature as variadic, matching `unshift` below.
    const sig_push = try ti.internSignature(&[_]TypeId{arr_t}, number_t, false);
    try rest_set.put(gpa, sig_push, {});
    const sig_pop = try ti.internSignature(&[_]TypeId{}, t_or_undef, false);
    // `map<U>(cb: (value: T) => U): U[]`.
    const sig_map = try ti.internSignature(&[_]TypeId{ cb_t_u, any_t }, u_arr, false);
    // `flatMap<U>(cb: (value: T) => U | ReadonlyArray<U>): U[]` — the callback
    // may return either a single value or an array; flatMap flattens
    // one level so the result is always `U[]`. Without the union the
    // common `arr.flatMap(x => [a, b])` shape tripped TS2322.
    const sig_flatMap = try ti.internSignature(&[_]TypeId{ cb_t_u_or_arr, optional_flat_map_this }, u_arr, false);
    try cache.flat_map_type_params.put(gpa, sig_flatMap, .{
        .type_params = .{ u_tp, flat_map_this_tp },
        .readonly_callback_array = readonly_u_arr,
    });
    // TypeScript's callback methods accept an optional, unconstrained
    // thisArg. Their one required argument is recorded by the checker.
    const sig_filter_guard = try ti.internSignature(&[_]TypeId{ cb_t_guard, any_t }, narrowed_arr, false);
    const sig_filter = try ti.internSignature(&[_]TypeId{ cb_t_unknown, any_t }, arr_t, false);
    const sig_forEach = try ti.internSignature(&[_]TypeId{ cb_t_void, any_t }, void_t, false);
    const sig_every_guard = try ti.internSignature(&[_]TypeId{ cb_t_guard, any_t }, boolean_t, false);
    try cache.every_guard_type_params.put(gpa, sig_every_guard, narrowed_tp);
    const sig_every = try ti.internSignature(&[_]TypeId{ cb_t_unknown, any_t }, boolean_t, false);
    const sig_some = try ti.internSignature(&[_]TypeId{ cb_t_unknown, any_t }, boolean_t, false);
    // `includes(searchElement: T, fromIndex?: number): boolean`. The
    // optional fromIndex was missing; upstream lib.d.ts declares it.
    const sig_includes = try ti.internSignature(&[_]TypeId{ elem, optional_number_t }, boolean_t, false);
    // `indexOf(searchElement: T, fromIndex?: number): number`. Same
    // upstream shape as `lastIndexOf` (which already had fromIndex).
    const sig_indexOf = try ti.internSignature(&[_]TypeId{ elem, optional_number_t }, number_t, false);
    const sig_slice = try ti.internSignature(&[_]TypeId{ optional_number_t, optional_number_t }, arr_t, false);
    // `join(separator?: string): string` — the separator is optional;
    // upstream defaults to `,`. We declared it required, tripping
    // TS2554 on `arr.join()` with no args.
    const optional_string_t = try ti.internUnion(&[_]TypeId{ string_t, undef_t });
    const sig_join = try ti.internSignature(&[_]TypeId{optional_string_t}, string_t, false);
    const sig_find_guard = try ti.internSignature(&[_]TypeId{ cb_t_guard, any_t }, narrowed_or_undef, false);
    const sig_find = try ti.internSignature(&[_]TypeId{ cb_t_unknown, any_t }, t_or_undef, false);
    // Preserve lib.d.ts's two concat overloads so failed calls report
    // against an overload set instead of collapsing to a single TS2345.
    const concat_item_t = if (concat_item == types.Primitive.none) arr_t else concat_item;
    const concat_array_rest = try ti.internArrayType(sint, concat_item_t);
    const sig_concat_arrays = try ti.internSignature(&[_]TypeId{concat_array_rest}, arr_t, false);
    try rest_set.put(gpa, sig_concat_arrays, {});
    try cache.lib_param_names.put(gpa, sig_concat_arrays, &.{"items"});
    // `concat(...items: (T | ConcatArray<T>)[]): T[]` accepts both individual
    // values and arrays of values as varargs.
    const t_or_arr_t = try ti.internUnion(&[_]TypeId{ elem, concat_item_t });
    const concat_rest_arr = try ti.internArrayType(sint, t_or_arr_t);
    const sig_concat = try ti.internSignature(&[_]TypeId{concat_rest_arr}, arr_t, false);
    try rest_set.put(gpa, sig_concat, {});
    try cache.lib_param_names.put(gpa, sig_concat, &.{"items"});
    const sig_reverse = try ti.internSignature(&[_]TypeId{}, arr_t, false);
    // `sort(compareFn?: (a: T, b: T) => number): T[]` — the comparator
    // is optional; upstream defaults to a string-coerce comparator.
    // We declared it required, tripping TS2554 on `arr.sort()`.
    const optional_cb_tt_num = try ti.internUnion(&[_]TypeId{ cb_tt_num, undef_t });
    const sig_sort = try ti.internSignature(&[_]TypeId{optional_cb_tt_num}, arr_t, false);
    const sig_to_array = try ti.internSignature(&[_]TypeId{}, arr_t, false);
    // ES2023 copying methods return a fresh mutable T[] even when the
    // receiver is ReadonlyArray<T>. The item-taking toSpliced overload has
    // a required deleteCount; its no-items overload permits omitting it.
    const sig_to_spliced_items = try ti.internSignature(&[_]TypeId{ number_t, number_t, arr_t }, arr_t, false);
    try rest_set.put(gpa, sig_to_spliced_items, {});
    const sig_to_spliced_simple = try ti.internSignature(&[_]TypeId{ number_t, optional_number_t }, arr_t, false);
    const sig_with = try ti.internSignature(&[_]TypeId{ number_t, elem }, arr_t, false);
    const key_iterator = try iteratorObjectType(ti, sint, number_t, false);
    // Array.entries() yields [index, value] pairs, not `any`. Keep the
    // index and element types distinct so both mutable and readonly
    // receivers retain their admitted source element type downstream.
    const entry_tuple = try internTuple(ti, sint, &.{ number_t, elem });
    const entry_iterator = try iteratorObjectType(ti, sint, entry_tuple, false);
    const value_iterator = try iteratorObjectType(ti, sint, elem, false);
    const sig_keys = try ti.internSignature(&[_]TypeId{}, key_iterator, false);
    const sig_entries = try ti.internSignature(&[_]TypeId{}, entry_iterator, false);
    const sig_values = try ti.internSignature(&[_]TypeId{}, value_iterator, false);
    const sig_iterator = sig_values;

    // `reduce<U>(cb: (acc: U, cur: T) => U, init: U): U` (and
    // reduceRight). U is inferred from the initial-value argument and
    // reinforced by the callback's accumulator/return positions. Keep
    // this first so plain member lookup still exposes the generic
    // signature for explicit `reduce<T>(..., init)` calls; overloaded
    // member-call resolution walks the duplicate member entries below.
    const sig_reduce = try ti.internSignature(&[_]TypeId{ cb_reduce, u_tp }, u_tp, false);
    const sig_reduce_no_init = try ti.internSignature(&[_]TypeId{cb_reduce_no_init}, elem, false);
    // `findIndex(pred): number` / `findLastIndex(pred): number`.
    const sig_find_index = try ti.internSignature(&[_]TypeId{ cb_t_unknown, any_t }, number_t, false);
    // `findLast(pred): T | undefined` (es2023).
    const sig_find_last_guard = try ti.internSignature(&[_]TypeId{ cb_t_guard, any_t }, narrowed_or_undef, false);
    const sig_find_last = try ti.internSignature(&[_]TypeId{ cb_t_unknown, any_t }, t_or_undef, false);
    // `lastIndexOf(searchElement: T, fromIndex?: number): number`.
    const sig_last_index_of = try ti.internSignature(&[_]TypeId{ elem, optional_number_t }, number_t, false);
    // `at(index: number): T | undefined` (es2022).
    const sig_at = try ti.internSignature(&[_]TypeId{number_t}, t_or_undef, false);
    // `FlatArray<A, 1>` distributes over union elements. Keep each
    // constituent's result before forming the output array; widening the
    // whole union to `any` loses both valid and invalid assignments.
    const flat_ret = try ti.internArrayType(sint, flat_elem);
    const sig_flat = try ti.internSignature(&[_]TypeId{optional_number_t}, flat_ret, false);
    try cache.flat_signatures.put(gpa, sig_flat, {});
    // `fill(value: T, start?: number, end?: number): T[]`.
    const sig_fill = try ti.internSignature(&[_]TypeId{ elem, optional_number_t, optional_number_t }, arr_t, false);
    // `copyWithin(target: number, start: number, end?: number): T[]`.
    const sig_copy_within = try ti.internSignature(&[_]TypeId{ number_t, number_t, optional_number_t }, arr_t, false);
    // `shift(): T | undefined`.
    const sig_shift = try ti.internSignature(&[_]TypeId{}, t_or_undef, false);
    // `unshift(...items: T[]): number` — the trailing `T[]` param is
    // registered in `rest_set` so call-site arity expands it to 0+ `T`
    // args (mirrors how `Math.max` is modeled).
    const sig_unshift = try ti.internSignature(&[_]TypeId{arr_t}, number_t, false);
    try rest_set.put(gpa, sig_unshift, {});
    // `splice(start: number, deleteCount?: number, ...items: T[]): T[]`.
    // The trailing `T[]` param is the rest binder — using `arr_t`
    // (T[]) instead of `any_arr` preserves type safety on inserted
    // items so `nums.splice(0, 1, "x")` correctly fires TS2345.
    const sig_splice = try ti.internSignature(&[_]TypeId{ number_t, optional_number_t, arr_t }, arr_t, false);
    try rest_set.put(gpa, sig_splice, {});

    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("length"), .type = number_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("toString"), .type = sig_to_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toLocaleString"), .type = sig_to_string, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("push"), .type = sig_push, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("pop"), .type = sig_pop, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("map"), .type = sig_map, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("flatMap"), .type = sig_flatMap, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("filter"), .type = sig_filter_guard, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("filter"), .type = sig_filter, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("forEach"), .type = sig_forEach, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("every"), .type = sig_every_guard, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("every"), .type = sig_every, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("some"), .type = sig_some, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("includes"), .type = sig_includes, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("indexOf"), .type = sig_indexOf, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("slice"), .type = sig_slice, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("join"), .type = sig_join, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("find"), .type = sig_find_guard, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("find"), .type = sig_find, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("concat"), .type = sig_concat_arrays, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("concat"), .type = sig_concat, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("reverse"), .type = sig_reverse, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("sort"), .type = sig_sort, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toSorted"), .type = sig_sort, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toReversed"), .type = sig_to_array, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toSpliced"), .type = sig_to_spliced_items, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toSpliced"), .type = sig_to_spliced_simple, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("with"), .type = sig_with, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("values"), .type = sig_values, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("keys"), .type = sig_keys, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("entries"), .type = sig_entries, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("Symbol.iterator"), .type = sig_iterator, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("reduce"), .type = sig_reduce, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("reduce"), .type = sig_reduce_no_init, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("reduceRight"), .type = sig_reduce, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("reduceRight"), .type = sig_reduce_no_init, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("findIndex"), .type = sig_find_index, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("findLast"), .type = sig_find_last_guard, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("findLast"), .type = sig_find_last, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("findLastIndex"), .type = sig_find_index, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("lastIndexOf"), .type = sig_last_index_of, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("at"), .type = sig_at, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("flat"), .type = sig_flat, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("fill"), .type = sig_fill, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("copyWithin"), .type = sig_copy_within, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("shift"), .type = sig_shift, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("unshift"), .type = sig_unshift, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("splice"), .type = sig_splice, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    var proto_members: std.ArrayListUnmanaged(types.ObjectMember) = .empty;
    defer proto_members.deinit(gpa);
    try proto_members.appendSlice(gpa, &m);
    try proto_members.append(gpa, .{
        .name = try sint.intern("Symbol.unscopables"),
        .key_type = try ti.internUniqueSymbol(.{ .name = try sint.intern("Symbol.unscopables") }),
        .type = try arrayUnscopablesFlags(ti, sint, gpa, &m),
        .is_optional = false,
        .is_readonly = true,
        .is_method = false,
    });
    const proto = try ti.internObjectType(proto_members.items);
    try cache.array_proto_by_elem.put(gpa, .{ .elem = elem, .flat_elem = flat_elem, .concat_item = concat_item }, proto);
    return proto;
}

fn readonlyArrayCallbackSignature(
    ti: *interner_mod.Interner,
    gpa: std.mem.Allocator,
    signature: TypeId,
    element: TypeId,
    readonly_array: TypeId,
) !TypeId {
    if (!ti.isSignature(signature)) return signature;
    const params = ti.signatureParams(signature);
    const updated = try gpa.dupe(TypeId, params);
    defer gpa.free(updated);
    var changed = false;
    for (updated) |*param| {
        if (!ti.isSignature(param.*)) continue;
        const callback_params = ti.signatureParams(param.*);
        if (callback_params.len < 3 or
            ti.objectNumberIndex(callback_params[callback_params.len - 1]) != element) continue;
        const callback_return = ti.signatureReturn(param.*) orelse continue;
        const readonly_params = try gpa.dupe(TypeId, callback_params);
        defer gpa.free(readonly_params);
        readonly_params[readonly_params.len - 1] = readonly_array;
        param.* = try ti.internSignature(readonly_params, callback_return, false);
        changed = true;
    }
    if (!changed) return signature;
    return ti.internSignature(updated, ti.signatureReturn(signature) orelse types.Primitive.any, false);
}

/// The members common to TypeScript's `ReadonlyArray<T>` and the synthetic
/// `Array<T>` prototype above. Additional declarations on `ReadonlyArray`
/// are resolved by the checker from the appropriate interface, not from
/// `Array<T>` or by treating an absent mutator as a diagnostic special case.
pub fn readonlyArrayProto(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    gpa: std.mem.Allocator,
    elem: TypeId,
    flat_elem: TypeId,
    readonly_array: TypeId,
    concat_item: TypeId,
    rest_set: *std.AutoHashMapUnmanaged(TypeId, void),
) !TypeId {
    if (cache.readonly_array_proto_by_elem.get(.{ .elem = elem, .flat_elem = flat_elem, .concat_item = concat_item })) |cached| return cached;
    const mutable = try arrayProto(cache, ti, sint, gpa, elem, flat_elem, concat_item, rest_set);
    // Keep the declaration order of ReadonlyArray across lib.es5 and the
    // later array libraries. Missing-property diagnostics use this order;
    // Array<T>'s mutable declaration has a different method order.
    const readonly_order = [_][]const u8{
        "length",  "toString",    "toLocaleString",  "concat",     "join",      "slice",
        "indexOf", "lastIndexOf", "every",           "some",       "forEach",   "map",
        "filter",  "reduce",      "reduceRight",     "find",       "findIndex", "entries",
        "keys",    "values",      "Symbol.iterator", "includes",   "flatMap",   "flat",
        "at",      "findLast",    "findLastIndex",   "toReversed", "toSorted",  "toSpliced",
        "with",
    };
    var members: std.ArrayListUnmanaged(types.ObjectMember) = .empty;
    defer members.deinit(gpa);
    const mutable_members = try gpa.dupe(types.ObjectMember, ti.objectMembers(mutable));
    defer gpa.free(mutable_members);
    for (readonly_order) |name| {
        for (mutable_members) |member| {
            if (!std.mem.eql(u8, sint.get(member.name), name)) continue;
            var inherited = member;
            if (std.mem.eql(u8, name, "length")) inherited.is_readonly = true;
            // lib.es2019.array.d.ts declares flatMap's callback array as T[]
            // even on ReadonlyArray<T>; the es5 callbacks use readonly T[].
            if (inherited.is_method and !std.mem.eql(u8, name, "flatMap")) {
                inherited.type = try readonlyArrayCallbackSignature(ti, gpa, inherited.type, elem, readonly_array);
            }
            if (cache.every_guard_type_params.get(member.type)) |narrowed| {
                try cache.every_guard_type_params.put(gpa, inherited.type, narrowed);
            }
            if (cache.flat_signatures.contains(member.type)) {
                try cache.flat_signatures.put(gpa, inherited.type, {});
            }
            try members.append(gpa, inherited);
        }
    }
    try members.append(gpa, .{
        .name = try sint.intern("Symbol.unscopables"),
        .key_type = try ti.internUniqueSymbol(.{ .name = try sint.intern("Symbol.unscopables") }),
        .type = try arrayUnscopablesFlags(ti, sint, gpa, members.items),
        .is_optional = false,
        .is_readonly = true,
        .is_method = false,
    });
    const proto = try ti.internObjectType(members.items);
    try cache.readonly_array_proto_by_elem.put(gpa, .{ .elem = elem, .flat_elem = flat_elem, .concat_item = concat_item }, proto);
    return proto;
}

/// The only member of the marker that `thisTypeMarker` makes.
pub const this_type_marker_name = "__home_this_type";

/// Build (or fetch from cache) the `Object` global — the namespace
/// shape carrying `keys / values / entries / assign / create` plus
/// `Object.prototype` for common borrowed-method patterns such as
/// `Object.prototype.hasOwnProperty.call(...)`.
/// The checker's `ThisType<T>` encoding: an optional readonly marker member
/// that the checker's `this_type_markers` maps back to `T`. Each call makes a
/// new type, which the caller must register as a marker.
pub fn thisTypeMarker(
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    this_t: TypeId,
) !TypeId {
    return ti.internObjectType(&[_]types.ObjectMember{.{
        .name = try sint.intern(this_type_marker_name),
        .type = this_t,
        .is_optional = true,
        .is_readonly = true,
        .is_method = false,
    }});
}

/// lib.es5 `PropertyDescriptor`. Its `get` and `set` members give the
/// accessors of a descriptor literal their contextual signatures.
fn propertyDescriptorType(ti: *interner_mod.Interner, sint: *string_interner.Interner) !TypeId {
    const any_t = types.Primitive.any;
    const boolean_t = types.Primitive.boolean_t;
    const sig_get = try ti.internSignature(&[_]TypeId{}, any_t, false);
    const sig_set = try ti.internSignature(&[_]TypeId{any_t}, types.Primitive.void_t, false);
    return ti.internObjectType(&[_]types.ObjectMember{
        .{ .name = try sint.intern("configurable"), .type = boolean_t, .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("enumerable"), .type = boolean_t, .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("value"), .type = any_t, .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("writable"), .type = boolean_t, .is_optional = true, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("get"), .type = sig_get, .is_optional = true, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("set"), .type = sig_set, .is_optional = true, .is_readonly = false, .is_method = true },
    });
}

pub fn objectGlobal(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.object_global != types.Primitive.none) return cache.object_global;

    const string_t = types.Primitive.string_t;
    const any_t = types.Primitive.any;
    const boolean_t = types.Primitive.boolean_t;
    const property_key_t = try ti.internUnion(&.{ string_t, types.Primitive.number_t, types.Primitive.symbol_t });

    const string_arr = try ti.internArrayType(sint, string_t);
    const any_arr = try ti.internArrayType(sint, any_t);

    // `Object.keys(o: any): string[]`
    const sig_keys = try ti.internSignature(&[_]TypeId{any_t}, string_arr, false);
    // `Object.values(o: {}): any[]`, after the generic overload below.
    const sig_values_fallback = try ti.internSignature(&[_]TypeId{any_t}, any_arr, false);
    // Keep the generic record/array-like overload before the {} fallback.
    // Both results retain fixed tuple positions for destructuring.
    const string_any_tuple = try internTuple(ti, sint, &[_]TypeId{ string_t, any_t });
    cache.object_entries_fallback_tuple = string_any_tuple;
    const string_any_tuple_arr = try ti.internArrayType(sint, string_any_tuple);
    const empty_object = try ti.internObjectType(&.{});
    const sig_entries_fallback = try ti.internSignature(&.{empty_object}, string_any_tuple_arr, false);
    const entries_parameter = try ti.internFreshTypeParameterWithFlags(try sint.intern("T"), types.Primitive.none, types.Primitive.none, .bivariant, false);
    cache.object_entries_parameter = entries_parameter;
    const entries_record = try ti.internObjectTypeWithIndex(&.{}, entries_parameter, types.Primitive.none);
    const entries_array_like = try ti.internObjectTypeWithIndex(&.{
        .{ .name = try sint.intern("length"), .type = types.Primitive.number_t, .is_optional = false, .is_readonly = true, .is_method = false },
    }, types.Primitive.none, entries_parameter);
    const entries_argument = try ti.internUnion(&.{ entries_record, entries_array_like });
    const entries_tuple = try internTuple(ti, sint, &.{ string_t, entries_parameter });
    cache.object_entries_tuple = entries_tuple;
    const entries_array = try ti.internArrayType(sint, entries_tuple);
    const sig_entries = try ti.internSignature(&.{entries_argument}, entries_array, false);
    cache.object_entries_signature = sig_entries;
    // `Object.values<T>(o: { [s: string]: T } | ArrayLike<T>): T[]`
    const sig_values = try ti.internSignature(&.{entries_argument}, try ti.internArrayType(sint, entries_parameter), false);
    cache.object_values_signature = sig_values;
    // `Object.assign(...)` is variadic in lib.d.ts. Model the common
    // overload arities used by conformance while leaving the return
    // loose (`any`) until generic intersection returns are wired here.
    const sig_assign2 = try ti.internSignature(&[_]TypeId{ any_t, any_t }, any_t, false);
    const sig_assign3 = try ti.internSignature(&[_]TypeId{ any_t, any_t, any_t }, any_t, false);
    const sig_assign4 = try ti.internSignature(&[_]TypeId{ any_t, any_t, any_t, any_t }, any_t, false);
    const sig_assign = try ti.internIntersection(&[_]TypeId{ sig_assign2, sig_assign3, sig_assign4 });
    // `Object.defineProperty(o, key, attributes: PropertyDescriptor & ThisType<any>): any`.
    cache.object_descriptor_this_marker = try thisTypeMarker(ti, sint, any_t);
    const descriptor_attributes_t = try ti.internIntersection(&[_]TypeId{
        try propertyDescriptorType(ti, sint),
        cache.object_descriptor_this_marker,
    });
    const sig_define_property = try ti.internSignature(&[_]TypeId{ any_t, any_t, descriptor_attributes_t }, any_t, false);
    // `Object.create(o, properties?): any` — lib.es5 declares both the
    // one-argument and the property-descriptor-map overloads.
    const optional_properties_t = try ti.internUnion(&[_]TypeId{ any_t, types.Primitive.undefined_t });
    const sig_create = try ti.internSignature(&[_]TypeId{ any_t, optional_properties_t }, any_t, false);
    const sig_has_own_property = try ti.internSignature(&[_]TypeId{property_key_t}, boolean_t, false);
    const sig_to_string = try ti.internSignature(&[_]TypeId{}, string_t, false);
    // `Object.getOwnPropertyNames(o): string[]`.
    const sig_own_names = try ti.internSignature(&[_]TypeId{any_t}, string_arr, false);
    // `Object.getOwnPropertySymbols(o): symbol[]` — modeled `any[]`.
    const sig_own_symbols = try ti.internSignature(&[_]TypeId{any_t}, any_arr, false);
    // `Object.freeze(o): T` / `seal` / `preventExtensions` — return the
    // argument; modeled `(o: any): any`.
    const sig_identity = try ti.internSignature(&[_]TypeId{any_t}, any_t, false);
    // `Object.isFrozen(o): boolean` / `isSealed` / `isExtensible`.
    const sig_any_bool = try ti.internSignature(&[_]TypeId{any_t}, boolean_t, false);
    // `Object.getOwnPropertyDescriptor(o, key): PropertyDescriptor | undefined`.
    const sig_own_descriptor = try ti.internSignature(&[_]TypeId{ any_t, any_t }, any_t, false);
    // `Object.getPrototypeOf(o): any` / `setPrototypeOf(o, proto): any`.
    const sig_get_proto = try ti.internSignature(&[_]TypeId{any_t}, any_t, false);
    const sig_set_proto = try ti.internSignature(&[_]TypeId{ any_t, any_t }, any_t, false);
    // `Object.fromEntries<T = any>(entries: Iterable<readonly [PropertyKey, T]>):
    // { [k: string]: T }` (es2019). The generic overload would bind `T`
    // from the entry tuples' value position, but the loose `(entries: any)`
    // arg collapses `T` to `any`, so the faithful concrete result is the
    // string-indexed record `{ [k: string]: any }`. Modeled as an object
    // with a `string`-key index signature of `any` (better than plain
    // `any`: `Object.fromEntries(...).foo` resolves through the indexer
    // instead of returning a bare `any` with no shape).
    const from_entries_record = try ti.internObjectTypeWithIndex(&[_]types.ObjectMember{}, any_t, types.Primitive.none);
    const sig_from_entries = try ti.internSignature(&[_]TypeId{any_t}, from_entries_record, false);
    // `Object.defineProperties(o, descriptors): any`.
    const sig_define_properties = try ti.internSignature(&[_]TypeId{ any_t, any_t }, any_t, false);
    // `Object.is(a, b): boolean` (es2015).
    const sig_is = try ti.internSignature(&[_]TypeId{ any_t, any_t }, boolean_t, false);
    // `Object.getOwnPropertyDescriptors(o): any` (es2017).
    const sig_own_descriptors = try ti.internSignature(&[_]TypeId{any_t}, any_t, false);
    // `Object.hasOwn(o, key): boolean` (es2022) — replacement for
    // `Object.prototype.hasOwnProperty.call(o, key)`.
    const sig_has_own = try ti.internSignature(&[_]TypeId{ any_t, any_t }, boolean_t, false);
    // `Object.groupBy(items, callbackFn): Record<string, T[]>` (es2024).
    // Modeled `(any, any) => any` until typed records land.
    const sig_group_by = try ti.internSignature(&[_]TypeId{ any_t, any_t }, any_t, false);
    const prototype_members = [_]types.ObjectMember{
        .{ .name = try sint.intern("hasOwnProperty"), .type = sig_has_own_property, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("propertyIsEnumerable"), .type = sig_has_own_property, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toString"), .type = sig_to_string, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    const prototype_t = try ti.internObjectType(&prototype_members);

    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("prototype"), .type = prototype_t, .is_optional = false, .is_readonly = false, .is_method = false },
        .{ .name = try sint.intern("keys"), .type = sig_keys, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("values"), .type = sig_values, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("values"), .type = sig_values_fallback, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("entries"), .type = sig_entries, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("entries"), .type = sig_entries_fallback, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("assign"), .type = sig_assign, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("create"), .type = sig_create, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("defineProperty"), .type = sig_define_property, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("defineProperties"), .type = sig_define_properties, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("getOwnPropertyNames"), .type = sig_own_names, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("getOwnPropertySymbols"), .type = sig_own_symbols, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("getOwnPropertyDescriptor"), .type = sig_own_descriptor, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("getOwnPropertyDescriptors"), .type = sig_own_descriptors, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("getPrototypeOf"), .type = sig_get_proto, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("setPrototypeOf"), .type = sig_set_proto, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("fromEntries"), .type = sig_from_entries, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("freeze"), .type = sig_identity, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("isFrozen"), .type = sig_any_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("seal"), .type = sig_identity, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("isSealed"), .type = sig_any_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("preventExtensions"), .type = sig_identity, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("isExtensible"), .type = sig_any_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("is"), .type = sig_is, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("hasOwn"), .type = sig_has_own, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("groupBy"), .type = sig_group_by, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.object_global = try ti.internObjectType(&m);
    return cache.object_global;
}

/// Build (or fetch from cache) the `Array` global — currently the
/// static `isArray` predicate used by both expression checking and
/// control-flow narrowing.
pub fn arrayGlobal(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    gpa: std.mem.Allocator,
    rest_set: *std.AutoHashMapUnmanaged(TypeId, void),
) !TypeId {
    if (cache.array_global != types.Primitive.none) return cache.array_global;

    const any_t = types.Primitive.any;
    const boolean_t = types.Primitive.boolean_t;
    const sig_is_array = try ti.internSignature(&[_]TypeId{any_t}, boolean_t, false);
    const any_arr = try ti.internArrayType(sint, any_t);
    const sig_array_call = try ti.internSignature(&[_]TypeId{any_arr}, any_arr, false);
    const sig_array_construct = try ti.internSignature(&[_]TypeId{any_arr}, any_arr, true);
    try rest_set.put(gpa, sig_array_call, {});
    try rest_set.put(gpa, sig_array_construct, {});
    // `Array.of` / `Array.from` — generic in lib.d.ts:
    // `of<T>(...items: T[]): T[]`, `from<T>(src): T[]` and
    // `from<T, U>(src, mapfn, thisArg?): U[]`. The binders here are what let
    // a call supply explicit type arguments; a call without them is resolved
    // from its arguments at the call site, where they are known. `from`'s
    // source parameter stays `any`, which is the one place the model is still
    // loose: nothing infers `T` from it, so an argument keeps whatever
    // diagnostic it already had. The optional `mapfn` and `thisArg` of the
    // lib overloads are preserved so `Array.from(set, (value) => ...)`
    // neither trips TS2554 nor leaves the callback parameter uncontextual.
    const number_t = types.Primitive.number_t;
    const undefined_t = types.Primitive.undefined_t;
    const t_name = try sint.intern("T");
    const u_name = try sint.intern("U");
    // `of` is a rest signature, so every arity is legal — including no
    // arguments at all and a spread argument; a single fixed parameter
    // rejected all three. Signatures are not interned by structure, so
    // sharing a shape with the `Array(...)` call signature still yields a
    // distinct identity to recognize.
    const of_tp = try ti.internTypeParameter(t_name, types.Primitive.none, types.Primitive.none);
    const of_items = try ti.internArrayType(sint, of_tp);
    const sig_of = try ti.internSignature(&[_]TypeId{of_items}, of_items, false);
    try rest_set.put(gpa, sig_of, {});
    // `U` defaults to `T`, so the single signature covers both overloads:
    // one explicit type argument leaves the result `T[]`, two make it `U[]`.
    const from_tp = try ti.internTypeParameter(t_name, types.Primitive.none, types.Primitive.none);
    const from_result_tp = try ti.internTypeParameter(u_name, types.Primitive.none, from_tp);
    const from_result = try ti.internArrayType(sint, from_result_tp);
    const sig_map_fn = try ti.internSignature(&[_]TypeId{ from_tp, number_t }, from_result_tp, false);
    const optional_map_fn = try ti.internUnion(&[_]TypeId{ sig_map_fn, undefined_t });
    const optional_any = try ti.internUnion(&[_]TypeId{ any_t, undefined_t });
    const sig_from = try ti.internSignature(&[_]TypeId{ any_t, optional_map_fn, optional_any }, from_result, false);
    cache.array_of_type_param = of_tp;
    cache.array_from_type_params = .{ from_tp, from_result_tp };
    // Both results are generic in lib.d.ts. The element type lives in the
    // arguments, so the checker resolves it at the call site and needs these
    // identities to tell its own static from a user-declared one.
    cache.array_of_signature = sig_of;
    cache.array_from_signature = sig_from;
    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("__call"), .type = sig_array_call, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("__construct"), .type = sig_array_construct, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("isArray"), .type = sig_is_array, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("from"), .type = sig_from, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("of"), .type = sig_of, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("prototype"), .type = any_arr, .is_optional = false, .is_readonly = false, .is_method = false },
    };
    cache.array_global = try ti.internObjectType(&m);
    return cache.array_global;
}

/// Build (or fetch from cache) the `Math` global — the namespace
/// shape carrying the common numeric constants and helpers.
///
/// `Math.max` / `Math.min` are variadic (`(...n: number[]): number`).
/// We model them as `(n: number[]): number` and register the resulting
/// signature ids in `rest_set` so call-site arity checking treats the
/// trailing slot as a rest binder (0+ `number` args).
pub fn mathGlobal(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    gpa: std.mem.Allocator,
    rest_set: *std.AutoHashMapUnmanaged(TypeId, void),
) !TypeId {
    if (cache.math_global != types.Primitive.none) return cache.math_global;

    const number_t = types.Primitive.number_t;

    // `number[]` — used as the rest-slot type for `max` / `min`.
    const number_arr = try ti.internArrayType(sint, number_t);

    // `(): number`
    const sig_ret_num = try ti.internSignature(&[_]TypeId{}, number_t, false);
    // `(x: number): number`
    const sig_num_num = try ti.internSignature(&[_]TypeId{number_t}, number_t, false);
    // `(x: number, y: number): number`
    const sig_num2_num = try ti.internSignature(&[_]TypeId{ number_t, number_t }, number_t, false);
    // `(...n: number[]): number` — modeled with a single `number[]`
    // param + a rest-set entry so call-site checking expands it.
    const sig_rest_num = try ti.internSignature(&[_]TypeId{number_arr}, number_t, false);
    try rest_set.put(gpa, sig_rest_num, {});

    const m = [_]types.ObjectMember{
        // Numeric constants (read-only).
        .{ .name = try sint.intern("PI"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("E"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("LN2"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("LN10"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("LOG2E"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("LOG10E"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("SQRT2"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("SQRT1_2"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        // Existing methods.
        .{ .name = try sint.intern("abs"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("floor"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("ceil"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("round"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("sqrt"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("pow"), .type = sig_num2_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("max"), .type = sig_rest_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("min"), .type = sig_rest_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("random"), .type = sig_ret_num, .is_optional = false, .is_readonly = false, .is_method = true },
        // ES2015+ method additions — all `(x: number): number` or
        // `(x: number, y: number): number` shape, except `hypot`
        // which is variadic like `max` / `min`.
        .{ .name = try sint.intern("log"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("log2"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("log10"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("log1p"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("exp"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("expm1"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("sin"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("cos"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("tan"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("asin"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("acos"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("atan"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("atan2"), .type = sig_num2_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("sinh"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("cosh"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("tanh"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("asinh"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("acosh"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("atanh"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("sign"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("trunc"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("cbrt"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("fround"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("clz32"), .type = sig_num_num, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("imul"), .type = sig_num2_num, .is_optional = false, .is_readonly = false, .is_method = true },
        // `hypot(...values: number[]): number` — variadic like max/min.
        .{ .name = try sint.intern("hypot"), .type = sig_rest_num, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.math_global = try ti.internObjectType(&m);
    return cache.math_global;
}

/// Build (or fetch from cache) the `JSON` global namespace.
/// Models `JSON.parse(text, reviver?)` and `JSON.stringify(value,
/// replacer?, space?)`. Return / argument types are loose (`any` /
/// `string`) — exact JSON-value typing requires recursive type
/// machinery; the modeled shape unblocks the most common call
/// sites that previously fired TS2339.
pub fn jsonGlobal(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.json_global != types.Primitive.none) return cache.json_global;

    const string_t = types.Primitive.string_t;
    const any_t = types.Primitive.any;
    const number_t = types.Primitive.number_t;
    const undef_t = types.Primitive.undefined_t;

    const optional_any = try ti.internUnion(&[_]TypeId{ any_t, undef_t });
    // The third arg to `JSON.stringify` is `string | number | null | undefined`.
    const string_or_number = try ti.internUnion(&[_]TypeId{ string_t, number_t });
    const null_t = types.Primitive.null_t;
    const replacer_t = try ti.internUnion(&[_]TypeId{ any_t, null_t, undef_t });
    const optional_string_or_number = try ti.internUnion(&[_]TypeId{ string_or_number, null_t, undef_t });

    // `parse(text: string, reviver?: any): any`
    const sig_parse = try ti.internSignature(&[_]TypeId{ string_t, optional_any }, any_t, false);
    // `stringify(value: any, replacer?: any, space?: string | number): string`
    // Upstream has 4 overloads; the most-used 3-arg shape covers the
    // common cases. `replacer` is unioned with `null | undefined` so the
    // single-arg form (`JSON.stringify(x)`) still typechecks.
    const sig_stringify = try ti.internSignature(&[_]TypeId{ any_t, replacer_t, optional_string_or_number }, string_t, false);

    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("parse"), .type = sig_parse, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("stringify"), .type = sig_stringify, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.json_global = try ti.internObjectType(&m);
    return cache.json_global;
}

/// Build (or fetch from cache) the `console` global. All four members
/// share the same `(...args: any[]): void` shape — modeled as a
/// single `any[]` param + rest-set entry.
pub fn consoleGlobal(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    gpa: std.mem.Allocator,
    rest_set: *std.AutoHashMapUnmanaged(TypeId, void),
) !TypeId {
    if (cache.console_global != types.Primitive.none) return cache.console_global;

    const any_t = types.Primitive.any;
    const void_t = types.Primitive.void_t;

    // `any[]`
    const any_arr = try ti.internArrayType(sint, any_t);
    // `(...args: any[]): void`
    const sig_log = try ti.internSignature(&[_]TypeId{any_arr}, void_t, false);
    try rest_set.put(gpa, sig_log, {});

    // `(): void` — no-arg helpers used by `console.groupEnd`,
    // `console.time*`, `console.dir` (with no args), `console.clear`.
    const sig_void_void = try ti.internSignature(&[_]TypeId{}, void_t, false);
    // `(label?: string): void` — used by `time` / `timeEnd` /
    // `timeLog` / `count` / `countReset` / `group` / `groupCollapsed`.
    const string_t = types.Primitive.string_t;
    const undef_t = types.Primitive.undefined_t;
    const optional_string = try ti.internUnion(&[_]TypeId{ string_t, undef_t });
    const sig_optional_label = try ti.internSignature(&[_]TypeId{optional_string}, void_t, false);

    const m = [_]types.ObjectMember{
        // Standard logging surface.
        .{ .name = try sint.intern("log"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("error"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("warn"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("info"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        // Debug / trace — same variadic shape.
        .{ .name = try sint.intern("debug"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("trace"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("dir"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("table"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("assert"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("dirxml"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        // Grouping (label?: string).
        .{ .name = try sint.intern("group"), .type = sig_optional_label, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("groupCollapsed"), .type = sig_optional_label, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("groupEnd"), .type = sig_void_void, .is_optional = false, .is_readonly = false, .is_method = true },
        // Timing.
        .{ .name = try sint.intern("time"), .type = sig_optional_label, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("timeEnd"), .type = sig_optional_label, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("timeLog"), .type = sig_log, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("timeStamp"), .type = sig_optional_label, .is_optional = false, .is_readonly = false, .is_method = true },
        // Counting.
        .{ .name = try sint.intern("count"), .type = sig_optional_label, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("countReset"), .type = sig_optional_label, .is_optional = false, .is_readonly = false, .is_method = true },
        // Misc.
        .{ .name = try sint.intern("clear"), .type = sig_void_void, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("profile"), .type = sig_optional_label, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("profileEnd"), .type = sig_optional_label, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.console_global = try ti.internObjectType(&m);
    return cache.console_global;
}

/// Build (or fetch from cache) the `Number` global — common static
/// constants (`MAX_VALUE`, `MIN_VALUE`, `MAX_SAFE_INTEGER`) and
/// predicate helpers (`isInteger`, `isFinite`).
pub fn numberGlobal(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.number_global != types.Primitive.none) return cache.number_global;

    const number_t = types.Primitive.number_t;
    const boolean_t = types.Primitive.boolean_t;
    const any_t = types.Primitive.any;

    // `(x: any): boolean`
    const sig_any_bool = try ti.internSignature(&[_]TypeId{any_t}, boolean_t, false);
    // `Number(value): number` (call/construct modeled loosely).
    const sig_number_call = try ti.internSignature(&[_]TypeId{any_t}, number_t, false);
    const sig_number_construct = try ti.internSignature(&[_]TypeId{any_t}, number_t, true);

    const string_t = types.Primitive.string_t;
    // `Number.parseInt(s, radix?): number`.
    const undef_t = types.Primitive.undefined_t;
    const opt_num = try ti.internUnion(&[_]TypeId{ number_t, undef_t });
    const sig_parse_int = try ti.internSignature(&[_]TypeId{ string_t, opt_num }, number_t, false);
    // `Number.parseFloat(s): number`.
    const sig_parse_float = try ti.internSignature(&[_]TypeId{string_t}, number_t, false);

    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("__call"), .type = sig_number_call, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("__construct"), .type = sig_number_construct, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("MAX_VALUE"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("MIN_VALUE"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("MAX_SAFE_INTEGER"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("MIN_SAFE_INTEGER"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("EPSILON"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("POSITIVE_INFINITY"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("NEGATIVE_INFINITY"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("NaN"), .type = number_t, .is_optional = false, .is_readonly = true, .is_method = false },
        .{ .name = try sint.intern("isInteger"), .type = sig_any_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("isFinite"), .type = sig_any_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("isNaN"), .type = sig_any_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("isSafeInteger"), .type = sig_any_bool, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("parseInt"), .type = sig_parse_int, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("parseFloat"), .type = sig_parse_float, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.number_global = try ti.internObjectType(&m);
    return cache.number_global;
}

/// Build (or fetch from cache) the `String` global — the constructor
/// side of the primitive carrying `fromCharCode` / `fromCodePoint` /
/// `raw`. Modeled with loose `any`-typed args because the real
/// signatures are variadic and overloaded; the goal is to make
/// `String.fromCharCode(...)` typecheck without spurious TS2339.
pub fn stringGlobal(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
    gpa: std.mem.Allocator,
    rest_set: *std.AutoHashMapUnmanaged(TypeId, void),
) !TypeId {
    if (cache.string_global != types.Primitive.none) return cache.string_global;

    const string_t = types.Primitive.string_t;
    const number_t = types.Primitive.number_t;
    const any_t = types.Primitive.any;

    // `String(value): string` / `new String(value): String` modeled
    // loosely so call/construct sites typecheck. The construct return
    // intentionally points at the primitive (no `String` wrapper type
    // distinction in the checker today).
    const sig_call = try ti.internSignature(&[_]TypeId{any_t}, string_t, false);
    const sig_construct = try ti.internSignature(&[_]TypeId{any_t}, string_t, true);
    // `String.fromCharCode(...codes: number[]): string` (variadic).
    const num_arr = try ti.internArrayType(sint, number_t);
    const sig_from_char_code = try ti.internSignature(&[_]TypeId{num_arr}, string_t, false);
    try rest_set.put(gpa, sig_from_char_code, {});
    // `String.fromCodePoint(...codes: number[]): string` (ES2015).
    const sig_from_code_point = try ti.internSignature(&[_]TypeId{num_arr}, string_t, false);
    try rest_set.put(gpa, sig_from_code_point, {});
    // `String.raw(template, ...substitutions: any[]): string` (ES2015).
    const any_arr = try ti.internArrayType(sint, any_t);
    const sig_raw = try ti.internSignature(&[_]TypeId{ any_t, any_arr }, string_t, false);
    try rest_set.put(gpa, sig_raw, {});

    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("__call"), .type = sig_call, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("__construct"), .type = sig_construct, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("fromCharCode"), .type = sig_from_char_code, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("fromCodePoint"), .type = sig_from_code_point, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("raw"), .type = sig_raw, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.string_global = try ti.internObjectType(&m);
    return cache.string_global;
}

/// Build (or fetch from cache) the `Boolean` global — call/construct
/// coercion. Conformance fixtures probe `Boolean(value)` which trips
/// TS2348 without an explicit `__call` slot.
pub fn booleanGlobal(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.boolean_global != types.Primitive.none) return cache.boolean_global;

    const boolean_t = types.Primitive.boolean_t;
    const any_t = types.Primitive.any;
    const sig_call = try ti.internSignature(&[_]TypeId{any_t}, boolean_t, false);
    const sig_construct = try ti.internSignature(&[_]TypeId{any_t}, boolean_t, true);
    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("__call"), .type = sig_call, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("__construct"), .type = sig_construct, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.boolean_global = try ti.internObjectType(&m);
    return cache.boolean_global;
}

/// Build (or fetch from cache) the `BigInt` global — call coercion
/// plus the `asIntN(bits, value)` / `asUintN(bits, value)` static
/// helpers. The call coercion accepts the same primitive union as
/// lib.es2020.bigint.d.ts: string | number | bigint | boolean.
/// `BigInt`'s apparent interface (`lib.es2020.bigint.d.ts`): the surface of a
/// `bigint`. A `bigint` receiver borrowed `Number`'s instead, so `big.toFixed()`
/// was accepted and `big.valueOf()` was a `number` (#995).
pub fn bigintProto(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.bigint_proto != types.Primitive.none) return cache.bigint_proto;
    const string_t = types.Primitive.string_t;
    const optional_radix = try ti.internUnion(&.{ types.Primitive.number_t, types.Primitive.undefined_t });
    const string_arr = try ti.internArrayType(sint, string_t);
    const optional_locales = try ti.internUnion(&.{ string_t, string_arr, types.Primitive.undefined_t });
    const optional_options = try ti.internUnion(&.{ types.Primitive.object_t, types.Primitive.undefined_t });
    const to_string_tag = try sint.intern("Symbol.toStringTag");
    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("toString"), .type = try ti.internSignature(&.{optional_radix}, string_t, false), .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("toLocaleString"), .type = try ti.internSignature(&.{ optional_locales, optional_options }, string_t, false), .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("valueOf"), .type = try ti.internSignature(&.{}, types.Primitive.bigint_t, false), .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = to_string_tag, .key_type = try ti.internUniqueSymbol(.{ .name = to_string_tag }), .type = try ti.internStringLiteral(try sint.intern("BigInt")), .is_optional = false, .is_readonly = true, .is_method = false },
    };
    cache.bigint_proto = try ti.internObjectType(&m);
    return cache.bigint_proto;
}

/// `Boolean`'s declared members (`lib.es5.d.ts`): only `valueOf`. Used by
/// `keyof boolean`, which TypeScript resolves to `"valueOf"` (#995).
pub fn booleanProto(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.boolean_proto != types.Primitive.none) return cache.boolean_proto;
    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("valueOf"), .type = try ti.internSignature(&.{}, types.Primitive.boolean_t, false), .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.boolean_proto = try ti.internObjectType(&m);
    return cache.boolean_proto;
}

pub fn bigintGlobal(
    cache: *LibCache,
    ti: *interner_mod.Interner,
    sint: *string_interner.Interner,
) !TypeId {
    if (cache.bigint_global != types.Primitive.none) return cache.bigint_global;

    const bigint_t = types.Primitive.bigint_t;
    const any_t = types.Primitive.any;
    const bigint_value_t = try ti.internUnion(&[_]TypeId{
        types.Primitive.string_t,
        types.Primitive.number_t,
        bigint_t,
        types.Primitive.boolean_t,
    });
    const sig_call = try ti.internSignature(&[_]TypeId{bigint_value_t}, bigint_t, false);
    const sig_as_n = try ti.internSignature(&[_]TypeId{ any_t, any_t }, bigint_t, false);
    const m = [_]types.ObjectMember{
        .{ .name = try sint.intern("__call"), .type = sig_call, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("asIntN"), .type = sig_as_n, .is_optional = false, .is_readonly = false, .is_method = true },
        .{ .name = try sint.intern("asUintN"), .type = sig_as_n, .is_optional = false, .is_readonly = false, .is_method = true },
    };
    cache.bigint_global = try ti.internObjectType(&m);
    return cache.bigint_global;
}

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "lib: stringProto exposes length/charAt/toUpperCase" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);

    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);
    const proto = try stringProto(&cache, &ti, &sint, T.allocator, &rest_set);
    const length_id = try sint.intern("length");
    const charAt_id = try sint.intern("charAt");
    const upper_id = try sint.intern("toUpperCase");
    try T.expect(ti.objectMember(proto, length_id) != null);
    try T.expect(ti.objectMember(proto, charAt_id) != null);
    try T.expect(ti.objectMember(proto, upper_id) != null);
    try T.expectEqual(types.Primitive.number_t, ti.objectMember(proto, length_id).?);
}

test "lib: stringProto exposes replace/padStart/at/matchAll and friends" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);

    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);
    const proto = try stringProto(&cache, &ti, &sint, T.allocator, &rest_set);
    for ([_][]const u8{
        "replace",     "replaceAll", "match",         "matchAll",    "search",
        "padStart",    "padEnd",     "trimStart",     "trimEnd",     "at",
        "codePointAt", "normalize",  "localeCompare", "lastIndexOf", "substr",
        "valueOf",     "toString",
    }) |name| {
        try T.expect(ti.objectMember(proto, try sint.intern(name)) != null);
    }
    // `replace` returns `string`.
    try T.expectEqual(types.Primitive.string_t, ti.signatureReturn(ti.objectMember(proto, try sint.intern("replace")).?).?);
    // `search` returns `number`.
    try T.expectEqual(types.Primitive.number_t, ti.signatureReturn(ti.objectMember(proto, try sint.intern("search")).?).?);
    // `match` returns `RegExpMatchArray | null` and the array constituent
    // exposes `index?`, `input?`, `groups?`, `0`, and a string number-index.
    const match_ret = ti.signatureReturn(ti.objectMember(proto, try sint.intern("match")).?).?;
    try T.expect(match_ret != types.Primitive.any);
    const match_members = ti.unionMembers(match_ret);
    try T.expectEqual(@as(usize, 2), match_members.len);
    const rma = if (match_members[0] == types.Primitive.null_t) match_members[1] else match_members[0];
    try T.expectEqual(types.Primitive.string_t, ti.objectNumberIndex(rma));
    try T.expectEqual(types.Primitive.number_t, ti.objectMember(rma, try sint.intern("index")).?);
    try T.expectEqual(types.Primitive.string_t, ti.objectMember(rma, try sint.intern("0")).?);
    try T.expect(ti.objectMemberInfo(rma, try sint.intern("groups")).?.is_optional);
    // A genuinely-missing member still resolves to null.
    try T.expect(ti.objectMember(proto, try sint.intern("notARealStringMethod")) == null);
}

test "lib: numberProto exposes formatting methods" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);

    const proto = try numberProto(&cache, &ti, &sint);
    const fixed_id = try sint.intern("toFixed");
    const precision_id = try sint.intern("toPrecision");
    const value_of_id = try sint.intern("valueOf");
    try T.expect(ti.objectMember(proto, fixed_id) != null);
    try T.expect(ti.objectMember(proto, precision_id) != null);
    try T.expect(ti.objectMember(proto, value_of_id) != null);
    try T.expectEqual(types.Primitive.number_t, ti.signatureReturn(ti.objectMember(proto, value_of_id).?).?);
}

test "lib: arrayProto exposes length/push/map/flatMap" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);

    const proto = try arrayProto(&cache, &ti, &sint, T.allocator, types.Primitive.number_t, types.Primitive.number_t, types.Primitive.none, &rest_set);
    const length_id = try sint.intern("length");
    const push_id = try sint.intern("push");
    const map_id = try sint.intern("map");
    const flat_map_id = try sint.intern("flatMap");
    const to_string_id = try sint.intern("toString");
    const to_locale_string_id = try sint.intern("toLocaleString");
    try T.expect(ti.objectMember(proto, length_id) != null);
    try T.expect(ti.objectMember(proto, push_id) != null);
    try T.expect(ti.objectMember(proto, map_id) != null);
    try T.expect(ti.objectMember(proto, flat_map_id) != null);
    try T.expectEqual(types.Primitive.string_t, ti.signatureReturn(ti.objectMember(proto, to_string_id).?).?);
    try T.expectEqual(types.Primitive.string_t, ti.signatureReturn(ti.objectMember(proto, to_locale_string_id).?).?);
}

test "lib: readonly array unscopables map keys to optional boolean flags" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);
    const array = try ti.internObjectTypeWithIndexAndSymbol(&.{}, types.Primitive.none, types.Primitive.number_t, types.Primitive.none);
    const proto = try readonlyArrayProto(&cache, &ti, &sint, T.allocator, types.Primitive.number_t, types.Primitive.number_t, array, array, &rest_set);
    try T.expect(ti.objectMember(proto, try sint.intern("push")) == null);
    const ordered = ti.objectMembers(proto);
    for ([_][]const u8{ "length", "toString", "toLocaleString", "concat", "concat", "join", "slice", "indexOf" }, 0..) |name, i| {
        try T.expectEqualStrings(name, sint.get(ordered[i].name));
    }
    for ([_][]const u8{ "toString", "toLocaleString" }) |name| {
        const method = ti.objectMember(proto, try sint.intern(name)) orelse return error.TestUnexpectedResult;
        try T.expectEqual(types.Primitive.string_t, ti.signatureReturn(method).?);
    }
    const symbol = try sint.intern("Symbol.unscopables");
    const flags = ti.objectMember(proto, symbol) orelse return error.TestUnexpectedResult;
    try T.expectEqual(@as(usize, 32), ti.objectMembers(flags).len);
    try T.expect(ti.objectMemberInfo(proto, symbol).?.is_readonly);
    const length = ti.objectMemberInfo(flags, try sint.intern("length")) orelse return error.TestUnexpectedResult;
    try T.expect(length.is_optional and length.is_readonly);
    try T.expectEqual(types.Primitive.boolean_t, length.type);
    const map = ti.objectMemberInfo(flags, try sint.intern("map")) orelse return error.TestUnexpectedResult;
    try T.expect(map.is_optional and !map.is_method);
    try T.expectEqual(types.Primitive.boolean_t, map.type);
    try T.expect(ti.objectMember(flags, try sint.intern("push")) == null);
    const index = ti.objectNumberIndex(flags);
    try T.expectEqual(@as(usize, 2), ti.unionMembers(index).len);
    try T.expect(std.mem.indexOfScalar(TypeId, ti.unionMembers(index), types.Primitive.boolean_t) != null);
    try T.expect(std.mem.indexOfScalar(TypeId, ti.unionMembers(index), types.Primitive.undefined_t) != null);
}

test "lib: mutable array unscopables include mutator flags" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);
    const proto = try arrayProto(&cache, &ti, &sint, T.allocator, types.Primitive.number_t, types.Primitive.number_t, types.Primitive.none, &rest_set);
    const symbol = try sint.intern("Symbol.unscopables");
    const flags = ti.objectMember(proto, symbol) orelse return error.TestUnexpectedResult;
    try T.expectEqual(@as(usize, 41), ti.objectMembers(flags).len);
    try T.expect(ti.objectMemberInfo(proto, symbol).?.is_readonly);
    const length = ti.objectMemberInfo(flags, try sint.intern("length")) orelse return error.TestUnexpectedResult;
    try T.expect(length.is_optional and !length.is_readonly);
    const push = ti.objectMemberInfo(flags, try sint.intern("push")) orelse return error.TestUnexpectedResult;
    try T.expect(push.is_optional and !push.is_method);
    try T.expectEqual(types.Primitive.boolean_t, push.type);
}

test "lib: array entries iterator preserves index and element tuple types" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);

    const proto = try arrayProto(&cache, &ti, &sint, T.allocator, types.Primitive.string_t, types.Primitive.string_t, types.Primitive.none, &rest_set);
    const entries = ti.objectMember(proto, try sint.intern("entries")).?;
    const iterator = ti.signatureReturn(entries).?;
    const next = ti.objectMember(iterator, try sint.intern("next")).?;
    const result = ti.signatureReturn(next).?;
    const branches = ti.unionMembers(result);
    try T.expectEqual(@as(usize, 2), branches.len);
    const entry = ti.objectMember(branches[0], try sint.intern("value")).?;
    try T.expectEqual(types.Primitive.number_t, ti.objectMember(entry, try sint.intern("0")).?);
    try T.expectEqual(types.Primitive.string_t, ti.objectMember(entry, try sint.intern("1")).?);
    try T.expectEqual(types.Primitive.false_lit, ti.objectMember(branches[0], try sint.intern("done")).?);
    try T.expectEqual(types.Primitive.undefined_t, ti.objectMember(branches[1], try sint.intern("value")).?);
    try T.expectEqual(types.Primitive.true_lit, ti.objectMember(branches[1], try sint.intern("done")).?);
}

test "lib: arrayProto map/flatMap/reduce signatures are generic over U" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);

    const proto = try arrayProto(&cache, &ti, &sint, T.allocator, types.Primitive.number_t, types.Primitive.number_t, types.Primitive.none, &rest_set);

    // `map<U>`: callback param is `(value: number) => U` and the return
    // is `U[]`, where `U` is a (free) type parameter. The element type
    // of the returned array must itself be a type parameter so call-site
    // inference can bind it from the callback's return type.
    const map_sig = ti.objectMember(proto, try sint.intern("map")).?;
    const map_ret = ti.signatureReturn(map_sig).?;
    const map_ret_elem = ti.objectNumberIndex(map_ret);
    try T.expect(map_ret_elem != types.Primitive.none);
    try T.expect(ti.pool.flagsOf(map_ret_elem).is_type_parameter);
    // The callback parameter's return type is the same free `U`.
    const map_params = ti.signatureParams(map_sig);
    try T.expectEqual(@as(usize, 2), map_params.len);
    try T.expectEqual(types.Primitive.any, map_params[1]);
    const map_cb_ret = ti.signatureReturn(map_params[0]).?;
    try T.expectEqual(map_ret_elem, map_cb_ret);

    // The optional thisArg is a second parameter on each method whose
    // TypeScript 5.7.3 declaration uses `thisArg?: any`. Arity is tracked
    // separately by the checker so the callback remains required.
    inline for (.{ "forEach", "every", "some", "findIndex", "findLastIndex" }) |name| {
        const signature = ti.objectMember(proto, try sint.intern(name)).?;
        const params = ti.signatureParams(signature);
        try T.expectEqual(@as(usize, 2), params.len);
        try T.expectEqual(types.Primitive.any, params[1]);
    }

    // `flatMap<U>` returns mutable U[] but accepts a readonly U[] from
    // its callback, exactly as lib.es2019.array.d.ts declares.
    const fm_sig = ti.objectMember(proto, try sint.intern("flatMap")).?;
    const fm_ret = ti.signatureReturn(fm_sig).?;
    const fm_u = ti.objectNumberIndex(fm_ret);
    try T.expect(ti.pool.flagsOf(fm_u).is_type_parameter);
    const fm_info = cache.flat_map_type_params.get(fm_sig) orelse return error.MissingFlatMapSignatureInfo;
    try T.expectEqual(fm_u, fm_info.type_params[0]);
    const fm_callback_return = ti.signatureReturn(ti.signatureParams(fm_sig)[0]).?;
    var saw_scalar = false;
    var saw_readonly_array = false;
    for (ti.unionMembers(fm_callback_return)) |member| {
        if (member == fm_u) saw_scalar = true;
        if (member == fm_info.readonly_callback_array) {
            saw_readonly_array = true;
            try T.expectEqual(fm_u, ti.objectNumberIndex(member));
            const length = ti.objectMemberInfo(member, try sint.intern("length")) orelse return error.MissingReadonlyLength;
            try T.expect(length.is_readonly);
        }
    }
    try T.expect(saw_scalar and saw_readonly_array);

    // `reduce<U>(cb, init: U): U`: the first reduce member stays the
    // generic initial-value overload so explicit `reduce<T>(..., init)`
    // calls keep the existing member-lookup path.
    const red_sig = ti.objectMember(proto, try sint.intern("reduce")).?;
    const red_ret = ti.signatureReturn(red_sig).?;
    try T.expect(ti.pool.flagsOf(red_ret).is_type_parameter);
    const red_params = ti.signatureParams(red_sig);
    try T.expectEqual(@as(usize, 2), red_params.len);
    try T.expectEqual(red_ret, red_params[1]);
    // The reducer callback returns the same `U`.
    try T.expectEqual(red_ret, ti.signatureReturn(red_params[0]).?);

    // The duplicate named overload covers `reduce(cb): T`.
    var reduce_count: usize = 0;
    var saw_no_init = false;
    for (ti.objectMembers(proto)) |member| {
        if (member.name != try sint.intern("reduce")) continue;
        reduce_count += 1;
        const params = ti.signatureParams(member.type);
        if (params.len == 1 and ti.signatureReturn(member.type).? == types.Primitive.number_t) {
            saw_no_init = true;
        }
    }
    try T.expectEqual(@as(usize, 2), reduce_count);
    try T.expect(saw_no_init);
}

test "lib: arrayProto leaves iterator helper toArray on iterator receivers" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);

    const proto = try arrayProto(&cache, &ti, &sint, T.allocator, types.Primitive.number_t, types.Primitive.number_t, types.Primitive.none, &rest_set);
    const to_array_id = try sint.intern("toArray");
    try T.expect(ti.objectMember(proto, to_array_id) == null);
}

test "lib: arrayProto exposes reduce/flat/findLast/at and rest methods" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);

    const proto = try arrayProto(&cache, &ti, &sint, T.allocator, types.Primitive.number_t, types.Primitive.number_t, types.Primitive.none, &rest_set);
    // es5/es2015/es2019/es2022/es2023 members that previously tripped TS2339.
    for ([_][]const u8{
        "reduce",      "reduceRight", "findIndex", "findLast", "findLastIndex",
        "lastIndexOf", "at",          "flat",      "fill",     "copyWithin",
        "shift",       "unshift",     "splice",
    }) |name| {
        try T.expect(ti.objectMember(proto, try sint.intern(name)) != null);
    }
    // `at` returns `T | undefined`.
    const at_sig = ti.objectMember(proto, try sint.intern("at")).?;
    const at_ret = ti.signatureReturn(at_sig).?;
    try T.expect(at_ret >= ti.pool.typeCount() or ti.pool.flagsOf(at_ret).is_union);
    // Variadic `unshift` / `splice` must be registered in the rest set so
    // call-site arity expands the trailing `T[]` into 0+ args.
    try T.expect(rest_set.contains(ti.objectMember(proto, try sint.intern("unshift")).?));
    try T.expect(rest_set.contains(ti.objectMember(proto, try sint.intern("splice")).?));
    // A genuinely-missing member still resolves to null (no false member).
    try T.expect(ti.objectMember(proto, try sint.intern("definitelyNotAMethod")) == null);
}

test "lib: arrayProto flat() unwraps one level for nested element arrays" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);

    // `number[][]` → element type is `number[]`; `flat()` yields `number[]`
    // (one level unwrapped), so the flat return's number-index is `number`.
    const number_arr = try ti.internArrayType(&sint, types.Primitive.number_t);
    const nested = try arrayProto(&cache, &ti, &sint, T.allocator, number_arr, types.Primitive.number_t, types.Primitive.none, &rest_set);
    const flat_ret_nested = ti.signatureReturn(ti.objectMember(nested, try sint.intern("flat")).?).?;
    try T.expect(flat_ret_nested != types.Primitive.none);
    try T.expectEqual(types.Primitive.number_t, ti.objectNumberIndex(flat_ret_nested));

    // `string[]` (already flat) → `flat()` returns `string[]` unchanged,
    // NOT `any[]`; the flat return's number-index is `string`.
    const flat_proto = try arrayProto(&cache, &ti, &sint, T.allocator, types.Primitive.string_t, types.Primitive.string_t, types.Primitive.none, &rest_set);
    const flat_ret_flat = ti.signatureReturn(ti.objectMember(flat_proto, try sint.intern("flat")).?).?;
    try T.expectEqual(types.Primitive.string_t, ti.objectNumberIndex(flat_ret_flat));

    const string_arr = try ti.internArrayType(&sint, types.Primitive.string_t);
    const nested_union = try ti.internUnion(&.{ number_arr, string_arr });
    const union_proto = try arrayProto(&cache, &ti, &sint, T.allocator, nested_union, try ti.internUnion(&.{ types.Primitive.number_t, types.Primitive.string_t }), types.Primitive.none, &rest_set);
    const flat_ret_union = ti.signatureReturn(ti.objectMember(union_proto, try sint.intern("flat")).?).?;
    const flat_elem_union = ti.objectNumberIndex(flat_ret_union);
    try T.expectEqual(try ti.internUnion(&.{ types.Primitive.number_t, types.Primitive.string_t }), flat_elem_union);
    try T.expect(flat_elem_union != types.Primitive.any);
}

test "lib: objectGlobal exposes keys/values/entries/assign" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);

    const og = try objectGlobal(&cache, &ti, &sint);
    try T.expect(ti.objectMember(og, try sint.intern("keys")) != null);
    try T.expect(ti.objectMember(og, try sint.intern("values")) != null);
    try T.expect(ti.objectMember(og, try sint.intern("entries")) != null);
    try T.expect(ti.objectMember(og, try sint.intern("assign")) != null);
}

test "lib: objectGlobal exposes freeze/getOwnPropertyNames/fromEntries/is" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);

    const og = try objectGlobal(&cache, &ti, &sint);
    for ([_][]const u8{
        "freeze",                    "isFrozen",              "seal",
        "isSealed",                  "preventExtensions",     "isExtensible",
        "getOwnPropertyNames",       "getOwnPropertySymbols", "getOwnPropertyDescriptor",
        "getOwnPropertyDescriptors", "getPrototypeOf",        "setPrototypeOf",
        "fromEntries",               "defineProperties",      "is",
    }) |name| {
        try T.expect(ti.objectMember(og, try sint.intern(name)) != null);
    }
    // `getOwnPropertyNames` returns `string[]`.
    const names_sig = ti.objectMember(og, try sint.intern("getOwnPropertyNames")).?;
    const names_ret = ti.signatureReturn(names_sig).?;
    try T.expectEqual(types.Primitive.string_t, ti.objectNumberIndex(names_ret));
    // A genuinely-missing static still resolves to null.
    try T.expect(ti.objectMember(og, try sint.intern("notARealObjectStatic")) == null);
}

test "lib: Object.entries retains generic and fallback tuple elements" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);

    const og = try objectGlobal(&cache, &ti, &sint);
    const entries_sig = ti.objectMember(og, try sint.intern("entries")).?;
    const ret = ti.signatureReturn(entries_sig).?;
    // Return is an array — its number-index value is the tuple element.
    const tuple_t = ti.objectNumberIndex(ret);
    try T.expect(tuple_t != types.Primitive.none);
    try T.expect(tuple_t != types.Primitive.any);
    // Generic tuples preserve T; the non-generic fallback preserves any.
    try T.expectEqual(types.Primitive.string_t, ti.objectMember(tuple_t, try sint.intern("0")).?);
    try T.expectEqual(cache.object_entries_parameter, ti.objectMember(tuple_t, try sint.intern("1")).?);
    try T.expectEqual(types.Primitive.any, ti.objectMember(cache.object_entries_fallback_tuple, try sint.intern("1")).?);
    const length_t = ti.objectMember(tuple_t, try sint.intern("length")).?;
    try T.expect(length_t != types.Primitive.number_t); // a 2-literal, not plain number
}

test "lib: internTuple builds [string, number] with numeric members + length literal" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();

    const tup = try internTuple(&ti, &sint, &[_]TypeId{ types.Primitive.string_t, types.Primitive.number_t });
    try T.expectEqual(types.Primitive.string_t, ti.objectMember(tup, try sint.intern("0")).?);
    try T.expectEqual(types.Primitive.number_t, ti.objectMember(tup, try sint.intern("1")).?);
    // No phantom element 2.
    try T.expect(ti.objectMember(tup, try sint.intern("2")) == null);
    // `length` present (literal 2) and the number index is `string | number`.
    try T.expect(ti.objectMember(tup, try sint.intern("length")) != null);
    const idx = ti.objectNumberIndex(tup);
    try T.expect(idx != types.Primitive.none);
}

test "lib: Object.fromEntries returns a string-indexed record { [k: string]: any }" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);

    const og = try objectGlobal(&cache, &ti, &sint);
    const fe_sig = ti.objectMember(og, try sint.intern("fromEntries")).?;
    const ret = ti.signatureReturn(fe_sig).?;
    // The result carries a `string`-key index signature of `any`, not a
    // bare `any` — arbitrary property access resolves through the indexer.
    try T.expectEqual(types.Primitive.any, ti.objectStringIndex(ret));
    try T.expect(ret != types.Primitive.any);
}

test "lib: objectGlobal exposes prototype helpers" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);

    const og = try objectGlobal(&cache, &ti, &sint);
    const proto = ti.objectMember(og, try sint.intern("prototype")).?;
    try T.expect(ti.objectMember(proto, try sint.intern("hasOwnProperty")) != null);
    try T.expect(ti.objectMember(proto, try sint.intern("toString")) != null);
}

test "lib: arrayGlobal exposes isArray" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);

    const ag = try arrayGlobal(&cache, &ti, &sint, T.allocator, &rest_set);
    try T.expect(ti.objectMember(ag, try sint.intern("__call")) != null);
    try T.expect(ti.objectMember(ag, try sint.intern("isArray")) != null);
    try T.expect(ti.objectMember(ag, try sint.intern("prototype")) != null);
    // `Array.from` / `Array.of` — needed by fixtures that funnel the
    // result back through a generic param (see neverInference.ts).
    try T.expect(ti.objectMember(ag, try sint.intern("from")) != null);
    try T.expect(ti.objectMember(ag, try sint.intern("of")) != null);
}

test "lib: mathGlobal exposes PI/floor/max" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);

    const mg = try mathGlobal(&cache, &ti, &sint, T.allocator, &rest_set);
    try T.expectEqual(types.Primitive.number_t, ti.objectMember(mg, try sint.intern("PI")).?);
    try T.expect(ti.objectMember(mg, try sint.intern("floor")) != null);
    try T.expect(ti.objectMember(mg, try sint.intern("max")) != null);
    // `Math.max` is variadic — its signature must be in the rest set.
    const max_sig = ti.objectMember(mg, try sint.intern("max")).?;
    try T.expect(rest_set.contains(max_sig));
}

test "lib: consoleGlobal exposes log/error/warn/info" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);
    var rest_set: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer rest_set.deinit(T.allocator);

    const cg = try consoleGlobal(&cache, &ti, &sint, T.allocator, &rest_set);
    try T.expect(ti.objectMember(cg, try sint.intern("log")) != null);
    try T.expect(ti.objectMember(cg, try sint.intern("error")) != null);
    try T.expect(ti.objectMember(cg, try sint.intern("warn")) != null);
    try T.expect(ti.objectMember(cg, try sint.intern("info")) != null);
    // `console.log` is `(...args: any[]): void`.
    const log_sig = ti.objectMember(cg, try sint.intern("log")).?;
    try T.expectEqual(types.Primitive.void_t, ti.signatureReturn(log_sig).?);
    try T.expect(rest_set.contains(log_sig));
}

test "lib: numberGlobal exposes MAX_VALUE/isInteger" {
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var ti = try interner_mod.Interner.init(T.allocator);
    defer ti.deinit();
    var cache: LibCache = .{};
    defer cache.deinit(T.allocator);

    const ng = try numberGlobal(&cache, &ti, &sint);
    try T.expect(ti.objectMember(ng, try sint.intern("__call")) != null);
    try T.expect(ti.objectMember(ng, try sint.intern("__construct")) != null);
    try T.expectEqual(types.Primitive.number_t, ti.objectMember(ng, try sint.intern("MAX_VALUE")).?);
    try T.expectEqual(types.Primitive.number_t, ti.objectMember(ng, try sint.intern("MAX_SAFE_INTEGER")).?);
    try T.expect(ti.objectMember(ng, try sint.intern("isInteger")) != null);
    try T.expect(ti.objectMember(ng, try sint.intern("isFinite")) != null);
}
