//! `.d.hm` — Home declaration files.
//!
//! Phase 4 of TS_PARITY_PLAN.
//!
//! Symmetric to `.d.ts` for TypeScript. Used by:
//!   - The bundler when emitting Home libraries for downstream
//!     consumption.
//!   - `home build --emit-declarations`.
//!   - The LSP for cross-package type resolution.
//!   - The package manager when publishing a Home package — the
//!     equivalent of npm's `types` field, but in `pantry.json`.
//!
//! Cross-frontend interop: a `.ts` file can `import { ...Home types... }
//! from "./mod.home"`, and the type checker reads Home's `.d.hm`
//! summary as it would `.d.ts`. Same in reverse: `.home` files can
//! import `.ts` modules with the type checker reading the `.d.ts`
//! summary.
//!
//! Phase 4 ships:
//!   - The grammar definition for `.d.hm` (declarations only — no fn
//!     bodies, no executable statements).
//!   - A `Validator` that walks a parsed Home AST and verifies every
//!     construct is a valid declaration form.
//!   - A `Loader` skeleton that gets filled in once the Home parser
//!     gains its declaration-only mode.
//!
//! Phase 4 follow-ups (not blocking):
//!   - Home symbol-driven re-printing of resolved types into `.d.hm`.
//!   - Pantry manifest integration.

const std = @import("std");
const hir_mod = @import("hir");
const string_interner = @import("string_interner");

pub const NodeId = hir_mod.NodeId;
pub const Hir = hir_mod.Hir;

/// What kind of declaration a `.d.hm` file can contain. Strict subset
/// of Home's full grammar.
pub const DeclKind = enum(u8) {
    /// `pub fn name(...) -> T;` — function signature only, no body.
    fn_signature,
    /// `pub struct Name { ... }` — fields with types only.
    struct_decl,
    /// `pub enum Name { ... }` — variants only.
    enum_decl,
    /// `pub trait Name { ... }` — method signatures only.
    trait_decl,
    /// `pub type Name = T;` — type alias.
    type_alias,
    /// `pub const NAME: T;` — constant *declaration* (no initializer).
    const_decl,
    /// `extern fn name(...) -> T;` — FFI signature.
    extern_fn,
    /// `declare module "foo" { ... }` — ambient module augmentation
    /// for FFI surfaces.
    declare_module,
};

pub const ValidationError = struct {
    /// Byte position in the source where the offending construct
    /// begins.
    pos: u32,
    message: []const u8,
};

/// Lib catalog — Home's analogue to `lib.es2024.d.ts` etc. These are
/// the bundled `.d.hm` packages distributed with the compiler that
/// describe the Home stdlib surface.
pub const Lib = enum {
    /// Core types: number, bool, string, etc.
    core,
    /// I/O types and traits.
    io,
    /// Concurrency primitives: thread, channel, mutex, …
    concurrency,
    /// Standard collections: list, map, set, …
    collections,
    /// Time, duration, instant.
    time,
    /// FFI types and conversions.
    ffi,

    pub fn fileName(self: Lib) []const u8 {
        return switch (self) {
            .core => "lib.core.d.hm",
            .io => "lib.io.d.hm",
            .concurrency => "lib.concurrency.d.hm",
            .collections => "lib.collections.d.hm",
            .time => "lib.time.d.hm",
            .ffi => "lib.ffi.d.hm",
        };
    }

    pub fn fromName(name: []const u8) ?Lib {
        const map = .{
            .{ "core", Lib.core },
            .{ "io", Lib.io },
            .{ "concurrency", Lib.concurrency },
            .{ "collections", Lib.collections },
            .{ "time", Lib.time },
            .{ "ffi", Lib.ffi },
        };
        inline for (map) |entry| {
            if (std.mem.eql(u8, name, entry[0])) return entry[1];
        }
        return null;
    }
};

/// Returns the full closure of libs implied by a Home target.
/// Phase 4 placeholder: every target gets the full lib catalog. A
/// future revision can introduce per-target subsets.
pub fn libsForTarget(_: enum { native_x64, native_arm64, wasm }) []const Lib {
    return &[_]Lib{
        .core,
        .io,
        .concurrency,
        .collections,
        .time,
        .ffi,
    };
}

// =============================================================================
// Emitter — string-buffer-based `.d.hm` writer.
// =============================================================================
//
// Phase 4 simpler-scope: the eventual symbol-driven Home AST traversal
// will fill in the `Decl` shapes. For now we ship the framing: each
// writer takes already-rendered type strings and emits the surrounding
// `pub` / `extern` / `;` scaffolding plus an auto-gen header.

/// A single function or struct parameter, pre-rendered.
pub const ParamSpec = struct {
    name: []const u8,
    ty: []const u8,
};

/// A single struct field, pre-rendered.
pub const FieldSpec = struct {
    name: []const u8,
    ty: []const u8,
};

/// One enum variant. `payload_ty` is null for unit variants, or
/// the pre-rendered payload type for tuple-style variants like
/// `Some(int)`.
pub const VariantSpec = struct {
    name: []const u8,
    payload_ty: ?[]const u8 = null,
};

/// A single method signature on a trait. Mirrors `writeFnSignature`'s
/// argument list; the printer adds the `fn ` keyword + `;` terminator
/// inside the trait body.
pub const MethodSpec = struct {
    name: []const u8,
    params: []const ParamSpec,
    return_ty: []const u8,
};

pub const EmitOptions = struct {
    /// If set, the standard auto-gen banner is written by `init` so
    /// callers don't have to remember it.
    write_header: bool = true,
    newline: []const u8 = "\n",
};

pub const HEADER: []const u8 = "// Auto-generated .d.hm file. Do not edit.";

/// Append-only `.d.hm` text builder.
///
/// Lifetime:
///   var em = Emitter.init(gpa);
///   defer em.deinit();
///   try em.writeFnSignature("add", &.{ .{ .name = "a", .ty = "int" } }, "int");
///   const text = try em.toOwnedSlice();
///
/// Once `toOwnedSlice` succeeds, the buffer is empty again and the
/// caller owns the returned bytes.
pub const Emitter = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayListUnmanaged(u8),
    options: EmitOptions,
    header_written: bool,

    pub fn init(gpa: std.mem.Allocator) Emitter {
        return initWith(gpa, .{});
    }

    pub fn initWith(gpa: std.mem.Allocator, options: EmitOptions) Emitter {
        return .{
            .gpa = gpa,
            .out = .empty,
            .options = options,
            .header_written = false,
        };
    }

    pub fn deinit(self: *Emitter) void {
        self.out.deinit(self.gpa);
    }

    pub fn toOwnedSlice(self: *Emitter) ![]u8 {
        self.header_written = false;
        return self.out.toOwnedSlice(self.gpa);
    }

    fn writeRaw(self: *Emitter, s: []const u8) !void {
        try self.out.appendSlice(self.gpa, s);
    }

    fn ensureHeader(self: *Emitter) !void {
        if (!self.options.write_header) return;
        if (self.header_written) return;
        try self.writeRaw(HEADER);
        try self.writeRaw(self.options.newline);
        self.header_written = true;
    }

    fn writeParamList(self: *Emitter, params: []const ParamSpec) !void {
        try self.writeRaw("(");
        for (params, 0..) |p, i| {
            if (i > 0) try self.writeRaw(", ");
            try self.writeRaw(p.name);
            try self.writeRaw(": ");
            try self.writeRaw(p.ty);
        }
        try self.writeRaw(")");
    }

    /// `pub fn name(...) -> T;`
    pub fn writeFnSignature(
        self: *Emitter,
        name: []const u8,
        params: []const ParamSpec,
        return_ty: []const u8,
    ) !void {
        try self.ensureHeader();
        try self.writeRaw("pub fn ");
        try self.writeRaw(name);
        try self.writeParamList(params);
        try self.writeRaw(" -> ");
        try self.writeRaw(return_ty);
        try self.writeRaw(";");
        try self.writeRaw(self.options.newline);
    }

    /// `pub struct Name { f1: T1, f2: T2 }`
    pub fn writeStruct(
        self: *Emitter,
        name: []const u8,
        fields: []const FieldSpec,
    ) !void {
        try self.ensureHeader();
        try self.writeRaw("pub struct ");
        try self.writeRaw(name);
        try self.writeRaw(" {");
        if (fields.len == 0) {
            try self.writeRaw("}");
        } else {
            try self.writeRaw(" ");
            for (fields, 0..) |f, i| {
                if (i > 0) try self.writeRaw(", ");
                try self.writeRaw(f.name);
                try self.writeRaw(": ");
                try self.writeRaw(f.ty);
            }
            try self.writeRaw(" }");
        }
        try self.writeRaw(self.options.newline);
    }

    /// `pub type Name = T;`
    pub fn writeTypeAlias(
        self: *Emitter,
        name: []const u8,
        ty: []const u8,
    ) !void {
        try self.ensureHeader();
        try self.writeRaw("pub type ");
        try self.writeRaw(name);
        try self.writeRaw(" = ");
        try self.writeRaw(ty);
        try self.writeRaw(";");
        try self.writeRaw(self.options.newline);
    }

    /// `pub const NAME: T;` — declaration only, no initializer.
    pub fn writeConstDecl(
        self: *Emitter,
        name: []const u8,
        ty: []const u8,
    ) !void {
        try self.ensureHeader();
        try self.writeRaw("pub const ");
        try self.writeRaw(name);
        try self.writeRaw(": ");
        try self.writeRaw(ty);
        try self.writeRaw(";");
        try self.writeRaw(self.options.newline);
    }

    /// `extern fn name(...) -> T;` — FFI signature, no `pub` prefix
    /// (extern is its own visibility marker for `.d.hm`).
    pub fn writeExternFn(
        self: *Emitter,
        name: []const u8,
        params: []const ParamSpec,
        return_ty: []const u8,
    ) !void {
        try self.ensureHeader();
        try self.writeRaw("extern fn ");
        try self.writeRaw(name);
        try self.writeParamList(params);
        try self.writeRaw(" -> ");
        try self.writeRaw(return_ty);
        try self.writeRaw(";");
        try self.writeRaw(self.options.newline);
    }

    /// `pub enum Name { V1, V2(int), V3 }` — variants only; no
    /// methods or `impl` blocks emitted (those belong on the
    /// implementation side, not in a declaration file).
    pub fn writeEnum(
        self: *Emitter,
        name: []const u8,
        variants: []const VariantSpec,
    ) !void {
        try self.ensureHeader();
        try self.writeRaw("pub enum ");
        try self.writeRaw(name);
        try self.writeRaw(" {");
        if (variants.len == 0) {
            try self.writeRaw("}");
        } else {
            try self.writeRaw(" ");
            for (variants, 0..) |v, i| {
                if (i > 0) try self.writeRaw(", ");
                try self.writeRaw(v.name);
                if (v.payload_ty) |pt| {
                    try self.writeRaw("(");
                    try self.writeRaw(pt);
                    try self.writeRaw(")");
                }
            }
            try self.writeRaw(" }");
        }
        try self.writeRaw(self.options.newline);
    }

    /// `pub trait Name { fn m1(...) -> T; … }` — method signatures
    /// only. No default-method bodies (those are implementation
    /// detail and don't belong in a declaration file).
    pub fn writeTrait(
        self: *Emitter,
        name: []const u8,
        methods: []const MethodSpec,
    ) !void {
        try self.ensureHeader();
        try self.writeRaw("pub trait ");
        try self.writeRaw(name);
        try self.writeRaw(" {");
        if (methods.len == 0) {
            try self.writeRaw("}");
        } else {
            try self.writeRaw(self.options.newline);
            for (methods) |m| {
                try self.writeRaw("    fn ");
                try self.writeRaw(m.name);
                try self.writeParamList(m.params);
                try self.writeRaw(" -> ");
                try self.writeRaw(m.return_ty);
                try self.writeRaw(";");
                try self.writeRaw(self.options.newline);
            }
            try self.writeRaw("}");
        }
        try self.writeRaw(self.options.newline);
    }

    /// `declare module "name" { ... }` — opens a module-augmentation
    /// block. Caller must call `closeDeclareModule` after writing the
    /// inner declarations.
    pub fn openDeclareModule(self: *Emitter, module_name: []const u8) !void {
        try self.ensureHeader();
        try self.writeRaw("declare module \"");
        try self.writeRaw(module_name);
        try self.writeRaw("\" {");
        try self.writeRaw(self.options.newline);
    }

    /// Closing brace for a previously opened `declare module` block.
    pub fn closeDeclareModule(self: *Emitter) !void {
        try self.writeRaw("}");
        try self.writeRaw(self.options.newline);
    }
};

// =============================================================================
// HIR-driven re-printer — Home declaration emitter.
// =============================================================================
//
// Symmetric to `packages/ts_emit/src/d_ts_emit.zig` but emits Home
// `.d.hm` syntax. Walks a HIR module root, strips function bodies and
// initializers, and re-prints the public type surface using Home's
// declaration grammar (`pub fn`, `pub struct`, `pub trait`, `pub type`,
// `pub enum`, `pub const`, `extern fn`).
//
// HIR is the shared substrate between the TypeScript and Home parsers
// (per TS_PARITY_PLAN Phase 4 §4.A.13), so the re-printer works
// uniformly: when fed a TS-parsed source it surfaces Home-renamed
// primitives (`number → f64`, `string → str`, etc.); when fed Home
// HIR directly the names already line up. The only frontend-specific
// piece is `pub` visibility, which the binder eventually annotates;
// for now we emit `pub` for every declaration that reaches the
// re-printer (matching the assumption that `.d.hm` *is* the public
// surface — anything internal is filtered upstream).
//
// Phase 4 §4.A.13 coverage today:
//   - `fn name(p: T) -> U;` (body stripped)
//   - `struct Name { f: T, g: U }`
//   - `trait Name { fn m(p: T) -> U; }`
//   - `type Alias = T;`
//   - `enum Name { V1, V2(T) }`
//   - `const NAME: T;` (initializer dropped)
//
// Type-printer recurses into:
//   - Type refs (`Foo`, `Vec<T>`, `Option<T>`)
//   - Tuple types (`(T, U)`)
//   - Array types (`Vec<T>`)
//   - Function types (`fn(T) -> U`)
//   - Union / intersection types (`T | U`, `T & U`)
//   - Literal types (`"hello"`, `42`, `true`)
//   - Object type literals (`{ f: T }`)
//
// Follow-ups (not blocking):
//   - Visibility honoring once Home's binder annotates `pub`/`pub(crate)`.
//   - `extern fn` once HIR carries an `is_extern` flag on `fn_decl`.
//   - `declare module "name" { ... }` walking once Home parses module
//     ambient blocks into HIR.
//   - Generic type parameter lists on `fn`, `struct`, `trait`, `type`.
//   - Position-preserving source-map entries (currently the parallel
//     `.d.hm.map` ships with empty mappings).

pub const HirEmitOptions = struct {
    indent: []const u8 = "    ",
    newline: []const u8 = "\n",
    /// When true, the standard auto-gen banner is written before the
    /// first declaration (matching `Emitter`'s default).
    write_header: bool = true,
};

pub const HirEmitError = error{
    OutOfMemory,
};

/// HIR-driven `.d.hm` re-printer.
///
/// Lifetime mirrors `Emitter`: caller owns `Hir` + `Interner`; the
/// emitter borrows them. Output bytes are owned by the emitter until
/// `toOwnedSlice` succeeds.
pub const HirEmitter = struct {
    gpa: std.mem.Allocator,
    hir: *const Hir,
    interner: *const string_interner.Interner,
    out: std.ArrayListUnmanaged(u8),
    options: HirEmitOptions,
    depth: u32,
    header_written: bool,

    pub fn init(
        gpa: std.mem.Allocator,
        hir: *const Hir,
        interner: *const string_interner.Interner,
        options: HirEmitOptions,
    ) HirEmitter {
        return .{
            .gpa = gpa,
            .hir = hir,
            .interner = interner,
            .out = .empty,
            .options = options,
            .depth = 0,
            .header_written = false,
        };
    }

    pub fn deinit(self: *HirEmitter) void {
        self.out.deinit(self.gpa);
    }

    pub fn toOwnedSlice(self: *HirEmitter) ![]u8 {
        return self.out.toOwnedSlice(self.gpa);
    }

    fn write(self: *HirEmitter, s: []const u8) !void {
        try self.out.appendSlice(self.gpa, s);
    }

    fn indent(self: *HirEmitter) !void {
        var i: u32 = 0;
        while (i < self.depth) : (i += 1) try self.write(self.options.indent);
    }

    fn ensureHeader(self: *HirEmitter) !void {
        if (!self.options.write_header) return;
        if (self.header_written) return;
        try self.write(HEADER);
        try self.write(self.options.newline);
        self.header_written = true;
    }

    /// Walk the source-file root, emitting one declaration per
    /// supported HIR statement. Unsupported kinds (statements, expr
    /// statements, etc.) are silently skipped — they aren't valid
    /// inside a `.d.hm` anyway.
    pub fn emitSourceFile(self: *HirEmitter, root: NodeId) !void {
        try self.ensureHeader();
        const stmts = hir_mod.blockStmts(self.hir, root);
        for (stmts) |s| {
            if (!self.shouldEmit(s)) continue;
            try self.emitDeclaration(s);
        }
    }

    fn shouldEmit(self: *const HirEmitter, node: NodeId) bool {
        return switch (self.hir.kindOf(node)) {
            .fn_decl,
            .class_decl,
            .interface_decl,
            .type_alias_decl,
            .enum_decl,
            .const_decl,
            .let_decl,
            .var_decl,
            .namespace_decl,
            .module_decl,
            .export_decl,
            => true,
            else => false,
        };
    }

    fn emitDeclaration(self: *HirEmitter, node: NodeId) anyerror!void {
        try self.indent();
        switch (self.hir.kindOf(node)) {
            .fn_decl => try self.emitFn(node),
            // A TS `class` translates to Home `struct`. Methods on a
            // class don't have a direct Home struct equivalent, so we
            // re-print only the field surface — methods fall through
            // to the trait re-printer when callers wire that route.
            .class_decl => try self.emitClassAsStruct(node),
            // A TS `interface` translates to Home `trait` (closest
            // structural equivalent).
            .interface_decl => try self.emitInterfaceAsTrait(node),
            .type_alias_decl => try self.emitTypeAlias(node),
            .enum_decl => try self.emitEnumDecl(node),
            .const_decl, .let_decl, .var_decl => try self.emitConstDecl(node),
            .namespace_decl, .module_decl => try self.emitNamespaceAsModule(node),
            .export_decl => try self.emitExport(node),
            else => {},
        }
    }

    fn emitFn(self: *HirEmitter, node: NodeId) !void {
        const f = hir_mod.fnDeclOf(self.hir, node);
        try self.write("pub fn ");
        if (f.name != hir_mod.none_node_id) try self.emitIdentifier(f.name);
        try self.write("(");
        const params = hir_mod.fnParams(self.hir, node);
        var emitted: u32 = 0;
        for (params) |p| {
            if (self.hir.kindOf(p) != .parameter) continue;
            const pp = hir_mod.parameterOf(self.hir, p);
            if (pp.flags.is_computed_binding_key) continue;
            if (emitted > 0) try self.write(", ");
            if (pp.flags.is_rest) try self.write("...");
            if (pp.name != hir_mod.none_node_id) try self.emitIdentifier(pp.name);
            if (pp.flags.is_optional) try self.write("?");
            if (pp.type_annotation != hir_mod.none_node_id) {
                try self.write(": ");
                try self.emitTypeNode(pp.type_annotation);
            }
            emitted += 1;
        }
        try self.write(") -> ");
        if (f.return_type != hir_mod.none_node_id) {
            try self.emitTypeNode(f.return_type);
        } else {
            try self.write("void");
        }
        try self.write(";");
        try self.write(self.options.newline);
    }

    fn emitClassAsStruct(self: *HirEmitter, node: NodeId) !void {
        const c = hir_mod.classOf(self.hir, node);
        try self.write("pub struct ");
        if (c.name != hir_mod.none_node_id) try self.emitIdentifier(c.name);
        try self.write(" {");
        const members = hir_mod.classMembers(self.hir, node);
        // Collect just the data-bearing properties; methods belong on
        // an `impl Name` block which is implementation, not declaration.
        var any = false;
        for (members) |m| {
            if (self.hir.kindOf(m) != .object_property) continue;
            const op = hir_mod.objectPropertyOf(self.hir, m);
            if (op.type_annotation == hir_mod.none_node_id) continue;
            if (!any) {
                try self.write(" ");
                any = true;
            } else {
                try self.write(", ");
            }
            try self.emitIdentifier(op.key);
            try self.write(": ");
            try self.emitTypeNode(op.type_annotation);
        }
        if (any) try self.write(" }") else try self.write("}");
        try self.write(self.options.newline);
    }

    fn emitInterfaceAsTrait(self: *HirEmitter, node: NodeId) !void {
        const i = hir_mod.interfaceOf(self.hir, node);
        try self.write("pub trait ");
        try self.emitIdentifier(i.name);
        try self.write(" {");
        const members = hir_mod.interfaceMembers(self.hir, node);
        if (members.len == 0) {
            try self.write("}");
            try self.write(self.options.newline);
            return;
        }
        try self.write(self.options.newline);
        self.depth += 1;
        for (members) |m| {
            if (self.hir.kindOf(m) != .interface_member) continue;
            const im = hir_mod.interfaceMemberOf(self.hir, m);
            try self.indent();
            try self.write("fn ");
            try self.write(self.interner.get(im.name));
            if (im.type_node != hir_mod.none_node_id and
                (self.hir.kindOf(im.type_node) == .fn_type or self.hir.kindOf(im.type_node) == .constructor_type))
            {
                const ft = hir_mod.fnTypeOf(self.hir, im.type_node);
                try self.write("(");
                var pi: u32 = 0;
                while (pi < ft.params_len) : (pi += 1) {
                    if (pi > 0) try self.write(", ");
                    const p = self.hir.child_pool.items[ft.params_start + pi];
                    if (self.hir.kindOf(p) != .parameter) continue;
                    const pp = hir_mod.parameterOf(self.hir, p);
                    if (pp.name != hir_mod.none_node_id) {
                        try self.emitIdentifier(pp.name);
                        try self.write(": ");
                    }
                    if (pp.type_annotation != hir_mod.none_node_id) {
                        try self.emitTypeNode(pp.type_annotation);
                    } else {
                        try self.write("unknown");
                    }
                }
                try self.write(") -> ");
                if (ft.return_type != hir_mod.none_node_id) {
                    try self.emitTypeNode(ft.return_type);
                } else {
                    try self.write("void");
                }
            } else {
                try self.write("() -> ");
                if (im.type_node != hir_mod.none_node_id) {
                    try self.emitTypeNode(im.type_node);
                } else {
                    try self.write("void");
                }
            }
            try self.write(";");
            try self.write(self.options.newline);
        }
        self.depth -= 1;
        try self.indent();
        try self.write("}");
        try self.write(self.options.newline);
    }

    fn emitTypeAlias(self: *HirEmitter, node: NodeId) !void {
        const t = hir_mod.typeAliasOf(self.hir, node);
        try self.write("pub type ");
        try self.emitIdentifier(t.name);
        try self.write(" = ");
        if (t.aliased != hir_mod.none_node_id) {
            try self.emitTypeNode(t.aliased);
        } else {
            try self.write("unknown");
        }
        try self.write(";");
        try self.write(self.options.newline);
    }

    fn emitEnumDecl(self: *HirEmitter, node: NodeId) !void {
        const e = hir_mod.enumOf(self.hir, node);
        try self.write("pub enum ");
        try self.emitIdentifier(e.name);
        try self.write(" {");
        const members = hir_mod.enumMembers(self.hir, node);
        if (members.len == 0) {
            try self.write("}");
            try self.write(self.options.newline);
            return;
        }
        try self.write(" ");
        var first = true;
        for (members) |m| {
            if (self.hir.kindOf(m) != .object_property) continue;
            const op = hir_mod.objectPropertyOf(self.hir, m);
            if (!first) try self.write(", ");
            first = false;
            try self.emitIdentifier(op.key);
        }
        try self.write(" }");
        try self.write(self.options.newline);
    }

    fn emitConstDecl(self: *HirEmitter, node: NodeId) !void {
        const v = hir_mod.varDeclOf(self.hir, node);
        try self.write("pub const ");
        if (v.name != hir_mod.none_node_id) try self.emitIdentifier(v.name);
        if (v.type_annotation != hir_mod.none_node_id) {
            try self.write(": ");
            try self.emitTypeNode(v.type_annotation);
        }
        try self.write(";");
        try self.write(self.options.newline);
    }

    fn writeEscapedQuotedString(self: *HirEmitter, text: []const u8) !void {
        try self.write("\"");
        for (text) |ch| {
            switch (ch) {
                '"' => try self.write("\\\""),
                '\\' => try self.write("\\\\"),
                '\n' => try self.write("\\n"),
                '\r' => try self.write("\\r"),
                '\t' => try self.write("\\t"),
                else => try self.write(&[_]u8{ch}),
            }
        }
        try self.write("\"");
    }

    fn emitNamespaceAsModule(self: *HirEmitter, node: NodeId) !void {
        const n = hir_mod.namespaceOf(self.hir, node);
        if (n.name == hir_mod.none_node_id) return;
        const mod_name: []const u8 = switch (self.hir.kindOf(n.name)) {
            .identifier => self.interner.get(hir_mod.identifierOf(self.hir, n.name).name),
            .literal_string => self.interner.get(hir_mod.literalStringOf(self.hir, n.name).value),
            else => return,
        };
        try self.write("declare module ");
        try self.writeEscapedQuotedString(mod_name);
        try self.write(" {");
        const body = hir_mod.namespaceBody(self.hir, node);
        if (body.len == 0) {
            try self.write("}");
            try self.write(self.options.newline);
            return;
        }
        try self.write(self.options.newline);
        self.depth += 1;
        for (body) |s| {
            if (!self.shouldEmit(s)) continue;
            try self.emitDeclaration(s);
        }
        self.depth -= 1;
        try self.indent();
        try self.write("}");
        try self.write(self.options.newline);
    }

    fn emitExport(self: *HirEmitter, node: NodeId) !void {
        const ex = hir_mod.exportOf(self.hir, node);
        if (ex.decl != hir_mod.none_node_id) {
            // `export <decl>` — re-print the inner decl with `pub` (the
            // existing emitDeclaration path already prefixes it).
            switch (self.hir.kindOf(ex.decl)) {
                .fn_decl => try self.emitFn(ex.decl),
                .class_decl => try self.emitClassAsStruct(ex.decl),
                .interface_decl => try self.emitInterfaceAsTrait(ex.decl),
                .type_alias_decl => try self.emitTypeAlias(ex.decl),
                .enum_decl => try self.emitEnumDecl(ex.decl),
                .const_decl, .let_decl, .var_decl => try self.emitConstDecl(ex.decl),
                .namespace_decl, .module_decl => try self.emitNamespaceAsModule(ex.decl),
                else => {},
            }
        }
    }

    fn emitIdentifier(self: *HirEmitter, node: NodeId) !void {
        if (self.hir.kindOf(node) != .identifier) return;
        const id = hir_mod.identifierOf(self.hir, node);
        try self.write(self.interner.get(id.name));
    }

    /// Re-print an HIR type-node id as Home type syntax. Recurses
    /// through the type-node tree, mapping TS canonical primitive
    /// names to Home counterparts (`number → f64`, `string → str`,
    /// `boolean → bool`, `bigint → i64`).
    fn emitTypeNode(self: *HirEmitter, node: NodeId) anyerror!void {
        switch (self.hir.kindOf(node)) {
            .type_ref => {
                const r = hir_mod.typeRefOf(self.hir, node);
                const qualifier = hir_mod.typeRefQualifier(self.hir, node);
                for (qualifier) |q| {
                    try self.emitIdentifier(q);
                    try self.write(".");
                }
                const name = self.interner.get(r.name);
                try self.write(mapPrimitive(name));
                const args = hir_mod.typeRefArgs(self.hir, node);
                if (args.len > 0) {
                    try self.write("<");
                    for (args, 0..) |a, i| {
                        if (i > 0) try self.write(", ");
                        try self.emitTypeNode(a);
                    }
                    try self.write(">");
                }
            },
            .union_type => {
                const members = hir_mod.unionTypeMembers(self.hir, node);
                for (members, 0..) |m, i| {
                    if (i > 0) try self.write(" | ");
                    try self.emitTypeNode(m);
                }
            },
            .intersection_type => {
                const members = hir_mod.intersectionTypeMembers(self.hir, node);
                for (members, 0..) |m, i| {
                    if (i > 0) try self.write(" & ");
                    try self.emitTypeNode(m);
                }
            },
            .array_type => {
                // `T[]` round-trips as Home's `Vec<T>`.
                const a = hir_mod.arrayTypeOf(self.hir, node);
                try self.write("Vec<");
                try self.emitTypeNode(a.element);
                try self.write(">");
            },
            .tuple_type => {
                // `[T, U]` round-trips as Home's `(T, U)` tuple.
                const elems = hir_mod.tupleTypeElements(self.hir, node);
                try self.write("(");
                for (elems, 0..) |e, i| {
                    if (i > 0) try self.write(", ");
                    try self.emitTypeNode(e);
                }
                try self.write(")");
            },
            .fn_type, .constructor_type => {
                const ft = hir_mod.fnTypeOf(self.hir, node);
                try self.write("fn(");
                const params_start = ft.params_start;
                const params_len = ft.params_len;
                var i: u32 = 0;
                var emitted: u32 = 0;
                while (i < params_len) : (i += 1) {
                    const p = self.hir.child_pool.items[params_start + i];
                    if (self.hir.kindOf(p) != .parameter) continue;
                    const pp = hir_mod.parameterOf(self.hir, p);
                    if (emitted > 0) try self.write(", ");
                    if (pp.name != hir_mod.none_node_id) {
                        try self.emitIdentifier(pp.name);
                        try self.write(": ");
                    }
                    if (pp.type_annotation != hir_mod.none_node_id) {
                        try self.emitTypeNode(pp.type_annotation);
                    } else {
                        try self.write("unknown");
                    }
                    emitted += 1;
                }
                try self.write(") -> ");
                if (ft.return_type != hir_mod.none_node_id) {
                    try self.emitTypeNode(ft.return_type);
                } else {
                    try self.write("void");
                }
            },
            .object_type => {
                const members = hir_mod.objectTypeMembers(self.hir, node);
                try self.write("{");
                var emitted: usize = 0;
                for (members) |m| {
                    if (self.hir.kindOf(m) != .interface_member) continue;
                    if (emitted == 0) try self.write(" ") else try self.write(", ");
                    const im = hir_mod.interfaceMemberOf(self.hir, m);
                    try self.write(self.interner.get(im.name));
                    if (im.type_node != hir_mod.none_node_id) {
                        try self.write(": ");
                        try self.emitTypeNode(im.type_node);
                    }
                    emitted += 1;
                }
                if (emitted > 0) try self.write(" ");
                try self.write("}");
            },
            .type_literal => {
                const lt = hir_mod.literalTypeOf(self.hir, node);
                if (lt.negative) try self.write("-");
                switch (self.hir.kindOf(lt.literal)) {
                    .literal_string => {
                        const s = hir_mod.literalStringOf(self.hir, lt.literal);
                        try self.writeEscapedQuotedString(self.interner.get(s.value));
                    },
                    .literal_number => {
                        const v = hir_mod.literalNumberOf(self.hir, lt.literal);
                        const num_str = try std.fmt.allocPrint(self.gpa, "{d}", .{v});
                        defer self.gpa.free(num_str);
                        try self.write(num_str);
                    },
                    .literal_bool => {
                        const v = hir_mod.literalBoolOf(self.hir, lt.literal);
                        try self.write(if (v) "true" else "false");
                    },
                    else => try self.write("unknown"),
                }
            },
            .keyof_type => {
                // Home doesn't have `keyof` natively; round-trip the TS
                // form as a comment-style placeholder so downstream
                // tools can spot it. Follow-up: design Home equivalent.
                const k = hir_mod.keyofTypeOf(self.hir, node);
                try self.write("keyof ");
                try self.emitTypeNode(k.operand);
            },
            else => try self.write("unknown"),
        }
    }
};

/// Map a TS canonical primitive name to its Home counterpart. Names
/// that aren't recognized pass through unchanged so user-defined
/// types (`Vec`, `Option`, `MyStruct`) survive untouched.
fn mapPrimitive(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "number")) return "f64";
    if (std.mem.eql(u8, name, "string")) return "str";
    if (std.mem.eql(u8, name, "boolean")) return "bool";
    if (std.mem.eql(u8, name, "bigint")) return "i64";
    if (std.mem.eql(u8, name, "symbol")) return "Symbol";
    if (std.mem.eql(u8, name, "object")) return "Object";
    return name;
}

// =============================================================================
// Declaration source map (`.d.hm.map`).
// =============================================================================
//
// Symmetric to TypeScript's `.d.ts.map`: when `declaration_map: true`,
// the emitter writes a parallel `.d.hm.map` next to the `.d.hm`. The
// map is a Source Map V3 JSON object whose `mappings` field, in the
// fullness of time, will encode positions in the `.d.hm` back to the
// original `.home` source. v0 ships the framing only — empty
// `mappings` so consumers (LSP, devtools) parse the file successfully
// without erroring. Real position-preserving mappings land alongside
// the symbol-driven re-printer in a follow-up.
//
// Shape (Source Map V3, minimal):
//   { "version": 3, "sources": ["mod.home"], "mappings": "" }
//
// Optional fields the spec allows but we omit at v0: `file`,
// `sourcesContent`, `names`, `sourceRoot`. Tooling tolerates their
// absence.

pub const DeclarationMapOptions = struct {
    /// Optional `file` field — the basename of the `.d.hm` this map
    /// pairs with. When null, the field is omitted.
    file: ?[]const u8 = null,
};

/// Render a minimal Source Map V3 JSON for a `.d.hm` file. `source`
/// is the original `.home` source path that the declaration was
/// generated from; it goes into the `sources` array as a single
/// entry. Caller owns the returned bytes.
pub fn renderDeclarationMap(
    gpa: std.mem.Allocator,
    source: []const u8,
    options: DeclarationMapOptions,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"version\":3");
    if (options.file) |f| {
        try out.appendSlice(gpa, ",\"file\":");
        try writeJsonString(gpa, &out, f);
    }
    try out.appendSlice(gpa, ",\"sources\":[");
    try writeJsonString(gpa, &out, source);
    try out.appendSlice(gpa, "],\"mappings\":\"\"}");
    return out.toOwnedSlice(gpa);
}

/// Append a JSON-encoded string literal (`"..."`) to `out`. Escapes
/// the bare minimum required by RFC 8259: `\`, `"`, and ASCII
/// control characters. Source-map paths are typically plain ASCII so
/// this stays cheap on the hot path.
fn writeJsonString(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    s: []const u8,
) !void {
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0...0x08, 0x0B, 0x0C, 0x0E...0x1F => {
                var buf: [6]u8 = undefined;
                _ = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable;
                try out.appendSlice(gpa, &buf);
            },
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

/// Canonical built-in `.d.hm` declaration text for each stdlib bundle.
pub fn builtinLibSource(lib: Lib) []const u8 {
    return switch (lib) {
        .core =>
            \\// Auto-generated .d.hm file. Do not edit.
            \\pub type Int = i64;
            \\pub type Float = f64;
            \\pub type Str = str;
            \\pub fn panic(message: str) -> never;
            \\pub fn assert(condition: bool) -> void;
            \\
        ,
        .io =>
            \\// Auto-generated .d.hm file. Do not edit.
            \\pub fn print(message: str) -> void;
            \\pub fn println(message: str) -> void;
            \\pub fn read_file(path: str) -> Result<str, str>;
            \\pub fn write_file(path: str, content: str) -> Result<void, str>;
            \\
        ,
        .concurrency =>
            \\// Auto-generated .d.hm file. Do not edit.
            \\pub struct ThreadHandle { id: u64 }
            \\pub fn sleep_ms(ms: u64) -> void;
            \\pub fn yield_now() -> void;
            \\
        ,
        .collections =>
            \\// Auto-generated .d.hm file. Do not edit.
            \\pub type StringList = Vec<str>;
            \\pub fn len_str(value: str) -> usize;
            \\
        ,
        .time =>
            \\// Auto-generated .d.hm file. Do not edit.
            \\pub struct Duration { nanos: u64 }
            \\pub fn now_ms() -> i64;
            \\
        ,
        .ffi =>
            \\// Auto-generated .d.hm file. Do not edit.
            \\pub type RawPtr = usize;
            \\extern fn malloc(size: usize) -> usize;
            \\extern fn free(ptr: usize) -> void;
            \\
    };
}

/// Split `s` at top-level occurrences of `delim` (ignoring delimiters inside
/// `<>`, `()`, `{}`, `[]`, or string literals).
fn splitTopLevel(gpa: std.mem.Allocator, s: []const u8, delim: u8) !std.ArrayListUnmanaged([]const u8) {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer parts.deinit(gpa);
    var angle: usize = 0;
    var paren: usize = 0;
    var brace: usize = 0;
    var bracket: usize = 0;
    var in_str: u8 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_str != 0) {
            if (c == '\\' and i + 1 < s.len) {
                i += 1;
                continue;
            }
            if (c == in_str) in_str = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_str = c;
            continue;
        }
        switch (c) {
            '<' => angle += 1,
            '>' => {
                // Skip `->` and `=>` arrows so they do not decrement angle depth.
                if (i > 0 and (s[i - 1] == '-' or s[i - 1] == '=')) continue;
                if (angle > 0) angle -= 1;
            },
            '(' => paren += 1,
            ')' => if (paren > 0) {
                paren -= 1;
            },
            '{' => brace += 1,
            '}' => if (brace > 0) {
                brace -= 1;
            },
            '[' => bracket += 1,
            ']' => if (bracket > 0) {
                bracket -= 1;
            },
            else => {},
        }
        if (c == delim and angle == 0 and paren == 0 and brace == 0 and bracket == 0) {
            try parts.append(gpa, std.mem.trim(u8, s[start..i], " \t\r\n"));
            start = i + 1;
        }
    }
    const tail = std.mem.trim(u8, s[start..], " \t\r\n");
    if (tail.len > 0 or parts.items.len > 0) {
        try parts.append(gpa, tail);
    }
    return parts;
}

fn findTopLevelArrow(s: []const u8, arrow: []const u8) ?usize {
    var angle: usize = 0;
    var paren: usize = 0;
    var brace: usize = 0;
    var bracket: usize = 0;
    var in_str: u8 = 0;
    var i: usize = 0;
    while (i + arrow.len <= s.len) : (i += 1) {
        const c = s[i];
        if (in_str != 0) {
            if (c == '\\' and i + 1 < s.len) {
                i += 1;
                continue;
            }
            if (c == in_str) in_str = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_str = c;
            continue;
        }
        if (angle == 0 and paren == 0 and brace == 0 and bracket == 0 and
            std.mem.eql(u8, s[i .. i + arrow.len], arrow))
        {
            return i;
        }
        switch (c) {
            '<' => angle += 1,
            '>' => {
                if (i > 0 and (s[i - 1] == '-' or s[i - 1] == '=')) continue;
                if (angle > 0) angle -= 1;
            },
            '(' => paren += 1,
            ')' => if (paren > 0) {
                paren -= 1;
            },
            '{' => brace += 1,
            '}' => if (brace > 0) {
                brace -= 1;
            },
            '[' => bracket += 1,
            ']' => if (bracket > 0) {
                bracket -= 1;
            },
            else => {},
        }
    }
    return null;
}

fn findMatchingDelimiter(s: []const u8, open_idx: usize, open_ch: u8, close_ch: u8) ?usize {
    var depth: usize = 0;
    var in_str: u8 = 0;
    var i: usize = open_idx;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_str != 0) {
            if (c == '\\' and i + 1 < s.len) {
                i += 1;
                continue;
            }
            if (c == in_str) in_str = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_str = c;
            continue;
        }
        if (c == open_ch) {
            depth += 1;
        } else if (c == close_ch) {
            if (close_ch == '>' and i > 0 and (s[i - 1] == '-' or s[i - 1] == '=')) continue;
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// Map a Home type expression to its canonical TypeScript type expression.
/// Caller owns the returned slice.
pub fn mapHomeTypeToTs(gpa: std.mem.Allocator, raw: []const u8) anyerror![]u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return gpa.dupe(u8, "void");

    // Top-level union `A | B`
    {
        var union_parts = try splitTopLevel(gpa, t, '|');
        defer union_parts.deinit(gpa);
        if (union_parts.items.len > 1) {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(gpa);
            for (union_parts.items, 0..) |part, idx| {
                if (idx > 0) try out.appendSlice(gpa, " | ");
                const mapped = try mapHomeTypeToTs(gpa, part);
                defer gpa.free(mapped);
                try out.appendSlice(gpa, mapped);
            }
            return out.toOwnedSlice(gpa);
        }
    }

    // Top-level intersection `A & B`
    {
        var inter_parts = try splitTopLevel(gpa, t, '&');
        defer inter_parts.deinit(gpa);
        if (inter_parts.items.len > 1) {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(gpa);
            for (inter_parts.items, 0..) |part, idx| {
                if (idx > 0) try out.appendSlice(gpa, " & ");
                const mapped = try mapHomeTypeToTs(gpa, part);
                defer gpa.free(mapped);
                try out.appendSlice(gpa, mapped);
            }
            return out.toOwnedSlice(gpa);
        }
    }

    // Function type `fn(a: T, b: U) -> R` or `fn(a: T): R`
    if (std.mem.startsWith(u8, t, "fn(") or std.mem.startsWith(u8, t, "fn (")) {
        const open = std.mem.indexOfScalar(u8, t, '(').?;
        if (findMatchingDelimiter(t, open, '(', ')')) |close| {
            const params_raw = std.mem.trim(u8, t[open + 1 .. close], " \t\r\n");
            const rest = std.mem.trim(u8, t[close + 1 ..], " \t\r\n");
            const ret_raw = if (std.mem.startsWith(u8, rest, "->"))
                std.mem.trim(u8, rest[2..], " \t\r\n")
            else if (std.mem.startsWith(u8, rest, ":"))
                std.mem.trim(u8, rest[1..], " \t\r\n")
            else
                "void";
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.append(gpa, '(');
            if (params_raw.len > 0) {
                var params = try splitTopLevel(gpa, params_raw, ',');
                defer params.deinit(gpa);
                for (params.items, 0..) |p, idx| {
                    if (p.len == 0) continue;
                    if (idx > 0) try out.appendSlice(gpa, ", ");
                    if (findTopLevelArrow(p, ":")) |colon| {
                        const pname = std.mem.trim(u8, p[0..colon], " \t\r\n");
                        const pty = try mapHomeTypeToTs(gpa, p[colon + 1 ..]);
                        defer gpa.free(pty);
                        try out.appendSlice(gpa, pname);
                        try out.appendSlice(gpa, ": ");
                        try out.appendSlice(gpa, pty);
                    } else {
                        var nbuf: [24]u8 = undefined;
                        const pname = std.fmt.bufPrint(&nbuf, "arg{d}", .{idx}) catch unreachable;
                        const pty = try mapHomeTypeToTs(gpa, p);
                        defer gpa.free(pty);
                        try out.appendSlice(gpa, pname);
                        try out.appendSlice(gpa, ": ");
                        try out.appendSlice(gpa, pty);
                    }
                }
            }
            const ret_ts = try mapHomeTypeToTs(gpa, ret_raw);
            defer gpa.free(ret_ts);
            try out.appendSlice(gpa, ") => ");
            try out.appendSlice(gpa, ret_ts);
            return out.toOwnedSlice(gpa);
        }
    }

    // Optional shorthand `?T`
    if (t[0] == '?') {
        const inner = try mapHomeTypeToTs(gpa, t[1..]);
        defer gpa.free(inner);
        if (std.mem.indexOf(u8, inner, "=>") != null) {
            return std.fmt.allocPrint(gpa, "({s}) | undefined", .{inner});
        }
        return std.fmt.allocPrint(gpa, "{s} | undefined", .{inner});
    }

    // Reference / pointer wrappers `&T`, `&mut T`, `*T`
    if (std.mem.startsWith(u8, t, "&mut ")) return mapHomeTypeToTs(gpa, t[5..]);
    if (t[0] == '&' or t[0] == '*') return mapHomeTypeToTs(gpa, t[1..]);

    // Slice `[]T` or array `[T]` / `[T; N]`
    if (std.mem.startsWith(u8, t, "[]")) {
        const elem = try mapHomeTypeToTs(gpa, t[2..]);
        defer gpa.free(elem);
        if (std.mem.indexOfAny(u8, elem, "|&") != null or std.mem.indexOf(u8, elem, "=>") != null) {
            return std.fmt.allocPrint(gpa, "({s})[]", .{elem});
        }
        return std.fmt.allocPrint(gpa, "{s}[]", .{elem});
    }
    if (t[0] == '[' and t[t.len - 1] == ']') {
        const inner_raw = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
        const elem_raw = if (findTopLevelArrow(inner_raw, ";")) |semi|
            inner_raw[0..semi]
        else
            inner_raw;
        const elem = try mapHomeTypeToTs(gpa, elem_raw);
        defer gpa.free(elem);
        if (std.mem.indexOfAny(u8, elem, "|&") != null or std.mem.indexOf(u8, elem, "=>") != null) {
            return std.fmt.allocPrint(gpa, "({s})[]", .{elem});
        }
        return std.fmt.allocPrint(gpa, "{s}[]", .{elem});
    }

    // Tuple `(A, B)` or parenthesized `(T)`
    if (t[0] == '(' and t[t.len - 1] == ')') {
        if (findMatchingDelimiter(t, 0, '(', ')') == t.len - 1) {
            const inner = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
            if (inner.len == 0) return gpa.dupe(u8, "void");
            var parts = try splitTopLevel(gpa, inner, ',');
            defer parts.deinit(gpa);
            if (parts.items.len == 1) {
                return mapHomeTypeToTs(gpa, parts.items[0]);
            }
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.append(gpa, '[');
            for (parts.items, 0..) |part, idx| {
                if (part.len == 0) continue;
                if (idx > 0) try out.appendSlice(gpa, ", ");
                const mapped = try mapHomeTypeToTs(gpa, part);
                defer gpa.free(mapped);
                try out.appendSlice(gpa, mapped);
            }
            try out.append(gpa, ']');
            return out.toOwnedSlice(gpa);
        }
    }

    // Inline object/struct type `{ x: f64, y: str }`
    if (t[0] == '{' and t[t.len - 1] == '}') {
        const inner = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
        if (inner.len == 0) return gpa.dupe(u8, "{}");
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "{ ");
        var fields = try splitTopLevel(gpa, inner, ',');
        defer fields.deinit(gpa);
        var emitted: usize = 0;
        for (fields.items) |f| {
            const trimmed = std.mem.trim(u8, f, " \t\r\n;");
            if (trimmed.len == 0) continue;
            if (emitted > 0) try out.appendSlice(gpa, "; ");
            if (findTopLevelArrow(trimmed, ":")) |colon| {
                const fname = std.mem.trim(u8, trimmed[0..colon], " \t\r\n");
                const fty = try mapHomeTypeToTs(gpa, trimmed[colon + 1 ..]);
                defer gpa.free(fty);
                try out.appendSlice(gpa, fname);
                try out.appendSlice(gpa, ": ");
                try out.appendSlice(gpa, fty);
                emitted += 1;
            }
        }
        try out.appendSlice(gpa, " }");
        return out.toOwnedSlice(gpa);
    }

    // Generic application `Name<A, B>`
    if (std.mem.indexOfScalar(u8, t, '<')) |lt| {
        if (t[t.len - 1] == '>' and findMatchingDelimiter(t, lt, '<', '>') == t.len - 1) {
            const base = std.mem.trim(u8, t[0..lt], " \t\r\n");
            const args_raw = std.mem.trim(u8, t[lt + 1 .. t.len - 1], " \t\r\n");
            var args = try splitTopLevel(gpa, args_raw, ',');
            defer args.deinit(gpa);

            if (std.mem.eql(u8, base, "Option") and args.items.len == 1) {
                const inner = try mapHomeTypeToTs(gpa, args.items[0]);
                defer gpa.free(inner);
                if (std.mem.indexOf(u8, inner, "=>") != null) {
                    return std.fmt.allocPrint(gpa, "({s}) | undefined", .{inner});
                }
                return std.fmt.allocPrint(gpa, "{s} | undefined", .{inner});
            }
            if (std.mem.eql(u8, base, "Result")) {
                if (args.items.len == 1) {
                    const ok_ty = try mapHomeTypeToTs(gpa, args.items[0]);
                    defer gpa.free(ok_ty);
                    return std.fmt.allocPrint(gpa, "{s} | undefined", .{ok_ty});
                }
                if (args.items.len >= 2) {
                    const ok_ty = try mapHomeTypeToTs(gpa, args.items[0]);
                    defer gpa.free(ok_ty);
                    const err_ty = try mapHomeTypeToTs(gpa, args.items[1]);
                    defer gpa.free(err_ty);
                    return std.fmt.allocPrint(
                        gpa,
                        "{{ ok: true; value: {s} }} | {{ ok: false; error: {s} }}",
                        .{ ok_ty, err_ty },
                    );
                }
            }
            if (std.mem.eql(u8, base, "Vec") and args.items.len == 1) {
                const elem = try mapHomeTypeToTs(gpa, args.items[0]);
                defer gpa.free(elem);
                if (std.mem.indexOfAny(u8, elem, "|&") != null or std.mem.indexOf(u8, elem, "=>") != null) {
                    return std.fmt.allocPrint(gpa, "({s})[]", .{elem});
                }
                return std.fmt.allocPrint(gpa, "{s}[]", .{elem});
            }

            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.appendSlice(gpa, base);
            try out.append(gpa, '<');
            for (args.items, 0..) |arg, idx| {
                if (idx > 0) try out.appendSlice(gpa, ", ");
                const mapped = try mapHomeTypeToTs(gpa, arg);
                defer gpa.free(mapped);
                try out.appendSlice(gpa, mapped);
            }
            try out.append(gpa, '>');
            return out.toOwnedSlice(gpa);
        }
    }

    // Primitive & nominal names
    if (std.mem.eql(u8, t, "f64") or std.mem.eql(u8, t, "f32") or
        std.mem.eql(u8, t, "float") or std.mem.eql(u8, t, "int") or
        std.mem.eql(u8, t, "i8") or std.mem.eql(u8, t, "i16") or
        std.mem.eql(u8, t, "i32") or std.mem.eql(u8, t, "isize") or
        std.mem.eql(u8, t, "u8") or std.mem.eql(u8, t, "u16") or
        std.mem.eql(u8, t, "u32") or std.mem.eql(u8, t, "usize") or
        std.mem.eql(u8, t, "number"))
    {
        return gpa.dupe(u8, "number");
    }
    if (std.mem.eql(u8, t, "i64") or std.mem.eql(u8, t, "u64") or
        std.mem.eql(u8, t, "i128") or std.mem.eql(u8, t, "u128") or
        std.mem.eql(u8, t, "bigint"))
    {
        return gpa.dupe(u8, "bigint");
    }
    if (std.mem.eql(u8, t, "str") or std.mem.eql(u8, t, "string")) return gpa.dupe(u8, "string");
    if (std.mem.eql(u8, t, "bool") or std.mem.eql(u8, t, "boolean")) return gpa.dupe(u8, "boolean");
    if (std.mem.eql(u8, t, "void")) return gpa.dupe(u8, "void");
    if (std.mem.eql(u8, t, "never")) return gpa.dupe(u8, "never");
    if (std.mem.eql(u8, t, "unknown")) return gpa.dupe(u8, "unknown");
    if (std.mem.eql(u8, t, "Symbol")) return gpa.dupe(u8, "symbol");
    if (std.mem.eql(u8, t, "Object")) return gpa.dupe(u8, "object");

    return gpa.dupe(u8, t);
}

fn parseResultBranch(branch: []const u8, expected_ok: []const u8, payload_field: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, branch, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return null;
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    const semi = std.mem.indexOfScalar(u8, inner, ';') orelse return null;
    const first = std.mem.trim(u8, inner[0..semi], " \t\r\n");
    const second = std.mem.trim(u8, inner[semi + 1 ..], " \t\r\n;");
    const ok_prefix = if (std.mem.eql(u8, expected_ok, "true")) "ok: true" else "ok: false";
    if (!std.mem.eql(u8, first, ok_prefix)) return null;
    const colon = std.mem.indexOfScalar(u8, second, ':') orelse return null;
    const field_name = std.mem.trim(u8, second[0..colon], " \t\r\n");
    if (!std.mem.eql(u8, field_name, payload_field)) return null;
    return std.mem.trim(u8, second[colon + 1 ..], " \t\r\n");
}

/// Map a TypeScript type expression to its canonical Home type expression.
/// Exact inverse of `mapHomeTypeToTs` on the canonical cross-frontend subset.
/// Caller owns the returned slice.
pub fn mapTsTypeToHome(gpa: std.mem.Allocator, raw: []const u8) anyerror![]u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return gpa.dupe(u8, "void");

    // Top-level function type `(a: T) => R`
    if (t[0] == '(') {
        if (findMatchingDelimiter(t, 0, '(', ')')) |close| {
            const after = std.mem.trim(u8, t[close + 1 ..], " \t\r\n");
            if (std.mem.startsWith(u8, after, "=>")) {
                const params_raw = std.mem.trim(u8, t[1..close], " \t\r\n");
                const ret_raw = std.mem.trim(u8, after[2..], " \t\r\n");
                var out: std.ArrayListUnmanaged(u8) = .empty;
                errdefer out.deinit(gpa);
                try out.appendSlice(gpa, "fn(");
                if (params_raw.len > 0) {
                    var params = try splitTopLevel(gpa, params_raw, ',');
                    defer params.deinit(gpa);
                    for (params.items, 0..) |p, idx| {
                        if (p.len == 0) continue;
                        if (idx > 0) try out.appendSlice(gpa, ", ");
                        if (findTopLevelArrow(p, ":")) |colon| {
                            const raw_name = std.mem.trim(u8, p[0..colon], " \t\r\n");
                            const is_opt = raw_name.len > 0 and raw_name[raw_name.len - 1] == '?';
                            const pname = std.mem.trim(u8, raw_name, " \t\r\n?");
                            const pty = try mapTsTypeToHome(gpa, p[colon + 1 ..]);
                            defer gpa.free(pty);
                            try out.appendSlice(gpa, pname);
                            try out.appendSlice(gpa, ": ");
                            if (is_opt and !std.mem.startsWith(u8, pty, "Option<")) {
                                try out.appendSlice(gpa, "Option<");
                                try out.appendSlice(gpa, pty);
                                try out.append(gpa, '>');
                            } else {
                                try out.appendSlice(gpa, pty);
                            }
                        } else {
                            const pty = try mapTsTypeToHome(gpa, p);
                            defer gpa.free(pty);
                            try out.appendSlice(gpa, pty);
                        }
                    }
                }
                const ret_hm = try mapTsTypeToHome(gpa, ret_raw);
                defer gpa.free(ret_hm);
                try out.appendSlice(gpa, ") -> ");
                try out.appendSlice(gpa, ret_hm);
                return out.toOwnedSlice(gpa);
            }
        }
    }

    // Top-level union `A | B`
    {
        var union_parts = try splitTopLevel(gpa, t, '|');
        defer union_parts.deinit(gpa);
        if (union_parts.items.len > 1) {
            // Canonical Result<T, E> discriminated union
            if (union_parts.items.len == 2) {
                if (parseResultBranch(union_parts.items[0], "true", "value")) |ok_raw| {
                    if (parseResultBranch(union_parts.items[1], "false", "error")) |err_raw| {
                        const ok_hm = try mapTsTypeToHome(gpa, ok_raw);
                        defer gpa.free(ok_hm);
                        const err_hm = try mapTsTypeToHome(gpa, err_raw);
                        defer gpa.free(err_hm);
                        return std.fmt.allocPrint(gpa, "Result<{s}, {s}>", .{ ok_hm, err_hm });
                    }
                }
            }
            // Optional `T | undefined` or `T | null`
            var has_nullish = false;
            var non_nullish: std.ArrayListUnmanaged([]const u8) = .empty;
            defer non_nullish.deinit(gpa);
            for (union_parts.items) |part| {
                if (std.mem.eql(u8, part, "undefined") or std.mem.eql(u8, part, "null")) {
                    has_nullish = true;
                } else if (part.len > 0) {
                    try non_nullish.append(gpa, part);
                }
            }
            if (has_nullish and non_nullish.items.len == 1) {
                const inner = try mapTsTypeToHome(gpa, non_nullish.items[0]);
                defer gpa.free(inner);
                return std.fmt.allocPrint(gpa, "Option<{s}>", .{inner});
            }
            if (has_nullish and non_nullish.items.len > 1) {
                var inner_buf: std.ArrayListUnmanaged(u8) = .empty;
                errdefer inner_buf.deinit(gpa);
                for (non_nullish.items, 0..) |part, idx| {
                    if (idx > 0) try inner_buf.appendSlice(gpa, " | ");
                    const mapped = try mapTsTypeToHome(gpa, part);
                    defer gpa.free(mapped);
                    try inner_buf.appendSlice(gpa, mapped);
                }
                const inner = try inner_buf.toOwnedSlice(gpa);
                defer gpa.free(inner);
                return std.fmt.allocPrint(gpa, "Option<{s}>", .{inner});
            }

            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(gpa);
            for (union_parts.items, 0..) |part, idx| {
                if (idx > 0) try out.appendSlice(gpa, " | ");
                const mapped = try mapTsTypeToHome(gpa, part);
                defer gpa.free(mapped);
                try out.appendSlice(gpa, mapped);
            }
            return out.toOwnedSlice(gpa);
        }
    }

    // Top-level intersection `A & B`
    {
        var inter_parts = try splitTopLevel(gpa, t, '&');
        defer inter_parts.deinit(gpa);
        if (inter_parts.items.len > 1) {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(gpa);
            for (inter_parts.items, 0..) |part, idx| {
                if (idx > 0) try out.appendSlice(gpa, " & ");
                const mapped = try mapTsTypeToHome(gpa, part);
                defer gpa.free(mapped);
                try out.appendSlice(gpa, mapped);
            }
            return out.toOwnedSlice(gpa);
        }
    }

    // Array suffix `T[]`
    if (std.mem.endsWith(u8, t, "[]")) {
        var elem_raw = std.mem.trim(u8, t[0 .. t.len - 2], " \t\r\n");
        if (elem_raw.len >= 2 and elem_raw[0] == '(' and elem_raw[elem_raw.len - 1] == ')' and
            findMatchingDelimiter(elem_raw, 0, '(', ')') == elem_raw.len - 1)
        {
            elem_raw = elem_raw[1 .. elem_raw.len - 1];
        }
        const elem = try mapTsTypeToHome(gpa, elem_raw);
        defer gpa.free(elem);
        return std.fmt.allocPrint(gpa, "Vec<{s}>", .{elem});
    }

    // Tuple `[A, B]`
    if (t[0] == '[' and t[t.len - 1] == ']' and findMatchingDelimiter(t, 0, '[', ']') == t.len - 1) {
        const inner = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
        var parts = try splitTopLevel(gpa, inner, ',');
        defer parts.deinit(gpa);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.append(gpa, '(');
        var emitted: usize = 0;
        for (parts.items) |part| {
            if (part.len == 0) continue;
            if (emitted > 0) try out.appendSlice(gpa, ", ");
            const mapped = try mapTsTypeToHome(gpa, part);
            defer gpa.free(mapped);
            try out.appendSlice(gpa, mapped);
            emitted += 1;
        }
        try out.append(gpa, ')');
        return out.toOwnedSlice(gpa);
    }

    // Object literal `{ x: number; y: string }` or `{ x: number, y: string }`
    if (t[0] == '{' and t[t.len - 1] == '}' and findMatchingDelimiter(t, 0, '{', '}') == t.len - 1) {
        const inner = std.mem.trim(u8, t[1 .. t.len - 1], " \t\r\n");
        if (inner.len == 0) return gpa.dupe(u8, "{}");
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "{ ");
        var semi_fields = try splitTopLevel(gpa, inner, ';');
        defer semi_fields.deinit(gpa);
        var emitted: usize = 0;
        for (semi_fields.items) |sf| {
            var comma_fields = try splitTopLevel(gpa, sf, ',');
            defer comma_fields.deinit(gpa);
            for (comma_fields.items) |f| {
                const trimmed = std.mem.trim(u8, f, " \t\r\n,;");
                if (trimmed.len == 0) continue;
                if (emitted > 0) try out.appendSlice(gpa, ", ");
                if (findTopLevelArrow(trimmed, ":")) |colon| {
                    const raw_name = std.mem.trim(u8, trimmed[0..colon], " \t\r\n");
                    const is_opt = raw_name.len > 0 and raw_name[raw_name.len - 1] == '?';
                    const fname = if (is_opt) raw_name[0 .. raw_name.len - 1] else raw_name;
                    const fty = try mapTsTypeToHome(gpa, trimmed[colon + 1 ..]);
                    defer gpa.free(fty);
                    try out.appendSlice(gpa, fname);
                    try out.appendSlice(gpa, ": ");
                    if (is_opt) {
                        try out.appendSlice(gpa, "Option<");
                        try out.appendSlice(gpa, fty);
                        try out.append(gpa, '>');
                    } else {
                        try out.appendSlice(gpa, fty);
                    }
                    emitted += 1;
                }
            }
        }
        try out.appendSlice(gpa, " }");
        return out.toOwnedSlice(gpa);
    }

    // Parenthesized `(T)`
    if (t[0] == '(' and t[t.len - 1] == ')' and findMatchingDelimiter(t, 0, '(', ')') == t.len - 1) {
        return mapTsTypeToHome(gpa, t[1 .. t.len - 1]);
    }

    // Generic application `Array<T>`, `ReadonlyArray<T>`, `Promise<T>`, etc.
    if (std.mem.indexOfScalar(u8, t, '<')) |lt| {
        if (t[t.len - 1] == '>' and findMatchingDelimiter(t, lt, '<', '>') == t.len - 1) {
            const base = std.mem.trim(u8, t[0..lt], " \t\r\n");
            const args_raw = std.mem.trim(u8, t[lt + 1 .. t.len - 1], " \t\r\n");
            var args = try splitTopLevel(gpa, args_raw, ',');
            defer args.deinit(gpa);
            if ((std.mem.eql(u8, base, "Array") or std.mem.eql(u8, base, "ReadonlyArray")) and args.items.len == 1) {
                const elem = try mapTsTypeToHome(gpa, args.items[0]);
                defer gpa.free(elem);
                return std.fmt.allocPrint(gpa, "Vec<{s}>", .{elem});
            }
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.appendSlice(gpa, base);
            try out.append(gpa, '<');
            for (args.items, 0..) |arg, idx| {
                if (idx > 0) try out.appendSlice(gpa, ", ");
                const mapped = try mapTsTypeToHome(gpa, arg);
                defer gpa.free(mapped);
                try out.appendSlice(gpa, mapped);
            }
            try out.append(gpa, '>');
            return out.toOwnedSlice(gpa);
        }
    }

    if (std.mem.eql(u8, t, "any")) return gpa.dupe(u8, "unknown");
    if (std.mem.eql(u8, t, "undefined") or std.mem.eql(u8, t, "null")) return gpa.dupe(u8, "void");
    return gpa.dupe(u8, mapPrimitive(t));
}

pub const LoadError = error{
    InvalidDeclaration,
    OutOfMemory,
};

/// Returns true when `source` uses Home declaration/source syntax (as opposed
/// to TypeScript `declare ...` / `export function ...` syntax).
pub fn looksLikeHomeDeclarations(source: []const u8) bool {
    var i: usize = 0;
    while (i < source.len) {
        // Skip whitespace and comments
        while (i < source.len and (source[i] == ' ' or source[i] == '\t' or source[i] == '\r' or source[i] == '\n')) : (i += 1) {}
        if (i + 1 < source.len and source[i] == '/' and source[i + 1] == '/') {
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            continue;
        }
        if (i + 1 < source.len and source[i] == '/' and source[i + 1] == '*') {
            i += 2;
            while (i + 1 < source.len and !(source[i] == '*' and source[i + 1] == '/')) : (i += 1) {}
            if (i + 1 < source.len) {
                i += 2;
            } else {
                // Unterminated block comment consumes to EOF so the last byte isn't parsed as code.
                i = source.len;
            }
            continue;
        }
        if (i >= source.len) break;
        const rest = source[i..];
        if (std.mem.startsWith(u8, rest, "pub ") or
            std.mem.startsWith(u8, rest, "fn ") or
            std.mem.startsWith(u8, rest, "export fn ") or
            std.mem.startsWith(u8, rest, "export struct ") or
            std.mem.startsWith(u8, rest, "export enum ") or
            std.mem.startsWith(u8, rest, "extern fn ") or
            std.mem.startsWith(u8, rest, "struct "))
        {
            return true;
        }
        if (std.mem.startsWith(u8, rest, "declare ") or
            std.mem.startsWith(u8, rest, "export function ") or
            std.mem.startsWith(u8, rest, "export declare ") or
            std.mem.startsWith(u8, rest, "export interface ") or
            std.mem.startsWith(u8, rest, "export const ") or
            std.mem.startsWith(u8, rest, "export class ") or
            std.mem.startsWith(u8, rest, "interface ") or
            std.mem.startsWith(u8, rest, "function "))
        {
            return false;
        }
        // Advance to next line
        while (i < source.len and source[i] != '\n') : (i += 1) {}
    }
    return false;
}

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn skipWsAndComments(src: []const u8, pos: *usize) void {
    while (pos.* < src.len) {
        const c = src[pos.*];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            pos.* += 1;
            continue;
        }
        if (c == '/' and pos.* + 1 < src.len and src[pos.* + 1] == '/') {
            pos.* += 2;
            while (pos.* < src.len and src[pos.*] != '\n') : (pos.* += 1) {}
            continue;
        }
        if (c == '/' and pos.* + 1 < src.len and src[pos.* + 1] == '*') {
            pos.* += 2;
            while (pos.* + 1 < src.len and !(src[pos.*] == '*' and src[pos.* + 1] == '/')) : (pos.* += 1) {}
            if (pos.* + 1 < src.len) {
                pos.* += 2;
            } else {
                pos.* = src.len;
            }
            continue;
        }
        break;
    }
}

fn readIdent(src: []const u8, pos: *usize) []const u8 {
    skipWsAndComments(src, pos);
    const start = pos.*;
    while (pos.* < src.len and isIdentChar(src[pos.*])) : (pos.* += 1) {}
    return src[start..pos.*];
}

fn scanHomeTypeExpr(src: []const u8, pos: *usize, stop_chars: []const u8) []const u8 {
    const start = pos.*;
    var depth: usize = 0;
    var in_str: u8 = 0;
    while (pos.* < src.len) : (pos.* += 1) {
        const ch = src[pos.*];
        if (in_str != 0) {
            if (ch == '\\' and pos.* + 1 < src.len) {
                pos.* += 1;
                continue;
            }
            if (ch == in_str) in_str = 0;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            in_str = ch;
            continue;
        }
        if (ch == '/' and pos.* + 1 < src.len and src[pos.* + 1] == '/') {
            if (depth == 0 and std.mem.indexOfScalar(u8, stop_chars, '\n') != null) break;
            pos.* += 2;
            while (pos.* < src.len and src[pos.*] != '\n') : (pos.* += 1) {}
            if (pos.* >= src.len) break;
            continue;
        }
        if (ch == '/' and pos.* + 1 < src.len and src[pos.* + 1] == '*') {
            pos.* += 2;
            while (pos.* + 1 < src.len and !(src[pos.*] == '*' and src[pos.* + 1] == '/')) : (pos.* += 1) {}
            if (pos.* + 1 < src.len) {
                pos.* += 1; // loop increment consumes '/'
            } else {
                pos.* = src.len;
                break;
            }
            continue;
        }
        if (depth == 0 and std.mem.indexOfScalar(u8, stop_chars, ch) != null) {
            // Do not treat `=>` as an `=` stop character.
            if (ch == '=' and pos.* + 1 < src.len and src[pos.* + 1] == '>') {
                pos.* += 1;
                continue;
            }
            break;
        }
        if (ch == '<' or ch == '(' or ch == '[' or ch == '{') {
            depth += 1;
        } else if (ch == '>' or ch == ')' or ch == ']' or ch == '}') {
            if (ch == '>' and pos.* > start and (src[pos.* - 1] == '-' or src[pos.* - 1] == '=')) continue;
            if (depth > 0) depth -= 1;
        }
    }
    return std.mem.trim(u8, src[start..pos.*], " \t\r\n");
}

fn skipBalancedBraces(src: []const u8, pos: *usize) void {
    skipWsAndComments(src, pos);
    if (pos.* >= src.len or src[pos.*] != '{') return;
    if (findMatchingDelimiter(src, pos.*, '{', '}')) |close| {
        pos.* = close + 1;
    } else {
        pos.* = src.len;
    }
}

/// `.d.hm` / `.home` declaration loader and Home → TypeScript `.d.ts` bridge.
///
/// Loads bundled `.d.hm` stdlib surfaces (`loadLib`), validates declaration-only
/// `.d.hm` files (rejecting executable statements and function bodies), and
/// translates Home exported declarations (`.home`, `.hm`, `.d.hm`, `.d.home`)
/// into TypeScript `.d.ts` declaration surfaces for cross-frontend type checking.
pub const Loader = struct {
    gpa: std.mem.Allocator,
    /// Resolved-path → loaded-content cache. The loader interns paths
    /// so repeated lookups are cheap.
    cache: std.StringHashMapUnmanaged([]const u8),

    pub fn init(gpa: std.mem.Allocator) Loader {
        return .{ .gpa = gpa, .cache = .empty };
    }

    pub fn deinit(self: *Loader) void {
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.cache.deinit(self.gpa);
    }

    /// Load a bundled `.d.hm` stdlib surface from the built-in catalog and cache it.
    pub fn loadLib(self: *Loader, lib: Lib) ![]const u8 {
        const key_name = lib.fileName();
        if (self.cache.get(key_name)) |cached| return cached;

        const key_copy = try self.gpa.dupe(u8, key_name);
        errdefer self.gpa.free(key_copy);
        const val_copy = try self.gpa.dupe(u8, builtinLibSource(lib));
        errdefer self.gpa.free(val_copy);

        try self.cache.put(self.gpa, key_copy, val_copy);
        return val_copy;
    }

    /// Translate a Home `.home`/`.hm`/`.d.hm`/`.d.home` file into TypeScript `.d.ts`
    /// declarations and cache the result by `path`.
    /// When `declaration_only` is true (or `path` ends with `.d.hm`/`.d.home`),
    /// executable statements and function bodies are rejected with
    /// `error.InvalidDeclaration`.
    pub fn loadAsDts(self: *Loader, path: []const u8, source: []const u8, declaration_only: bool) LoadError![]const u8 {
        if (self.cache.get(path)) |cached| return cached;

        const is_decl = declaration_only or
            std.mem.endsWith(u8, path, ".d.hm") or
            std.mem.endsWith(u8, path, ".d.home");
        const dts = try translateHomeToDts(self.gpa, source, is_decl);
        errdefer self.gpa.free(dts);

        const key_copy = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(key_copy);
        try self.cache.put(self.gpa, key_copy, dts);
        return dts;
    }
};

/// Translate Home `.home`/`.hm`/`.d.hm`/`.d.home` declarations into TypeScript
/// `.d.ts` declarations using `mapHomeTypeToTs`. Caller owns the returned slice.
pub fn translateHomeToDts(gpa: std.mem.Allocator, source: []const u8, declaration_only: bool) LoadError![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);

    var pos: usize = 0;
    while (true) {
        skipWsAndComments(source, &pos);
        if (pos >= source.len) break;

        if (source[pos] == ';') {
            pos += 1;
            continue;
        }

        // Skip attributes like `@extern` or `#[...]`
        if (source[pos] == '@' or (source[pos] == '#' and pos + 1 < source.len and source[pos + 1] == '[')) {
            while (pos < source.len and source[pos] != '\n') : (pos += 1) {}
            continue;
        }

        var is_exported = false;
        var is_extern = false;

        // Consume visibility / qualifier prefix tokens (`pub`, `export`, `extern`, `async`, `unsafe`)
        var kw = readIdent(source, &pos);
        while (std.mem.eql(u8, kw, "pub") or
            std.mem.eql(u8, kw, "export") or
            std.mem.eql(u8, kw, "extern") or
            std.mem.eql(u8, kw, "async") or
            std.mem.eql(u8, kw, "unsafe"))
        {
            if (std.mem.eql(u8, kw, "pub") or std.mem.eql(u8, kw, "export")) is_exported = true;
            if (std.mem.eql(u8, kw, "extern")) {
                is_extern = true;
                is_exported = true;
            }
            kw = readIdent(source, &pos);
        }

        if (kw.len == 0) {
            if (declaration_only) return error.InvalidDeclaration;
            pos += 1;
            continue;
        }

        if (std.mem.eql(u8, kw, "fn")) {
            const name = readIdent(source, &pos);
            if (name.len == 0) return error.InvalidDeclaration;

            skipWsAndComments(source, &pos);
            // Optional generic parameter list `<T, U>`
            var generics: []const u8 = "";
            if (pos < source.len and source[pos] == '<') {
                if (findMatchingDelimiter(source, pos, '<', '>')) |gt| {
                    generics = source[pos .. gt + 1];
                    pos = gt + 1;
                }
            }

            skipWsAndComments(source, &pos);
            if (pos >= source.len or source[pos] != '(') return error.InvalidDeclaration;
            const close_paren = findMatchingDelimiter(source, pos, '(', ')') orelse return error.InvalidDeclaration;
            const params_raw = std.mem.trim(u8, source[pos + 1 .. close_paren], " \t\r\n");
            pos = close_paren + 1;

            skipWsAndComments(source, &pos);
            var ret_raw: []const u8 = "void";
            if ((pos + 1 < source.len and source[pos] == '-' and source[pos + 1] == '>') or
                (pos < source.len and source[pos] == ':'))
            {
                pos += if (source[pos] == '-') @as(usize, 2) else @as(usize, 1);
                skipWsAndComments(source, &pos);
                const ret_start = pos;
                var ret_depth: usize = 0;
                while (pos < source.len) {
                    const ch = source[pos];
                    if (ch == '<' or ch == '(' or ch == '[') {
                        ret_depth += 1;
                        pos += 1;
                        continue;
                    }
                    if (ch == '>' or ch == ')' or ch == ']') {
                        if (ch == '>' and pos > 0 and (source[pos - 1] == '-' or source[pos - 1] == '=')) {
                            pos += 1;
                            continue;
                        }
                        if (ret_depth > 0) ret_depth -= 1;
                        pos += 1;
                        continue;
                    }
                    if (ch == '{' and ret_depth == 0) {
                        // Distinguish an inline object return type `{ k: T }` (which in `.d.hm`
                        // is followed by `|`, `&`, or `;`) from a function body `{ ... }`.
                        if (findMatchingDelimiter(source, pos, '{', '}')) |close_b| {
                            var after = close_b + 1;
                            skipWsAndComments(source, &after);
                            if (after < source.len and (source[after] == '|' or source[after] == '&' or source[after] == ';')) {
                                pos = close_b + 1;
                                continue;
                            }
                        }
                        break;
                    }
                    if ((ch == ';' or ch == '\n') and ret_depth == 0) break;
                    pos += 1;
                }
                ret_raw = std.mem.trim(u8, source[ret_start..pos], " \t\r\n");
            }

            skipWsAndComments(source, &pos);
            if (pos < source.len and source[pos] == '{') {
                if (declaration_only) return error.InvalidDeclaration;
                skipBalancedBraces(source, &pos);
            } else if (pos < source.len and source[pos] == ';') {
                pos += 1;
            }

            if (is_exported or declaration_only) {
                try out.appendSlice(gpa, "export declare function ");
                try out.appendSlice(gpa, name);
                try out.appendSlice(gpa, generics);
                try out.append(gpa, '(');
                if (params_raw.len > 0) {
                    var params = try splitTopLevel(gpa, params_raw, ',');
                    defer params.deinit(gpa);
                    var emitted_params: usize = 0;
                    for (params.items) |p| {
                        const trimmed = std.mem.trim(u8, p, " \t\r\n");
                        if (trimmed.len == 0) continue;
                        if (emitted_params > 0) try out.appendSlice(gpa, ", ");
                        if (findTopLevelArrow(trimmed, ":")) |colon| {
                            var pname = std.mem.trim(u8, trimmed[0..colon], " \t\r\n");
                            if (std.mem.startsWith(u8, pname, "mut ")) pname = std.mem.trim(u8, pname[4..], " \t\r\n");
                            var pty_raw = std.mem.trim(u8, trimmed[colon + 1 ..], " \t\r\n");
                            // Strip default value `= ...`
                            if (findTopLevelArrow(pty_raw, "=")) |eq| {
                                pty_raw = std.mem.trim(u8, pty_raw[0..eq], " \t\r\n");
                            }
                            const pty_ts = mapHomeTypeToTs(gpa, pty_raw) catch return error.OutOfMemory;
                            defer gpa.free(pty_ts);
                            try out.appendSlice(gpa, pname);
                            try out.appendSlice(gpa, ": ");
                            try out.appendSlice(gpa, pty_ts);
                        } else {
                            try out.appendSlice(gpa, trimmed);
                            try out.appendSlice(gpa, ": unknown");
                        }
                        emitted_params += 1;
                    }
                }
                const ret_ts = mapHomeTypeToTs(gpa, ret_raw) catch return error.OutOfMemory;
                defer gpa.free(ret_ts);
                try out.appendSlice(gpa, "): ");
                try out.appendSlice(gpa, ret_ts);
                try out.appendSlice(gpa, ";\n");
            }
            continue;
        }

        if (std.mem.eql(u8, kw, "struct")) {
            const name = readIdent(source, &pos);
            if (name.len == 0) return error.InvalidDeclaration;
            skipWsAndComments(source, &pos);
            var generics: []const u8 = "";
            if (pos < source.len and source[pos] == '<') {
                if (findMatchingDelimiter(source, pos, '<', '>')) |gt| {
                    generics = source[pos .. gt + 1];
                    pos = gt + 1;
                }
            }
            skipWsAndComments(source, &pos);
            if (pos >= source.len or source[pos] != '{') return error.InvalidDeclaration;
            const close_brace = findMatchingDelimiter(source, pos, '{', '}') orelse return error.InvalidDeclaration;
            const body = std.mem.trim(u8, source[pos + 1 .. close_brace], " \t\r\n");
            pos = close_brace + 1;

            if (is_exported or declaration_only) {
                try out.appendSlice(gpa, "export interface ");
                try out.appendSlice(gpa, name);
                try out.appendSlice(gpa, generics);
                try out.appendSlice(gpa, " {\n");
                var fpos: usize = 0;
                while (fpos < body.len) {
                    skipWsAndComments(body, &fpos);
                    if (fpos >= body.len) break;
                    if (body[fpos] == ',' or body[fpos] == ';') {
                        fpos += 1;
                        continue;
                    }
                    // Skip methods inside struct blocks (`fn ... { ... }`)
                    const fstart = fpos;
                    const first_tok = readIdent(body, &fpos);
                    if (std.mem.eql(u8, first_tok, "pub") or std.mem.eql(u8, first_tok, "fn")) {
                        const next_tok = if (std.mem.eql(u8, first_tok, "pub")) readIdent(body, &fpos) else first_tok;
                        if (std.mem.eql(u8, next_tok, "fn")) {
                            while (fpos < body.len and body[fpos] != '{' and body[fpos] != ';' and body[fpos] != '\n') : (fpos += 1) {}
                            if (fpos < body.len and body[fpos] == '{') {
                                if (declaration_only) return error.InvalidDeclaration;
                                skipBalancedBraces(body, &fpos);
                            } else if (fpos < body.len and body[fpos] == ';') {
                                fpos += 1;
                            }
                            continue;
                        }
                    }
                    // Field `name: Type`
                    fpos = fstart;
                    const entry = scanHomeTypeExpr(body, &fpos, ",;\n");
                    if (findTopLevelArrow(entry, ":")) |colon| {
                        var fname = std.mem.trim(u8, entry[0..colon], " \t\r\n");
                        if (std.mem.startsWith(u8, fname, "pub ")) fname = std.mem.trim(u8, fname[4..], " \t\r\n");
                        const fty = mapHomeTypeToTs(gpa, entry[colon + 1 ..]) catch return error.OutOfMemory;
                        defer gpa.free(fty);
                        try out.appendSlice(gpa, "  ");
                        try out.appendSlice(gpa, fname);
                        try out.appendSlice(gpa, ": ");
                        try out.appendSlice(gpa, fty);
                        try out.appendSlice(gpa, ";\n");
                    }
                }
                try out.appendSlice(gpa, "}\n");
            }
            continue;
        }

        if (std.mem.eql(u8, kw, "enum")) {
            const name = readIdent(source, &pos);
            if (name.len == 0) return error.InvalidDeclaration;
            skipWsAndComments(source, &pos);
            if (pos >= source.len or source[pos] != '{') return error.InvalidDeclaration;
            const close_brace = findMatchingDelimiter(source, pos, '{', '}') orelse return error.InvalidDeclaration;
            const body = std.mem.trim(u8, source[pos + 1 .. close_brace], " \t\r\n");
            pos = close_brace + 1;

            if (is_exported or declaration_only) {
                try out.appendSlice(gpa, "export type ");
                try out.appendSlice(gpa, name);
                try out.appendSlice(gpa, " = ");
                var variants = try splitTopLevel(gpa, body, ',');
                defer variants.deinit(gpa);
                var emitted_v: usize = 0;
                for (variants.items) |v_raw| {
                    const v = std.mem.trim(u8, v_raw, " \t\r\n");
                    if (v.len == 0) continue;
                    if (emitted_v > 0) try out.appendSlice(gpa, " | ");
                    if (std.mem.indexOfScalar(u8, v, '(')) |open| {
                        const close = findMatchingDelimiter(v, open, '(', ')') orelse v.len;
                        const vname = std.mem.trim(u8, v[0..open], " \t\r\n");
                        const payload_ts = mapHomeTypeToTs(gpa, v[open + 1 .. close]) catch return error.OutOfMemory;
                        defer gpa.free(payload_ts);
                        try out.appendSlice(gpa, "{ tag: \"");
                        try out.appendSlice(gpa, vname);
                        try out.appendSlice(gpa, "\"; value: ");
                        try out.appendSlice(gpa, payload_ts);
                        try out.appendSlice(gpa, " }");
                    } else {
                        try out.append(gpa, '"');
                        try out.appendSlice(gpa, v);
                        try out.append(gpa, '"');
                    }
                    emitted_v += 1;
                }
                if (emitted_v == 0) try out.appendSlice(gpa, "never");
                try out.appendSlice(gpa, ";\n");
            }
            continue;
        }

        if (std.mem.eql(u8, kw, "type")) {
            const name = readIdent(source, &pos);
            if (name.len == 0) return error.InvalidDeclaration;
            skipWsAndComments(source, &pos);
            if (pos >= source.len or source[pos] != '=') return error.InvalidDeclaration;
            pos += 1;
            const rhs_raw = scanHomeTypeExpr(source, &pos, ";\n");
            if (rhs_raw.len == 0) return error.InvalidDeclaration;
            if (pos < source.len and source[pos] == ';') pos += 1;

            if (is_exported or declaration_only) {
                const rhs_ts = mapHomeTypeToTs(gpa, rhs_raw) catch return error.OutOfMemory;
                defer gpa.free(rhs_ts);
                try out.appendSlice(gpa, "export type ");
                try out.appendSlice(gpa, name);
                try out.appendSlice(gpa, " = ");
                try out.appendSlice(gpa, rhs_ts);
                try out.appendSlice(gpa, ";\n");
            }
            continue;
        }

        if (std.mem.eql(u8, kw, "const") or std.mem.eql(u8, kw, "let")) {
            if (declaration_only and std.mem.eql(u8, kw, "let")) return error.InvalidDeclaration;
            const name = readIdent(source, &pos);
            if (name.len == 0) return error.InvalidDeclaration;
            skipWsAndComments(source, &pos);
            var ty_raw: []const u8 = "unknown";
            if (pos < source.len and source[pos] == ':') {
                pos += 1;
                ty_raw = scanHomeTypeExpr(source, &pos, "=;\n");
                if (ty_raw.len == 0) return error.InvalidDeclaration;
            } else if (declaration_only) {
                return error.InvalidDeclaration;
            }
            if (pos < source.len and source[pos] == '=') {
                if (declaration_only) return error.InvalidDeclaration;
                pos += 1;
                _ = scanHomeTypeExpr(source, &pos, ";\n");
            }
            if (pos < source.len and source[pos] == ';') pos += 1;

            if (is_exported or declaration_only) {
                const ty_ts = mapHomeTypeToTs(gpa, ty_raw) catch return error.OutOfMemory;
                defer gpa.free(ty_ts);
                try out.appendSlice(gpa, "export declare const ");
                try out.appendSlice(gpa, name);
                try out.appendSlice(gpa, ": ");
                try out.appendSlice(gpa, ty_ts);
                try out.appendSlice(gpa, ";\n");
            }
            continue;
        }

        if (std.mem.eql(u8, kw, "trait")) {
            const name = readIdent(source, &pos);
            if (name.len == 0) return error.InvalidDeclaration;
            skipWsAndComments(source, &pos);
            if (pos >= source.len or source[pos] != '{') return error.InvalidDeclaration;
            const close_brace = findMatchingDelimiter(source, pos, '{', '}') orelse return error.InvalidDeclaration;
            const body = source[pos + 1 .. close_brace];
            pos = close_brace + 1;

            if (is_exported or declaration_only) {
                try out.appendSlice(gpa, "export interface ");
                try out.appendSlice(gpa, name);
                try out.appendSlice(gpa, " {\n");
                var mpos: usize = 0;
                while (mpos < body.len) {
                    skipWsAndComments(body, &mpos);
                    if (mpos >= body.len) break;
                    const mkw = readIdent(body, &mpos);
                    if (!std.mem.eql(u8, mkw, "fn")) {
                        while (mpos < body.len and body[mpos] != '\n') : (mpos += 1) {}
                        continue;
                    }
                    const mname = readIdent(body, &mpos);
                    skipWsAndComments(body, &mpos);
                    if (mpos >= body.len or body[mpos] != '(') break;
                    const mclose = findMatchingDelimiter(body, mpos, '(', ')') orelse break;
                    const mparams = std.mem.trim(u8, body[mpos + 1 .. mclose], " \t\r\n");
                    mpos = mclose + 1;
                    skipWsAndComments(body, &mpos);
                    var mret: []const u8 = "void";
                    if (mpos + 1 < body.len and body[mpos] == '-' and body[mpos + 1] == '>') {
                        mpos += 2;
                        mret = scanHomeTypeExpr(body, &mpos, ";{\n");
                    } else if (mpos < body.len and body[mpos] == ':') {
                        mpos += 1;
                        mret = scanHomeTypeExpr(body, &mpos, ";{\n");
                    }
                    skipWsAndComments(body, &mpos);
                    if (mpos < body.len and body[mpos] == ';') {
                        mpos += 1;
                    } else if (mpos < body.len and body[mpos] == '{') {
                        if (declaration_only) return error.InvalidDeclaration;
                        skipBalancedBraces(body, &mpos);
                    }

                    const mret_ts = mapHomeTypeToTs(gpa, mret) catch return error.OutOfMemory;
                    defer gpa.free(mret_ts);
                    try out.appendSlice(gpa, "  ");
                    try out.appendSlice(gpa, mname);
                    try out.append(gpa, '(');
                    if (mparams.len > 0) {
                        var plist = try splitTopLevel(gpa, mparams, ',');
                        defer plist.deinit(gpa);
                        var pi: usize = 0;
                        for (plist.items) |p| {
                            const pt = std.mem.trim(u8, p, " \t\r\n");
                            if (pt.len == 0 or std.mem.eql(u8, pt, "self") or std.mem.eql(u8, pt, "&self") or std.mem.eql(u8, pt, "&mut self")) continue;
                            if (pi > 0) try out.appendSlice(gpa, ", ");
                            if (findTopLevelArrow(pt, ":")) |colon| {
                                const pname = std.mem.trim(u8, pt[0..colon], " \t\r\n");
                                const pty_ts = mapHomeTypeToTs(gpa, pt[colon + 1 ..]) catch return error.OutOfMemory;
                                defer gpa.free(pty_ts);
                                try out.appendSlice(gpa, pname);
                                try out.appendSlice(gpa, ": ");
                                try out.appendSlice(gpa, pty_ts);
                            } else {
                                try out.appendSlice(gpa, pt);
                                try out.appendSlice(gpa, ": unknown");
                            }
                            pi += 1;
                        }
                    }
                    try out.appendSlice(gpa, "): ");
                    try out.appendSlice(gpa, mret_ts);
                    try out.appendSlice(gpa, ";\n");
                }
                try out.appendSlice(gpa, "}\n");
            }
            continue;
        }

        if (std.mem.eql(u8, kw, "declare")) {
            const sub = readIdent(source, &pos);
            if (!std.mem.eql(u8, sub, "module")) return error.InvalidDeclaration;
            skipWsAndComments(source, &pos);
            if (pos >= source.len or source[pos] != '"') return error.InvalidDeclaration;
            pos += 1;
            const name_start = pos;
            while (pos < source.len and source[pos] != '"') : (pos += 1) {}
            const mod_name = source[name_start..pos];
            if (pos < source.len) pos += 1;
            skipWsAndComments(source, &pos);
            if (pos >= source.len or source[pos] != '{') return error.InvalidDeclaration;
            const close_brace = findMatchingDelimiter(source, pos, '{', '}') orelse return error.InvalidDeclaration;
            const inner = source[pos + 1 .. close_brace];
            pos = close_brace + 1;

            const inner_dts = try translateHomeToDts(gpa, inner, declaration_only);
            defer gpa.free(inner_dts);
            try out.appendSlice(gpa, "declare module \"");
            try out.appendSlice(gpa, mod_name);
            try out.appendSlice(gpa, "\" {\n");
            try out.appendSlice(gpa, inner_dts);
            try out.appendSlice(gpa, "}\n");
            continue;
        }

        // Non-declaration statements (e.g. `import`, `impl`, `if`, `while`, `return`, expressions)
        if (declaration_only) {
            return error.InvalidDeclaration;
        }
        // Skip statement/block in `.home` implementation files
        while (pos < source.len and source[pos] != '\n' and source[pos] != '{' and source[pos] != ';') : (pos += 1) {}
        if (pos < source.len and source[pos] == '{') {
            skipBalancedBraces(source, &pos);
        } else if (pos < source.len) {
            pos += 1;
        }
    }

    return out.toOwnedSlice(gpa);
}

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "Lib: round-trip name ↔ enum" {
    try T.expectEqual(@as(?Lib, .core), Lib.fromName("core"));
    try T.expectEqual(@as(?Lib, .io), Lib.fromName("io"));
    try T.expectEqual(@as(?Lib, null), Lib.fromName("nonexistent"));
}

test "Lib: filename matches the canonical pattern" {
    try T.expectEqualStrings("lib.core.d.hm", Lib.core.fileName());
    try T.expectEqualStrings("lib.io.d.hm", Lib.io.fileName());
    try T.expectEqualStrings("lib.collections.d.hm", Lib.collections.fileName());
}

test "libsForTarget: returns the full catalog for any target" {
    const native = libsForTarget(.native_x64);
    const wasm = libsForTarget(.wasm);
    try T.expectEqual(@as(usize, 6), native.len);
    try T.expectEqual(@as(usize, 6), wasm.len);
    // Verify the order is stable.
    try T.expectEqual(Lib.core, native[0]);
    try T.expectEqual(Lib.ffi, native[5]);
}

test "Loader: loadLib returns cached builtin .d.hm declarations" {
    var l = Loader.init(T.allocator);
    defer l.deinit();

    for (libsForTarget(.native_arm64)) |lib| {
        const first = try l.loadLib(lib);
        try T.expect(first.len > 0);
        try T.expect(std.mem.startsWith(u8, first, HEADER));
        // Cached lookup returns identical slice pointer.
        const second = try l.loadLib(lib);
        try T.expectEqual(first.ptr, second.ptr);
        // Builtin .d.hm translates cleanly in declaration-only mode.
        const dts = try translateHomeToDts(T.allocator, first, true);
        defer T.allocator.free(dts);
        try T.expect(dts.len > 0);
    }
}

test "Loader: loadAsDts translates .home and .d.hm and rejects executable .d.hm statements" {
    var l = Loader.init(T.allocator);
    defer l.deinit();

    const home_src =
        \\pub struct Point { x: f64, y: f64 }
        \\pub enum Color { Red, Green, Custom(str) }
        \\pub type Score = i32
        \\pub const VERSION: str = "1.0"
        \\pub fn add(a: i32, b: i32): i32 {
        \\    return a + b
        \\}
        \\fn private_helper(x: i32): i32 {
        \\    return x * 2
        \\}
        \\export fn find_user(id: i64): Option<str> {
        \\    return null
        \\}
    ;
    const dts = try l.loadAsDts("/proj/math.home", home_src, false);
    try T.expect(std.mem.indexOf(u8, dts, "export interface Point {") != null);
    try T.expect(std.mem.indexOf(u8, dts, "x: number;") != null);
    try T.expect(std.mem.indexOf(u8, dts, "export type Color = \"Red\" | \"Green\" | { tag: \"Custom\"; value: string };") != null);
    try T.expect(std.mem.indexOf(u8, dts, "export type Score = number;") != null);
    try T.expect(std.mem.indexOf(u8, dts, "export declare const VERSION: string;") != null);
    try T.expect(std.mem.indexOf(u8, dts, "export declare function add(a: number, b: number): number;") != null);
    try T.expect(std.mem.indexOf(u8, dts, "export declare function find_user(id: bigint): string | undefined;") != null);
    // Private helper must not be exported.
    try T.expect(std.mem.indexOf(u8, dts, "private_helper") == null);

    // Declaration-only `.d.hm` rejects function bodies and `let` statements.
    try T.expectError(
        error.InvalidDeclaration,
        l.loadAsDts("/proj/bad1.d.hm", "pub fn f(x: i32) -> i32 { return x }", true),
    );
    try T.expectError(
        error.InvalidDeclaration,
        l.loadAsDts("/proj/bad2.d.hm", "let x: i32 = 1", true),
    );
}

test "bidirectional type mapping: Home -> TS -> Home round-trips" {
    const cases = [_]struct { home: []const u8, ts: []const u8 }{
        .{ .home = "f64", .ts = "number" },
        .{ .home = "str", .ts = "string" },
        .{ .home = "bool", .ts = "boolean" },
        .{ .home = "i64", .ts = "bigint" },
        .{ .home = "void", .ts = "void" },
        .{ .home = "Option<str>", .ts = "string | undefined" },
        .{ .home = "Result<f64, str>", .ts = "{ ok: true; value: number } | { ok: false; error: string }" },
        .{ .home = "Vec<f64>", .ts = "number[]" },
        .{ .home = "(f64, str)", .ts = "[number, string]" },
        .{ .home = "{ x: f64, y: str }", .ts = "{ x: number; y: string }" },
        .{ .home = "fn(a: f64, b: str) -> bool", .ts = "(a: number, b: string) => boolean" },
        .{ .home = "Map<str, Vec<Option<f64>>>", .ts = "Map<string, (number | undefined)[]>" },
    };

    for (cases) |c| {
        const as_ts = try mapHomeTypeToTs(T.allocator, c.home);
        defer T.allocator.free(as_ts);
        try T.expectEqualStrings(c.ts, as_ts);

        const back_home = try mapTsTypeToHome(T.allocator, as_ts);
        defer T.allocator.free(back_home);
        try T.expectEqualStrings(c.home, back_home);
    }
}

test "Emitter: fn signature framing" {
    var em = Emitter.init(T.allocator);
    defer em.deinit();
    try em.writeFnSignature(
        "add",
        &.{
            .{ .name = "a", .ty = "int" },
            .{ .name = "b", .ty = "int" },
        },
        "int",
    );
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, HEADER) != null);
    try T.expect(std.mem.indexOf(u8, out, "pub fn add(a: int, b: int) -> int;") != null);
}

test "Emitter: struct + type alias + const decl" {
    var em = Emitter.init(T.allocator);
    defer em.deinit();
    try em.writeStruct(
        "Point",
        &.{
            .{ .name = "x", .ty = "int" },
            .{ .name = "y", .ty = "int" },
        },
    );
    try em.writeTypeAlias("Pair", "(int, int)");
    try em.writeConstDecl("PI", "f64");
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub struct Point { x: int, y: int }") != null);
    try T.expect(std.mem.indexOf(u8, out, "pub type Pair = (int, int);") != null);
    try T.expect(std.mem.indexOf(u8, out, "pub const PI: f64;") != null);
}

test "Emitter: extern fn omits `pub`" {
    var em = Emitter.init(T.allocator);
    defer em.deinit();
    try em.writeExternFn(
        "malloc",
        &.{.{ .name = "size", .ty = "usize" }},
        "*u8",
    );
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "extern fn malloc(size: usize) -> *u8;") != null);
    // Must not be prefixed with `pub`.
    try T.expect(std.mem.indexOf(u8, out, "pub extern") == null);
}

test "Emitter: header written exactly once across multiple decls" {
    var em = Emitter.init(T.allocator);
    defer em.deinit();
    try em.writeFnSignature("a", &.{}, "void");
    try em.writeFnSignature("b", &.{}, "void");
    try em.writeStruct("S", &.{});
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    // Header appears once.
    const first = std.mem.indexOf(u8, out, HEADER) orelse return error.HeaderMissing;
    const second = std.mem.indexOfPos(u8, out, first + 1, HEADER);
    try T.expect(second == null);
    // Empty struct compacts to `{}`.
    try T.expect(std.mem.indexOf(u8, out, "pub struct S {}") != null);
}

test "Emitter: header suppression via options" {
    var em = Emitter.initWith(T.allocator, .{ .write_header = false });
    defer em.deinit();
    try em.writeTypeAlias("X", "int");
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, HEADER) == null);
    try T.expect(std.mem.startsWith(u8, out, "pub type X = int;"));
}

test "Emitter: enum with unit + payload variants" {
    var em = Emitter.init(T.allocator);
    defer em.deinit();
    try em.writeEnum("Maybe", &.{
        .{ .name = "None" },
        .{ .name = "Some", .payload_ty = "int" },
    });
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub enum Maybe { None, Some(int) }") != null);
}

test "Emitter: empty enum compacts to `{}`" {
    var em = Emitter.init(T.allocator);
    defer em.deinit();
    try em.writeEnum("Empty", &.{});
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub enum Empty {}") != null);
}

test "Emitter: trait renders method signatures" {
    var em = Emitter.init(T.allocator);
    defer em.deinit();
    try em.writeTrait("Reader", &.{
        .{
            .name = "read",
            .params = &.{.{ .name = "buf", .ty = "[]u8" }},
            .return_ty = "usize",
        },
        .{
            .name = "close",
            .params = &.{},
            .return_ty = "void",
        },
    });
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub trait Reader {") != null);
    try T.expect(std.mem.indexOf(u8, out, "    fn read(buf: []u8) -> usize;") != null);
    try T.expect(std.mem.indexOf(u8, out, "    fn close() -> void;") != null);
}

test "Emitter: empty trait compacts to `{}`" {
    var em = Emitter.init(T.allocator);
    defer em.deinit();
    try em.writeTrait("Marker", &.{});
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub trait Marker {}") != null);
}

test "Emitter: declare module wraps inner decls" {
    var em = Emitter.init(T.allocator);
    defer em.deinit();
    try em.openDeclareModule("foo");
    try em.writeFnSignature("init", &.{}, "void");
    try em.closeDeclareModule();
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare module \"foo\" {") != null);
    try T.expect(std.mem.indexOf(u8, out, "pub fn init() -> void;") != null);
    // Closing brace appears after the inner decl.
    const open_idx = std.mem.indexOf(u8, out, "declare module").?;
    const close_idx = std.mem.lastIndexOf(u8, out, "}").?;
    try T.expect(open_idx < close_idx);
}

test "renderDeclarationMap: minimal V3 framing parses as JSON" {
    const out = try renderDeclarationMap(T.allocator, "src/mod.home", .{ .file = "mod.d.hm" });
    defer T.allocator.free(out);

    // Required V3 fields are present.
    try T.expect(std.mem.indexOf(u8, out, "\"version\":3") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"sources\":[\"src/mod.home\"]") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"mappings\":\"\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "\"file\":\"mod.d.hm\"") != null);

    // Output round-trips through std.json without diagnostics.
    var parsed = try std.json.parseFromSlice(std.json.Value, T.allocator, out, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try T.expectEqual(@as(i64, 3), root.get("version").?.integer);
    const sources = root.get("sources").?.array;
    try T.expectEqual(@as(usize, 1), sources.items.len);
    try T.expectEqualStrings("src/mod.home", sources.items[0].string);
    try T.expectEqualStrings("", root.get("mappings").?.string);
}

test "renderDeclarationMap: omits `file` when null" {
    const out = try renderDeclarationMap(T.allocator, "x.home", .{});
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\"file\"") == null);
    try T.expect(std.mem.indexOf(u8, out, "\"sources\":[\"x.home\"]") != null);
}

test "DeclKind: enum is exhaustive" {
    // Compile-time check that all 8 declared variants are reachable
    // from the `DeclKind` enum.
    const all: [8]DeclKind = .{
        .fn_signature,
        .struct_decl,
        .enum_decl,
        .trait_decl,
        .type_alias,
        .const_decl,
        .extern_fn,
        .declare_module,
    };
    try T.expectEqual(@as(usize, 8), all.len);
}

// =============================================================================
// HirEmitter tests — parse TypeScript surface syntax (which targets the
// shared HIR substrate), then re-print as Home `.d.hm`. This exercises
// the same code path the eventual Home parser will take once it lowers
// to HIR; today's coverage pins the type-printer output for the common
// declaration shapes.
// =============================================================================

const ts_lexer = @import("ts_lexer");
const ts_parser = @import("ts_parser");

const HirTestSetup = struct {
    sint: string_interner.Interner,
    hir: Hir,
    scanner: ts_lexer.Scanner,
    tokens: std.ArrayList(ts_lexer.Token),
    parser: ts_parser.Parser,
    root: NodeId,
};

fn newHirSetup(source: []const u8) !*HirTestSetup {
    const s = try T.allocator.create(HirTestSetup);
    errdefer T.allocator.destroy(s);
    s.sint = try string_interner.Interner.init(T.allocator);
    errdefer s.sint.deinit();
    s.hir = try Hir.init(T.allocator);
    errdefer s.hir.deinit();
    s.scanner = ts_lexer.Scanner.init(T.allocator, source);
    errdefer s.scanner.deinit(T.allocator);
    s.tokens = try s.scanner.tokenize(T.allocator);
    errdefer s.tokens.deinit(T.allocator);
    s.parser = ts_parser.Parser.init(T.allocator, &s.hir, &s.sint, source, s.tokens.items);
    errdefer s.parser.deinit();
    s.root = try s.parser.parseSourceFile();
    return s;
}

fn destroyHirSetup(s: *HirTestSetup) void {
    s.parser.deinit();
    s.tokens.deinit(T.allocator);
    s.scanner.deinit(T.allocator);
    s.hir.deinit();
    s.sint.deinit();
    T.allocator.destroy(s);
}

fn emitHmTest(source: []const u8) ![]u8 {
    const s = try newHirSetup(source);
    defer destroyHirSetup(s);
    var em = HirEmitter.init(T.allocator, &s.hir, &s.sint, .{ .write_header = false });
    defer em.deinit();
    try em.emitSourceFile(s.root);
    return T.allocator.dupe(u8, em.out.items);
}

test "HirEmitter: fn body is stripped and signature kept" {
    const out = try emitHmTest("function add(a: number, b: number): number { return a + b; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub fn add(a: f64, b: f64) -> f64;") != null);
    // Body must not leak.
    try T.expect(std.mem.indexOf(u8, out, "return") == null);
    try T.expect(std.mem.indexOf(u8, out, "{") == null);
}

test "HirEmitter: struct (TS class) re-printed with field types" {
    const out = try emitHmTest("class Point { x: number = 0; y: number = 0; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub struct Point { x: f64, y: f64 }") != null);
    // Initializer must not leak.
    try T.expect(std.mem.indexOf(u8, out, "= 0") == null);
}

test "HirEmitter: trait (TS interface) re-prints method signatures" {
    const out = try emitHmTest("interface Reader { read: number; close: void; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub trait Reader {") != null);
    try T.expect(std.mem.indexOf(u8, out, "fn read() -> f64;") != null);
    try T.expect(std.mem.indexOf(u8, out, "fn close() -> void;") != null);
}

test "HirEmitter: type alias and primitive remap" {
    const out = try emitHmTest("type Id = string;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub type Id = str;") != null);
}

test "HirEmitter: type alias union" {
    const out = try emitHmTest("type Mix = string | number | boolean;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub type Mix = str | f64 | bool;") != null);
}

test "HirEmitter: tuple type round-trips as Home tuple" {
    const out = try emitHmTest("type Pair = [number, string];");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub type Pair = (f64, str);") != null);
}

test "HirEmitter: array type maps to Vec<T>" {
    const out = try emitHmTest("type Names = string[];");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub type Names = Vec<str>;") != null);
}

test "HirEmitter: generic ref preserves type arguments" {
    const out = try emitHmTest("type Maybe = Option<string>;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub type Maybe = Option<str>;") != null);
}

test "HirEmitter: const decl drops initializer, keeps annotation" {
    const out = try emitHmTest("const PI: number = 3.14;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub const PI: f64;") != null);
    try T.expect(std.mem.indexOf(u8, out, "= 3.14") == null);
}

test "HirEmitter: enum variants" {
    const out = try emitHmTest("enum Color { Red, Green, Blue }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub enum Color { Red, Green, Blue }") != null);
}

test "HirEmitter: function type prints as Home fn(...)→T" {
    const out = try emitHmTest("type Cb = (x: number) => string;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub type Cb = fn(x: f64) -> str;") != null);
}

test "HirEmitter: header is emitted once when enabled" {
    const s = try newHirSetup("type X = number;");
    defer destroyHirSetup(s);
    var em = HirEmitter.init(T.allocator, &s.hir, &s.sint, .{});
    defer em.deinit();
    try em.emitSourceFile(s.root);
    const out = try em.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.startsWith(u8, out, HEADER));
    try T.expect(std.mem.indexOf(u8, out, "pub type X = f64;") != null);
    // Header appears exactly once.
    const first = std.mem.indexOf(u8, out, HEADER).?;
    const second = std.mem.indexOfPos(u8, out, first + 1, HEADER);
    try T.expect(second == null);
}

test "HirEmitter: export declaration unwraps to pub form" {
    const out = try emitHmTest("export function id(x: number): number { return x; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub fn id(x: f64) -> f64;") != null);
}

test "HirEmitter: void return when annotation omitted" {
    const out = try emitHmTest("function noop() {}");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub fn noop() -> void;") != null);
}

test "HirEmitter: empty trait compacts to {}" {
    const out = try emitHmTest("interface Marker {}");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub trait Marker {}") != null);
}

test "HirEmitter: empty struct compacts to {}" {
    const out = try emitHmTest("class Empty {}");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "pub struct Empty {}") != null);
}

test "mapPrimitive: known mappings + passthrough" {
    try T.expectEqualStrings("f64", mapPrimitive("number"));
    try T.expectEqualStrings("str", mapPrimitive("string"));
    try T.expectEqualStrings("bool", mapPrimitive("boolean"));
    try T.expectEqualStrings("i64", mapPrimitive("bigint"));
    // Unknown names pass through unchanged.
    try T.expectEqualStrings("Vec", mapPrimitive("Vec"));
    try T.expectEqualStrings("MyStruct", mapPrimitive("MyStruct"));
}
