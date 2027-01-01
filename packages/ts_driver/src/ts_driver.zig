//! TS compiler driver — wires lex → parse → bind → emit.
//!
//! Phase 4.5 deliverable for TS_PARITY_PLAN: the single API surface
//! a CLI / LSP / bundler invokes to compile a TS source string into
//! JS output (plus diagnostics + the bound symbol table).
//!
//! Phase 4.5 ships single-file end-to-end compilation. Multi-file,
//! module-graph, and incremental flows are layered on top in Phase 5
//! once the driver is wired into the query DB.

const std = @import("std");
const ts_lexer = @import("ts_lexer");
const ts_parser = @import("ts_parser");
const hir_mod = @import("hir");
const string_interner = @import("string_interner");
const binder = @import("binder");
const ts_emit = @import("ts_emit");
const tsconfig_mod = @import("tsconfig");
const ts_checker = @import("ts_checker");
const ts_cache = @import("ts_cache");
const DirectiveLines = @import("directive_lines.zig").Iterator;

pub const NodeId = hir_mod.NodeId;
pub const Hir = hir_mod.Hir;
pub const Token = ts_lexer.Token;
pub const StrictFlags = ts_checker.StrictFlags;
pub const TypeId = ts_checker.TypeId;
pub const CheckedTypes = ts_checker.CheckedTypes;
pub const Primitive = ts_checker.Primitive;
pub const SourceMarkerMatcher = ts_checker.SourceMarkerMatcher;
pub const SourceMarkerIndex = ts_checker.SourceMarkerIndex;
pub const ExternalResolver = ts_checker.ExternalResolver;
pub const source_owners = @import("source_owners.zig");
pub const source_edit = ts_parser.source_edit;
pub const StringInterner = string_interner.Interner;
pub const JsxPragmas = ts_emit.JsxPragmas;
pub const parseJsxPragmas = ts_emit.parseJsxPragmas;
pub const effectiveJsxRuntime = ts_emit.effectiveJsxRuntime;
pub const ScriptObjectExpando = ts_checker.ScriptObjectExpando;
pub const interface_merge = ts_checker.interface_merge;
pub const ProgramGlobalBinding = ts_checker.ProgramGlobalBinding;
pub const withDeclaredGlobalType = ts_checker.withDeclaredGlobalType;
pub const LibrarySelection = ts_checker.LibrarySelection;
pub const bundled_libraries = ts_checker.bundled_libraries;
pub const render = ts_checker.render;
pub const ModuleInterfaceAugmentation = ts_checker.ModuleInterfaceAugmentation;
pub const ProgramExportedClass = ts_checker.ProgramExportedClass;
pub const ProgramClassSchema = ts_checker.ProgramClassSchema;
pub const ProgramExportedClassMember = ts_checker.ProgramExportedClassMember;
pub const ProgramMemberVisibility = ts_checker.ProgramMemberVisibility;
pub const ProgramTypeReference = ts_checker.ProgramTypeReference;
pub const ProgramExportedValue = ts_checker.ProgramExportedValue;
pub const ProgramEnumMember = ts_checker.ProgramEnumMember;
pub const ProgramExportedType = ts_checker.ProgramExportedType;
pub const ProgramGlobalTypeDeclaration = ts_checker.ProgramGlobalTypeDeclaration;
pub const export_assignment_route = ts_checker.export_assignment_route;
pub const ProgramAmbientModule = ts_checker.ProgramAmbientModule;
pub const ProgramAmbientNamespaceMember = ts_checker.ProgramAmbientNamespaceMember;
pub const ProgramAmbientModuleExport = ts_checker.ProgramAmbientModuleExport;
pub const ProgramExportedValueKind = ts_checker.ProgramExportedValueKind;
pub const ProgramAmbientModuleInterfaceExport = ts_checker.ProgramAmbientModuleInterfaceExport;
pub const ProgramCommonJsExport = ts_checker.ProgramCommonJsExport;
pub const sortProgramCommonJsExports = ts_checker.Checker.sortProgramCommonJsExports;
pub const ProgramUmdGlobal = ts_checker.ProgramUmdGlobal;
pub const ProgramAmbientInterfaceMember = ts_checker.ProgramAmbientInterfaceMember;
pub const EsTarget = ts_emit.js_emit.EsTarget;

/// One nested elaboration entry under a unified diagnostic, mirroring
/// tsc's `messageChain`. `message` and any `children` array are
/// `gpa`-owned (deep-copied from the checker's arena during conversion)
/// and freed by `Compilation.deinit` via `freeDiagnosticChain`.
pub const DiagnosticChainEntry = struct {
    code: u32 = 0,
    code_prefix: Diagnostic.CodePrefix = .TS,
    message: []const u8,
    children: []const DiagnosticChainEntry = &.{},
};

/// One "related information" anchor on a diagnostic — tsc's
/// `relatedInformation[]` (e.g. "'x' was imported here.", "and here.",
/// "Non-simple parameter declared here."). Carries a resolved byte
/// position so the renderer can compute line:col; `file` is null for the
/// common same-file case and a path for cross-file anchors (TS1377).
/// `gpa`-owned; freed by `Compilation.deinit`.
pub const RelatedInfo = struct {
    code: u32 = 0,
    code_prefix: Diagnostic.CodePrefix = .TS,
    message: []const u8,
    pos: u32 = 0,
    span_len: u32 = 0,
    file: ?[]const u8 = null,
};

/// One unified diagnostic across all phases.
pub const Diagnostic = struct {
    pub const Phase = enum { lex, parse, bind, emit };
    pub const CodePrefix = enum { TS, HM };
    /// Diagnostic category. Home rules may also emit warnings.
    /// `.warning` and `.suggestion` diagnostics are not errors and never set
    /// `has_errors`; suggestions are only surfaced when requested.
    pub const Category = enum { error_, warning, suggestion };
    phase: Phase,
    /// Parser lowering also produces grammar diagnostics. Only true syntax
    /// belongs in the preflight that precedes options and semantic checks.
    is_syntactic: bool = true,
    pos: u32,
    line: u32,
    /// Source-span length used for TypeScript-compatible diagnostic
    /// ordering when two diagnostics start at the same byte. Zero
    /// means "unknown", which falls back to the legacy code tie-break.
    span_len: u32 = 0,
    /// TypeScript-compatible diagnostic code (e.g. 2322). 0 means
    /// uncategorized — consumers fall back to a phase-derived code.
    code: u32 = 0,
    /// `TS` for tsc-compatible codes; `HM` for Home-only codes.
    code_prefix: CodePrefix = .TS,
    /// Whole-program/config diagnostics have no file/line prefix in
    /// tsc's default formatter.
    is_global: bool = false,
    message: []const u8,
    /// Optional nested elaboration chain (tsc `messageChain`). Empty by
    /// default. `gpa`-owned; freed by `Compilation.deinit`.
    chain: []const DiagnosticChainEntry = &.{},
    /// Optional related-information anchors (tsc `relatedInformation`).
    /// Empty by default. `gpa`-owned; freed by `Compilation.deinit`.
    related: []const RelatedInfo = &.{},
    /// Error vs suggestion. Defaults to `.error_`.
    category: Category = .error_,

    pub fn isSyntactic(self: Diagnostic) bool {
        return !self.is_global and (self.phase == .lex or (self.phase == .parse and self.is_syntactic));
    }
};

/// Free a `gpa`-owned related-info array (each entry's `message` and
/// optional `file`, plus the array itself).
pub fn freeDiagnosticRelated(gpa: std.mem.Allocator, related: []const RelatedInfo) void {
    for (related) |r| {
        gpa.free(r.message);
        if (r.file) |f| gpa.free(f);
    }
    if (related.len > 0) gpa.free(related);
}

/// Deep-copy a checker related-info array (arena-borrowed) into a
/// `gpa`-owned driver array that outlives the checker. Resolves each
/// entry's anchor to a byte position: an explicit `pos` wins, else the
/// node's span start. Returns an empty slice for empty input.
fn dupeCheckerRelated(
    gpa: std.mem.Allocator,
    hir: *const Hir,
    related: []const ts_checker.RelatedInfo,
) error{OutOfMemory}![]const RelatedInfo {
    if (related.len == 0) return &.{};
    const out = try gpa.alloc(RelatedInfo, related.len);
    errdefer gpa.free(out);
    var filled: usize = 0;
    errdefer for (out[0..filled]) |e| {
        gpa.free(e.message);
        if (e.file) |f| gpa.free(f);
    };
    for (related, 0..) |r, i| {
        const msg = try gpa.dupe(u8, r.message);
        errdefer gpa.free(msg);
        const file_dupe: ?[]const u8 = if (r.file) |f| try gpa.dupe(u8, f) else null;
        errdefer if (file_dupe) |f| gpa.free(f);
        // A cross-file anchor carries its own byte pos (into another
        // file). A same-file anchor resolves the node's span start and length.
        const anchor_span = hir.spanOf(r.node);
        const anchor_pos: u32 = r.pos orelse anchor_span.start;
        const anchor_span_len: u32 = if (r.pos == null and anchor_span.end > anchor_span.start)
            anchor_span.end - anchor_span.start
        else
            0;
        out[i] = .{
            .code = r.code,
            .code_prefix = switch (r.code_prefix) {
                .TS => .TS,
                .HM => .HM,
            },
            .message = msg,
            .pos = anchor_pos,
            .span_len = anchor_span_len,
            .file = file_dupe,
        };
        filled = i + 1;
    }
    return out;
}

/// Recursively free a `gpa`-owned diagnostic chain (each entry's
/// `message` plus its `children` array).
pub fn freeDiagnosticChain(gpa: std.mem.Allocator, chain: []const DiagnosticChainEntry) void {
    for (chain) |entry| {
        gpa.free(entry.message);
        freeDiagnosticChain(gpa, entry.children);
    }
    if (chain.len > 0) gpa.free(chain);
}

/// Deep-copy a checker chain (arena-borrowed) into a `gpa`-owned
/// driver chain so it outlives the checker. Returns an empty slice for
/// an empty input (no allocation).
fn dupeCheckerChain(
    gpa: std.mem.Allocator,
    chain: []const ts_checker.DiagnosticChainEntry,
) error{OutOfMemory}![]const DiagnosticChainEntry {
    if (chain.len == 0) return &.{};
    const out = try gpa.alloc(DiagnosticChainEntry, chain.len);
    errdefer gpa.free(out);
    var filled: usize = 0;
    errdefer for (out[0..filled]) |e| {
        gpa.free(e.message);
        freeDiagnosticChain(gpa, e.children);
    };
    for (chain, 0..) |entry, i| {
        const msg = try gpa.dupe(u8, entry.message);
        errdefer gpa.free(msg);
        const children = try dupeCheckerChain(gpa, entry.children);
        out[i] = .{
            .code = entry.code,
            .code_prefix = switch (entry.code_prefix) {
                .TS => .TS,
                .HM => .HM,
            },
            .message = msg,
            .children = children,
        };
        filled = i + 1;
    }
    return out;
}

/// Result of compiling a single source string. The caller takes
/// ownership of `js` (the emitted JavaScript) and `diagnostics`. The
/// supporting structures (HIR, interner, scope graph) stay live so
/// the LSP can walk them; call `Compilation.deinit` to release them.
/// A triple-slash reference directive (`/// <reference path=… />`,
/// `… types=… />`, `… lib=… />`) extracted from a source file. Drives
/// program file inclusion (path references join the program) and the
/// `--explainFiles` reason (TS1400). Mirrors tsgo's `ast.FileReference`
/// triple split into `ReferencedFiles` / `TypeReferenceDirectives` /
/// `LibReferenceDirectives`.
pub const ReferenceDirective = struct {
    pub const Kind = enum { path, types, lib };
    pub const ResolutionMode = enum { import, require };
    kind: Kind,
    /// Target as written in the directive (e.g. `./foo.ts`, `node`,
    /// `es2015`). Owned by the Compilation.
    name: []const u8,
    /// Byte offset of the target text within the source, for
    /// related-info anchoring (TS1401).
    pos: u32,
    /// Explicit package condition selection for `types` references.
    resolution_mode: ?ResolutionMode = null,
};

pub const Compilation = struct {
    gpa: std.mem.Allocator,
    /// Original source (caller-owned slice; we keep a pointer for
    /// span->bytes lookups in tests / diagnostics). NOT freed by
    /// `deinit`.
    source: []const u8,
    /// Exact source-marker positions computed once during preparation and
    /// reused by driver feature gates and the checker.
    source_markers: SourceMarkerIndex,
    interner: string_interner.Interner,
    hir: Hir,
    /// Tokens produced by the scanner — kept so spans can be
    /// re-resolved to source bytes.
    tokens: std.ArrayList(Token),
    /// Root node id of the parsed source file.
    root: NodeId,
    /// Bound module (symbols + scope graph). Owned via its own arena.
    module: *binder.Module,
    /// Type interner — owns all TypeIds attached to the HIR.
    type_interner: ts_checker.Interner,
    /// Relation engine — caches assignability/subtype results.
    type_engine: ts_checker.Engine,
    /// Checked declaration/signature metadata. Its TypeIds and source nodes
    /// belong to this compilation, and survive the temporary Checker.
    checked_types: ts_checker.CheckedTypes = .{},
    /// Set after type metadata capture completes, including declaration
    /// inference under noCheck. Bind-only, JS-only unchecked and early
    /// scanner-recovery results are not typed source owners.
    checked_types_ready: bool = false,
    /// `releaseCheckedTypes` has freed the interner, engine and metadata.
    types_released: bool = false,
    /// The mode the file was checked in; inferred declarations depend on it.
    strict_null_checks: bool = true,
    /// Preparation owns all parser state needed by the later checker. The
    /// parser itself is gone before a prepared compilation is published.
    is_declaration_file: bool = false,
    has_syntactic_parse_diagnostics: bool = false,
    jsx_comma_recovery_spans: std.ArrayListUnmanaged(hir_mod.Span) = .empty,
    /// Checking is one-shot. After a failed check only deinit is permitted;
    /// changed source/parser options require a newly prepared compilation.
    check_state: enum { unavailable, bound, checking, checked, unchecked } = .unavailable,
    /// Emitted JavaScript text.
    js: []u8,
    /// All diagnostics from every phase, in source order.
    diagnostics: std.ArrayListUnmanaged(Diagnostic),
    /// Conflicts with other files that the program reports where they belong.
    merged_index_conflicts: std.ArrayListUnmanaged(ts_checker.check.MergedIndexConflict) = .empty,
    /// Triple-slash reference directives in this file, in source order.
    /// Populated during `compileSource`.
    references: std.ArrayListUnmanaged(ReferenceDirective),
    /// True if any phase produced an error-level diagnostic.
    has_errors: bool,

    pub fn deinit(self: *Compilation) void {
        self.gpa.free(self.js);
        for (self.diagnostics.items) |d| {
            self.gpa.free(d.message);
            freeDiagnosticChain(self.gpa, d.chain);
            freeDiagnosticRelated(self.gpa, d.related);
        }
        self.diagnostics.deinit(self.gpa);
        self.merged_index_conflicts.deinit(self.gpa);
        for (self.references.items) |r| self.gpa.free(r.name);
        self.references.deinit(self.gpa);
        self.jsx_comma_recovery_spans.deinit(self.gpa);
        self.module.deinit();
        self.gpa.destroy(self.module);
        self.releaseCheckedTypes();
        self.tokens.deinit(self.gpa);
        self.hir.deinit();
        self.interner.deinit();
    }

    /// Free everything that is only needed while types are read. Its source
    /// owner must be unregistered first; diagnostics, HIR and JS stay valid.
    pub fn releaseCheckedTypes(self: *Compilation) void {
        if (self.types_released) return;
        self.type_engine.deinit();
        self.checked_types.deinit(self.gpa);
        self.type_interner.deinit();
        self.types_released = true;
        self.checked_types_ready = false;
    }

    /// Look up a symbol by name in the module-level scope. Returns
    /// null when unbound.
    pub fn lookupTopLevel(self: *Compilation, name: []const u8) ?*binder.Symbol {
        const id = self.interner.lookup(name) orelse return null;
        return self.module.root.values.get(id) orelse self.module.root.types.get(id) orelse self.module.root.namespaces.get(id);
    }

    /// Borrow immutable source storage for the owner registry. Unregister the
    /// returned owner's ID before destroying or replacing this compilation.
    pub fn sourceOwner(self: *const Compilation, path: []const u8) error{UncheckedSource}!source_owners.Source {
        if (!self.checked_types_ready) return error.UncheckedSource;
        return .{
            .hir = &self.hir,
            .strings = &self.interner,
            .types = &self.type_interner,
            .checked = &self.checked_types,
            .path = path,
            .text = self.source,
        };
    }
};

pub const StrictOptionOverrides = struct {
    no_implicit_any: ?bool = null,
    no_implicit_this: ?bool = null,
    no_unused_parameters: ?bool = null,
    no_unused_locals: ?bool = null,
    strict_function_types: ?bool = null,
    strict_bind_call_apply: ?bool = null,
    strict_builtin_iterator_return: ?bool = null,
    strict_null_checks: ?bool = null,
    strict_property_initialization: ?bool = null,
    no_unchecked_indexed_access: ?bool = null,
    no_unchecked_side_effect_imports: ?bool = null,
    allow_arbitrary_extensions: ?bool = null,
    exact_optional_property_types: ?bool = null,
    erasable_syntax_only: ?bool = null,
    isolated_declarations: ?bool = null,
    allow_synthetic_default_imports: ?bool = null,
    no_implicit_override: ?bool = null,
    no_property_access_from_index_signature: ?bool = null,
    use_unknown_in_catch_variables: ?bool = null,
    no_implicit_returns: ?bool = null,
    no_fallthrough_cases_in_switch: ?bool = null,
    allow_unreachable_code: ?bool = null,
    allow_unused_labels: ?bool = null,
    always_strict: ?bool = null,

    pub fn apply(self: StrictOptionOverrides, options: *tsconfig_mod.CompilerOptions) void {
        inline for (comptime std.meta.fieldNames(StrictOptionOverrides)) |field| {
            if (@field(self, field)) |value| @field(options, field) = value;
        }
    }
};

pub const CompileOptions = struct {
    /// Runtime hosts erase types without checking comment annotations. The
    /// checked compiler retains JSDoc diagnostics by default.
    report_jsdoc_diagnostics: bool = true,
    /// Runtime hosts evaluate non-CJS entry and module files with top-level
    /// `await` enabled even when there is no `import`/`export`. Checked
    /// compilation keeps script-mode `await (` parsing by default.
    allow_top_level_await: bool = false,
    /// Optional program-wide name keyspace. Preparation retains its own
    /// handle; caller and compilation lifetimes may end independently.
    /// HIR nodes, binder scopes and TypeIds remain owned by each source.
    shared_strings: ?*const string_interner.Interner = null,
    /// File id for diagnostics + module identity.
    file_id: u32 = 0,
    /// JS emit options (indent, newline, semicolon style).
    emit: ts_emit.Options = .{},
    /// If true, errors during emit fall back to "best effort" — we
    /// emit what we have and record the diagnostic.
    continue_on_error: bool = true,
    /// Type-check only. Used by `--noEmit` and conformance surveys
    /// that are checking diagnostics rather than JS output.
    no_emit: bool = false,
    /// Skip semantic validation; declaration emission may still require inference.
    no_check: bool = false,
    declaration_emit: bool = false,
    no_lib: bool = false,
    no_resolve: bool = false,
    /// Optional explicit `--rootDir` passed on the CLI (including without a tsconfig.json).
    root_dir: ?[]const u8 = null,
    resolve_json_module: ?bool = null,
    /// Stop after lexing, parsing, and binding. Internal module-graph queries
    /// use this when they need immutable symbol/export metadata but no
    /// semantic diagnostics or JavaScript output.
    bind_only: bool = false,
    /// Keep the first source file for each resolver package ID and turn
    /// later physical copies into redirects. tsgo defaults this on.
    deduplicate_packages: bool = true,
    /// Compiler option `forceConsistentCasingInFileNames` (defaults on in TS 5/7).
    force_consistent_casing_in_file_names: bool = true,
    /// Host filesystem case sensitivity propagated by Program/CLI so triple-slash
    /// reference existence checks match case-insensitively on macOS/Windows.
    use_case_sensitive_file_names: bool = true,
    /// Treat the source as `.tsx` — enables JSX parsing.
    is_tsx: bool = false,
    /// True when the effective compiler options include `jsx`.
    /// Kept separate from `is_tsx`: `.tsx` syntax still parses even
    /// when `--jsx` is absent, but the checker must report TS17004
    /// when JSX syntax is actually used in that state.
    jsx_option_present: bool = false,
    /// Effective `jsx: preserve` mode when the caller already resolved
    /// conformance directives or tsconfig. The checker uses this for
    /// emitted-extension suggestions in Node ESM module resolution.
    jsx_preserve_option: bool = false,
    /// Effective legacy `reactNamespace` option when the caller has
    /// already removed conformance directives from the parse source.
    react_namespace: ?[]const u8 = null,
    /// Treat the source as a declaration file. Declaration files allow
    /// ambient forms such as `export const x: T;` without initializers.
    is_declaration_file: bool = false,
    /// Skip semantic diagnostics originating in declaration files.
    skip_lib_check: bool = false,
    /// Skip semantic diagnostics only for declaration files loaded from the
    /// compiler host's default-library directory. Unlike `skip_lib_check`,
    /// fixture and package declaration files remain checked.
    skip_default_lib_check: bool = false,
    /// Free a module's types once its diagnostics and exports are known. Not
    /// for callers that read types afterwards, as declaration emit does.
    /// Each file holds its own copy of the library types it touches.
    release_checked_types: bool = false,
    /// Where the declarations start whose checked types somebody reads, in a
    /// declaration file whose semantic diagnostics are skipped. Like tsc, check
    /// no others, and nothing at all when the list is empty. Null checks all.
    declaration_reads: ?[]const u32 = null,
    /// Canonical directory exposed by the compiler host for bundled
    /// `lib.*.d.ts` files. Empty lets Program discover project-installed
    /// TypeScript libraries, with local ancestor lookup for standalone fixtures.
    default_library_path: []const u8 = "",
    /// Compiler option `alwaysStrict`: parse the file under strict-mode
    /// early-error rules even when it has no `"use strict"` prologue.
    always_strict: bool = false,
    /// Effective `rewriteRelativeImportExtensions` option.
    rewrite_relative_import_extensions: bool = false,
    /// Effective `allowImportingTsExtensions` option.
    allow_importing_ts_extensions: bool = false,
    /// Explicit CLI/config `moduleDetection` (`"auto"`, `"legacy"`, `"force"`).
    module_detection: ?[]const u8 = null,
    /// True when the parser should apply ES2015+ contextual-reserved
    /// word rules such as rejecting `yield` as a binding/function name.
    syntax_target_es2015: bool = false,
    /// Report TS5107 for deprecated ES5 target selection. Conformance
    /// exact mode enables this when it selects the ES5 baseline variant.
    report_deprecated_target_es5: bool = false,
    /// CLI `--strict` override. When null, defer to tsconfig or the
    /// native TypeScript 7 default (`true`).
    strict: ?bool = null,
    /// CLI override; null defers to tsconfig or the TypeScript default.
    verbatim_module_syntax: ?bool = null,
    /// CLI override; null defers to tsconfig or the TypeScript default.
    isolated_modules: ?bool = null,
    /// Explicit CLI/config override for `experimentalDecorators`.
    experimental_decorators: ?bool = null,
    /// Explicit CLI/config override for `emitDecoratorMetadata`.
    emit_decorator_metadata: ?bool = null,
    /// Per-flag CLI strictness and checking overrides. Non-null fields take
    /// precedence over both tsconfig and `--strict` defaults in project and
    /// direct-CLI compilations alike.
    strict_overrides: StrictOptionOverrides = .{},
    /// Direct checker strictness override for callers that already
    /// resolved file-scoped options (for example TS conformance
    /// `// @strict: true` directives).
    strict_flags: ?StrictFlags = null,
    /// JavaScript files under `allowJs` are parsed/bound/emitted, but
    /// TypeScript only reports JS semantic checker diagnostics when
    /// `checkJs` is enabled. Callers that know the virtual file kind
    /// can set this directly.
    allow_js: bool = false,
    /// Report semantic diagnostics for JavaScript files admitted by
    /// `allowJs`. A file-level `// @ts-check` directive still enables
    /// checking when this project option is false.
    check_js: bool = false,
    /// Maximum external-library traversal depth at which JavaScript files in
    /// `node_modules` enter the Program. TypeScript's default is zero, which
    /// leaves package implementations untyped unless the project opts in.
    max_node_module_js_depth: f64 = 0,
    /// `checkJs` is explicitly `false` (not merely unset). A JavaScript file
    /// without `// @ts-check` then reports no checker diagnostics at all,
    /// not even the plain-JS set: typescript-go's `IsPlainJSFile` requires
    /// `checkJs` to be unset. Parser diagnostics are unaffected.
    check_js_disabled: bool = false,
    suppress_js_check_diagnostics: bool = false,
    /// Optional parsed tsconfig. When present, the driver applies
    /// the relevant compilerOptions:
    ///   - `jsx` — enables tsx parsing for `react`/`react-jsx`/etc.
    ///   - `target` — selects the downlevel JS variant (Phase 4
    ///     follow-up; today the printer emits ES2024 + erasure)
    ///   - `module` — selects the import/export form (Phase 4
    ///     follow-up; today emits ES modules)
    pub_tsconfig: ?*const tsconfig_mod.TsConfig = null,
    /// Effective Home-only checker controls. These remain entirely disabled
    /// by default so ordinary TypeScript compilation keeps its existing
    /// diagnostics and emit behavior.
    home_options: tsconfig_mod.HomeOptions = .{},
    /// Effective `--module` value when the caller already resolved it
    /// from conformance directives or matrix baseline selection.
    module_kind: []const u8 = "",
    /// Whole conformance fixture text whose `// @` compiler-option
    /// directives apply to every file of a multi-file program. Empty means
    /// the file's own source carries its directives.
    option_directive_source: []const u8 = "",
    /// True when the nearest package.json classifies an ambiguous
    /// `.ts`/`.tsx`/`.js`/`.jsx` input as ESM via `"type": "module"`.
    package_type_module: bool = false,
    /// Optional `ts_resolver`-backed module-resolution hook. When
    /// set, the driver installs it on the checker via
    /// `Checker.setExternalResolver` so bare-module lookups
    /// delegate to a real resolver instead of falling through the
    /// in-source `@filename:` virtual-section heuristic. See
    /// `ts_checker.ExternalResolver` for the vtable shape.
    external_resolver: ?ts_checker.ExternalResolver = null,
    /// Importer file path used as the `containing_file` argument
    /// when the checker delegates module resolution to
    /// `external_resolver`. The conformance harness sets this from
    /// the program-graph file path so resolver lookups anchor at
    /// the right point in the virtual filesystem. Empty means the
    /// checker should fall back to its `@filename:` scan.
    importer_path: []const u8 = "",
    /// Program-level namespace roots introduced by `declare global`
    /// blocks in sibling files. Per-file program compilation uses
    /// this to make qualified type refs like `X.Y` see global
    /// namespace augmentations declared elsewhere.
    ambient_global_namespace_roots: []const []const u8 = &.{},
    /// True when any sibling file in the program declares `JSX.IntrinsicElements`.
    program_has_jsx_intrinsic_elements: bool = false,
    /// Program-level JS namespace-object expandos discovered in
    /// sibling script files.
    script_object_expandos: []const ScriptObjectExpando = &.{},
    /// Top-level `var` names contributed by sibling global scripts.
    program_global_var_names: []const []const u8 = &.{},
    /// Every value name global scripts declare, `const` and classes included.
    program_global_value_names: []const []const u8 = &.{},
    /// Program-global value types already relocated into this compilation's
    /// type interner.
    program_global_value_types: []const ProgramGlobalBinding = &.{},
    /// Actual library requests resolved by the owning Program. A captured empty
    /// selection is authoritative; null retains standalone configuration lookup.
    /// Supplied by Program only after closure discovery completes. Actual
    /// cross-file constructor conflicts then belong to Program's shared pass;
    /// standalone compilation leaves this absent and uses checker fallback.
    resolved_library_selection: ?LibrarySelection = null,
    /// Type-space names contributed by sibling global scripts.
    program_global_type_names: []const []const u8 = &.{},
    /// Non-generic program-global types already relocated into this
    /// compilation's type interner.
    program_global_types: []const ProgramGlobalBinding = &.{},
    /// Owner-scoped semantic metadata accompanying relocated program-global
    /// types. The checker imports only records whose keys and values are
    /// independent of the source owner's HIR node identity.
    program_checked_types: []const *const ts_checker.CheckedTypes = &.{},
    /// When true, no other compilation in the program will import this file's
    /// `CheckedTypes`, so lazy mapped-type origin recipes do not need eager
    /// materialization at `takeCheckedTypes`.
    skip_mapped_origin_flush: bool = false,
    /// When true, no other file will import this compilation's `CheckedTypes`
    /// and `release_checked_types` would immediately drop it, so skip taking
    /// `CheckedTypes` at the end of checking.
    skip_take_checked_types: bool = false,
    /// Program-level relative module interface augmentations discovered
    /// in sibling files.
    module_interface_augmentations: []const ModuleInterfaceAugmentation = &.{},
    /// Program-level exported classes discovered in sibling files.
    program_exported_classes: []const ProgramExportedClass = &.{},
    program_exported_values: []const ProgramExportedValue = &.{},
    program_exported_types: []const ProgramExportedType = &.{},
    /// Exact source-owned global and namespace declarations, available before their
    /// source files finish checking. Borrowed for the duration of this check.
    program_global_type_declarations: []const ProgramGlobalTypeDeclaration = &.{},
    program_ambient_modules: []const ProgramAmbientModule = &.{},
    /// Program-level exported interfaces declared inside ambient external
    /// modules in sibling files.
    program_ambient_module_interface_exports: []const ProgramAmbientModuleInterfaceExport = &.{},
    /// Program-level runtime-valued CommonJS named exports.
    program_commonjs_exports: []const ProgramCommonJsExport = &.{},
    /// Program-level UMD globals exported from sibling declaration files.
    program_umd_globals: []const ProgramUmdGlobal = &.{},
    /// Program-level virtual file paths that are known to exist. Used
    /// to satisfy per-file triple-slash path diagnostics after a
    /// multi-file fixture has been split into individual sources.
    known_reference_paths: []const []const u8 = &.{},
    /// Program-level triple-slash `types` references that have already
    /// been resolved through the module resolver before this individual
    /// file is checked. This lets split-file program compilation avoid a
    /// spurious TS2688 when the referenced package resolves via
    /// package.json `exports` (for example to `index.d.mts`) rather than
    /// a direct `index.d.ts` probe visible to the single-file driver.
    known_type_reference_names: []const []const u8 = &.{},
    /// Explicit type-library entry points requested through compilerOptions
    /// `types` (or the equivalent conformance directive). Program compilation
    /// resolves these once and reports a global TS2688 for each missing name.
    compiler_type_reference_names: []const []const u8 = &.{},
    /// Effective `--moduleResolution` value as a normalized
    /// lower-case label (`"classic"`, `"node10"`, `"node16"`,
    /// `"nodenext"`, `"bundler"`). The conformance harness derives
    /// this from the per-variant resolver `Strategy`. Empty means
    /// "infer from `// @moduleResolution:` directive in source".
    module_resolution: []const u8 = "",
    /// When true, the checker additionally emits `.suggestion`-category
    /// implicit-any diagnostics (TS7043-TS7050, "a better type may be
    /// inferred from usage") and the driver surfaces them in
    /// `Compilation.diagnostics`. Off by default so conformance and
    /// normal compilation see only error-category diagnostics. The
    /// language service / LSP opts in via this flag. Suggestions never
    /// set `has_errors`. Mirrors tsc `getSuggestionDiagnostics`.
    include_suggestions: bool = false,
    /// Multi-file Program compilation validates imported helpers after
    /// every source file is loaded, so it can see a sibling `tslib.d.ts`.
    /// Suppress the single-file virtual-section check on that path.
    suppress_import_helper_diagnostics: bool = false,
    /// The selected conformance/compiler target needs explicit resource
    /// management lowering even when the reduced emitter target is esnext.
    resource_management_helpers_required: bool = false,
};

fn appendDriverDiagnostic(
    gpa: std.mem.Allocator,
    c: *Compilation,
    pos: u32,
    code: u32,
    message: []const u8,
) CompileError!void {
    try c.diagnostics.append(gpa, .{
        .phase = .bind,
        .pos = pos,
        .line = 0,
        .code = code,
        .message = try gpa.dupe(u8, message),
    });
    c.has_errors = true;
}

fn appendInvalidJsxFactoryValueDiagnostic(
    gpa: std.mem.Allocator,
    c: *Compilation,
    option_name: []const u8,
    value: []const u8,
) CompileError!void {
    const msg = try std.fmt.allocPrint(
        gpa,
        "Invalid value for '{s}'. '{s}' is not a valid identifier or qualified-name.",
        .{ option_name, value },
    );
    try c.diagnostics.append(gpa, .{
        .phase = .parse,
        .pos = 0,
        .line = 0,
        .code = if (std.mem.eql(u8, option_name, "jsxFactory")) 5067 else 18035,
        .is_global = true,
        .message = msg,
    });
    c.has_errors = true;
}

/// Emit `tsc`'s option-deprecation diagnostics for the directive-driven
/// compiler options we can detect from the source. Mirrors TS5101 /
/// TS5107 emission shape upstream uses for `outFile`, `module=AMD`,
/// `module=System`, `module=UMD`. Conformance baselines drop these
/// before comparing (see `isOptionValidationDiagnostic`), so emitting
/// them here doesn't break exact-mode diffs, but it DOES turn coarse-
/// mode `expects_error` checks from a harness-modeled rescue into a
/// real `has_errors == true`. The path mirrors the existing
/// `report_deprecated_target_es5` flag — both fire from the option-
/// validation layer that the in-memory driver previously skipped.
fn ignoresTypeScriptSixDeprecations(source: []const u8, options: CompileOptions) bool {
    if (directiveValue(source, "ignoreDeprecations")) |value| {
        if (std.mem.eql(u8, value, "6.0")) return true;
    }
    if (options.pub_tsconfig) |cfg| {
        if (cfg.compiler_options.ignore_deprecations) |value| {
            if (std.mem.eql(u8, value, "6.0")) return true;
        }
    }
    return false;
}

const NodeModuleOption = enum { node16, node18, node20, nodenext };

fn nodeModuleOption(raw: []const u8) ?NodeModuleOption {
    if (std.ascii.eqlIgnoreCase(raw, "node16")) return .node16;
    if (std.ascii.eqlIgnoreCase(raw, "node18")) return .node18;
    if (std.ascii.eqlIgnoreCase(raw, "node20")) return .node20;
    if (std.ascii.eqlIgnoreCase(raw, "nodenext")) return .nodenext;
    return null;
}

fn nodeModuleOptionName(kind: NodeModuleOption) []const u8 {
    return switch (kind) {
        .node16 => "Node16",
        .node18 => "Node18",
        .node20 => "Node20",
        .nodenext => "NodeNext",
    };
}

fn appendGlobalOptionDiagnostic(
    gpa: std.mem.Allocator,
    c: *Compilation,
    code: u32,
    comptime fmt: []const u8,
    args: anytype,
) CompileError!void {
    try c.diagnostics.append(gpa, .{
        .phase = .parse,
        .pos = 0,
        .line = 0,
        .code = code,
        .is_global = true,
        .message = std.fmt.allocPrint(gpa, fmt, args) catch return error.OutOfMemory,
    });
    c.has_errors = true;
}

/// tsgo `verifyCompilerOptions`: `moduleResolution` Node16/NodeNext needs a
/// Node module kind (TS5110), a Node module kind needs Node resolution
/// (TS5109), and `bundler` needs an ES, CommonJS or preserve module (TS5095).
/// Both values are the effective ones, so an unset resolution follows the
/// module kind and an unset module follows the target. Legacy AMD/UMD/System
/// modules and classic/node10 resolution are left alone, as tsgo's harness
/// does not run them.
fn reportModuleResolutionCompatibility(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    options: CompileOptions,
) CompileError!void {
    const module_directive = compilerOptionDirectiveValue(source, "module");
    const resolution_directive = compilerOptionDirectiveValue(source, "moduleResolution");
    if (module_directive == null and resolution_directive == null) return;

    const module_raw = std.mem.trim(u8, if (module_directive) |value|
        (if (options.module_kind.len > 0) options.module_kind else firstCsvField(value))
    else
        "", " \t");
    if (std.ascii.eqlIgnoreCase(module_raw, "amd") or
        std.ascii.eqlIgnoreCase(module_raw, "umd") or
        std.ascii.eqlIgnoreCase(module_raw, "system")) return;
    const node_module = nodeModuleOption(module_raw);

    const resolution_raw = std.mem.trim(u8, if (resolution_directive) |value|
        (if (options.module_resolution.len > 0) options.module_resolution else firstCsvField(value))
    else
        "", " \t");
    const Resolution = enum { node16, nodenext, bundler };
    const resolution: Resolution = if (std.ascii.eqlIgnoreCase(resolution_raw, "node16"))
        .node16
    else if (std.ascii.eqlIgnoreCase(resolution_raw, "nodenext"))
        .nodenext
    else if (std.ascii.eqlIgnoreCase(resolution_raw, "bundler"))
        .bundler
    else if (resolution_raw.len == 0) blk: {
        const kind = node_module orelse break :blk .bundler;
        break :blk if (kind == .nodenext) .nodenext else .node16;
    } else return;

    if (resolution == .bundler and node_module != null) {
        try appendGlobalOptionDiagnostic(gpa, c, 5095, "Option '{s}' can only be used when 'module' is set to 'preserve', 'commonjs', or 'es2015' or later.", .{"bundler"});
    }
    if (node_module) |kind| {
        if (resolution == .bundler) {
            const required = if (kind == .nodenext) "NodeNext" else "Node16";
            try appendGlobalOptionDiagnostic(gpa, c, 5109, "Option 'moduleResolution' must be set to '{s}' (or left unspecified) when option 'module' is set to '{s}'.", .{ required, nodeModuleOptionName(kind) });
        }
    } else if (resolution != .bundler) {
        const name = if (resolution == .nodenext) "NodeNext" else "Node16";
        try appendGlobalOptionDiagnostic(gpa, c, 5110, "Option 'module' must be set to '{s}' when option 'moduleResolution' is set to '{s}'.", .{ name, name });
    }
}

fn reportDeprecatedOptionDirectives(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    options: CompileOptions,
) CompileError!void {
    const option_source = if (options.option_directive_source.len > 0) options.option_directive_source else source;
    try reportModuleResolutionCompatibility(gpa, c, option_source, options);
    // tsgo reads `allowJs` from `checkJs` only when it is unset, so this
    // reports just an explicit `allowJs: false` beside `checkJs: true`.
    if ((directiveBool(option_source, "checkJs") orelse false) and
        !(directiveBool(option_source, "allowJs") orelse true))
    {
        try appendGlobalOptionDiagnostic(gpa, c, 5052, "Option '{s}' cannot be specified without specifying option '{s}'.", .{ "checkJs", "allowJs" });
    }
    const emit_decorator_metadata = directiveBool(source, "emitDecoratorMetadata") orelse
        options.emit_decorator_metadata orelse
        if (options.pub_tsconfig) |cfg| cfg.compiler_options.emit_decorator_metadata orelse false else false;
    const experimental_decorators = directiveBool(source, "experimentalDecorators") orelse
        options.experimental_decorators orelse
        if (options.pub_tsconfig) |cfg| cfg.compiler_options.experimental_decorators orelse false else false;
    if (emit_decorator_metadata and !experimental_decorators) {
        try c.diagnostics.append(gpa, .{
            .phase = .parse,
            .pos = 0,
            .line = 0,
            .code = 5052,
            .is_global = true,
            .message = try gpa.dupe(u8, "Option 'emitDecoratorMetadata' cannot be specified without specifying option 'experimentalDecorators'."),
        });
        c.has_errors = true;
    }

    const effective_verbatim_module_syntax = directiveBool(source, "verbatimModuleSyntax") orelse
        if (options.verbatim_module_syntax) |value|
            value
        else if (options.strict_flags) |flags|
            flags.verbatim_module_syntax
        else if (options.pub_tsconfig) |cfg|
            cfg.compiler_options.verbatim_module_syntax orelse false
        else
            false;
    const effective_module = if (options.module_kind.len > 0)
        options.module_kind
    else if (directiveValue(source, "module")) |module|
        std.mem.trim(u8, firstCsvField(module), " \t")
    else if (options.pub_tsconfig) |cfg| blk: {
        if (cfg.compiler_options.module) |module| break :blk @tagName(module);
        break :blk "";
    } else "";
    if (effective_verbatim_module_syntax and
        (std.ascii.eqlIgnoreCase(effective_module, "amd") or
            std.ascii.eqlIgnoreCase(effective_module, "umd") or
            std.ascii.eqlIgnoreCase(effective_module, "system")))
    {
        try c.diagnostics.append(gpa, .{
            .phase = .parse,
            .pos = 0,
            .line = 0,
            .code = 5105,
            .is_global = true,
            .message = try gpa.dupe(u8, "Option 'verbatimModuleSyntax' cannot be used when 'module' is set to 'UMD', 'AMD', or 'System'."),
        });
        c.has_errors = true;
    }

    const ignore_deprecations = ignoresTypeScriptSixDeprecations(source, options);
    const effective_resolve_json_module = tsconfig_mod.effectiveResolveJsonModule(jsonCompilerOptions(options, source));
    if (effective_resolve_json_module) {
        const module_raw = if (directiveValue(source, "module")) |m|
            m
        else if (options.pub_tsconfig) |cfg| blk: {
            if (cfg.compiler_options.module) |m| break :blk @tagName(m);
            break :blk "";
        } else "";
        const module_resolution_raw = if (options.module_resolution.len > 0)
            options.module_resolution
        else if (directiveValue(source, "moduleResolution")) |mr|
            mr
        else if (options.pub_tsconfig) |cfg| blk: {
            if (cfg.compiler_options.module_resolution) |mr| break :blk @tagName(mr);
            break :blk "";
        } else "";
        const effective_classic_resolution = if (module_resolution_raw.len > 0)
            std.ascii.eqlIgnoreCase(module_resolution_raw, "classic")
        else blk_classic: {
            // Current ES module modes default to bundler, including ESNext
            // used by declaration projects. Only legacy module modes in the
            // in-memory directive harness retain classic's restriction.
            const first_module = std.mem.trim(u8, firstCsvField(module_raw), " \t");
            break :blk_classic std.ascii.eqlIgnoreCase(first_module, "amd") or
                std.ascii.eqlIgnoreCase(first_module, "system") or
                std.ascii.eqlIgnoreCase(first_module, "umd");
        };
        if (effective_classic_resolution) {
            try c.diagnostics.append(gpa, .{
                .phase = .parse,
                .pos = 0,
                .line = 0,
                .code = 5070,
                .is_global = true,
                .message = try gpa.dupe(u8, "Option '--resolveJsonModule' cannot be specified when 'moduleResolution' is set to 'classic'."),
            });
            c.has_errors = true;
        } else if (std.ascii.eqlIgnoreCase(module_raw, "none") or
            std.ascii.eqlIgnoreCase(module_raw, "system") or
            std.ascii.eqlIgnoreCase(module_raw, "umd"))
        {
            try c.diagnostics.append(gpa, .{
                .phase = .parse,
                .pos = 0,
                .line = 0,
                .code = 5071,
                .is_global = true,
                .message = try gpa.dupe(u8, "Option '--resolveJsonModule' cannot be specified when 'module' is set to 'none', 'system', or 'umd'."),
            });
            c.has_errors = true;
        }
    }

    if (!ignore_deprecations and directiveValue(source, "outFile") != null) {
        try c.diagnostics.append(gpa, .{
            .phase = .parse,
            .pos = 0,
            .line = 0,
            .code = 5101,
            .is_global = true,
            .message = try gpa.dupe(u8, "Option 'outFile' is deprecated and will stop functioning in TypeScript 7.0. Specify compilerOption '\"ignoreDeprecations\": \"6.0\"' to silence this error."),
        });
        c.has_errors = true;
    }
    if (directiveValue(source, "module")) |mod_raw| {
        // The directive may include trailing characters when the value
        // sits inline with whitespace; `directiveValue` already trims
        // the trailing space/tab/asterisk run, so a plain ASCII
        // case-insensitive compare suffices.
        const label_opt: ?[]const u8 = if (std.ascii.eqlIgnoreCase(mod_raw, "amd"))
            "AMD"
        else if (std.ascii.eqlIgnoreCase(mod_raw, "system"))
            "System"
        else if (std.ascii.eqlIgnoreCase(mod_raw, "umd"))
            "UMD"
        else
            null;
        if (label_opt) |label| {
            if (!ignore_deprecations) {
                const msg = try std.fmt.allocPrint(
                    gpa,
                    "Option 'module={s}' is deprecated and will stop functioning in TypeScript 7.0. Specify compilerOption '\"ignoreDeprecations\": \"6.0\"' to silence this error.",
                    .{label},
                );
                try c.diagnostics.append(gpa, .{
                    .phase = .parse,
                    .pos = 0,
                    .line = 0,
                    .code = 5107,
                    .is_global = true,
                    .message = msg,
                });
                c.has_errors = true;
            }
        }
    }
}

fn reportJsxFactoryOptionDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    options: CompileOptions,
) CompileError!void {
    if (options.pub_tsconfig) |cfg| {
        const co = cfg.compiler_options;
        if (co.jsx_factory) |value| {
            if (!tsconfig_mod.isValidIsolatedEntityName(value)) {
                try appendInvalidJsxFactoryValueDiagnostic(gpa, c, "jsxFactory", value);
            }
        }
        if (co.jsx_fragment_factory) |value| {
            if (!tsconfig_mod.isValidIsolatedEntityName(value)) {
                try appendInvalidJsxFactoryValueDiagnostic(gpa, c, "jsxFragmentFactory", value);
            }
        }
    }

    if (compilerOptionDirectiveValue(source, "jsxFactory")) |value| {
        if (!tsconfig_mod.isValidIsolatedEntityName(value)) {
            try appendInvalidJsxFactoryValueDiagnostic(gpa, c, "jsxFactory", value);
        }
    }
    if (compilerOptionDirectiveValue(source, "jsxFragmentFactory")) |value| {
        if (!tsconfig_mod.isValidIsolatedEntityName(value)) {
            try appendInvalidJsxFactoryValueDiagnostic(gpa, c, "jsxFragmentFactory", value);
        }
    }
}

/// Extract every triple-slash reference directive (`path` / `types` /
/// `lib`) into `c.references`, in source order, recording each target's
/// byte offset. Mirrors tsgo's reference-comment scan in the parser;
/// kept as a lightweight line scan here so it shares the same shape as
/// the existing reference-diagnostic walks. Path references later drive
/// program file inclusion + the TS1400 `--explainFiles` reason.
fn extractReferenceDirectives(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
) CompileError!void {
    if (std.mem.indexOf(u8, source, "<reference") == null) return;
    const attrs = [_]struct { name: []const u8, kind: ReferenceDirective.Kind }{
        .{ .name = "path", .kind = .path },
        .{ .name = "types", .kind = .types },
        .{ .name = "lib", .kind = .lib },
    };
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line_without_cr = std.mem.trim(u8, raw_line, "\r");
        defer offset += raw_line.len + 1;
        var leading: usize = 0;
        while (leading < line_without_cr.len and
            (line_without_cr[leading] == ' ' or line_without_cr[leading] == '\t')) : (leading += 1)
        {}
        const line = line_without_cr[leading..];
        if (!std.mem.startsWith(u8, line, "///")) continue;
        const ref_rel = std.mem.indexOf(u8, line, "<reference") orelse continue;
        // A directive carries exactly one of path/types/lib; take the
        // first attribute that parses to a quoted value.
        for (attrs) |attr| {
            var search_pos: usize = ref_rel + "<reference".len;
            while (std.mem.indexOfPos(u8, line, search_pos, attr.name)) |attr_pos| {
                if (attr_pos > 0 and line[attr_pos - 1] != ' ' and line[attr_pos - 1] != '\t') {
                    search_pos = attr_pos + attr.name.len;
                    continue;
                }
                var idx = attr_pos + attr.name.len;
                while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
                if (idx >= line.len or line[idx] != '=') {
                    search_pos = attr_pos + attr.name.len;
                    continue;
                }
                idx += 1;
                while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
                if (idx >= line.len or (line[idx] != '\'' and line[idx] != '"')) break;
                const quote = line[idx];
                idx += 1;
                const val_start = idx;
                while (idx < line.len and line[idx] != quote) : (idx += 1) {}
                if (idx >= line.len) break;
                const value = line[val_start..idx];
                if (value.len == 0) break;
                try c.references.append(gpa, .{
                    .kind = attr.kind,
                    .name = try gpa.dupe(u8, value),
                    .pos = @intCast(offset + leading + val_start),
                    .resolution_mode = if (attr.kind == .types)
                        referenceResolutionMode(line[ref_rel..])
                    else
                        null,
                });
                break;
            }
            if (c.references.items.len > 0 and c.references.items[c.references.items.len - 1].pos >= offset) break;
        }
    }
}

fn referenceResolutionMode(text: []const u8) ?ReferenceDirective.ResolutionMode {
    const attr = "resolution-mode";
    const attr_at = std.mem.indexOf(u8, text, attr) orelse return null;
    var idx = attr_at + attr.len;
    while (idx < text.len and (text[idx] == ' ' or text[idx] == '\t')) : (idx += 1) {}
    if (idx >= text.len or text[idx] != '=') return null;
    idx += 1;
    while (idx < text.len and (text[idx] == ' ' or text[idx] == '\t')) : (idx += 1) {}
    if (idx >= text.len or (text[idx] != '\'' and text[idx] != '"')) return null;
    const quote = text[idx];
    idx += 1;
    const value_start = idx;
    while (idx < text.len and text[idx] != quote) : (idx += 1) {}
    if (idx >= text.len) return null;
    const value = text[value_start..idx];
    if (std.mem.eql(u8, value, "import")) return .import;
    if (std.mem.eql(u8, value, "require")) return .require;
    return null;
}

fn reportMissingReferencePathDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    options: CompileOptions,
) CompileError!void {
    if (std.mem.indexOf(u8, source, "<reference") == null or
        std.mem.indexOf(u8, source, "path") == null)
    {
        return;
    }
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line_without_cr = std.mem.trim(u8, raw_line, "\r");
        defer offset += raw_line.len + 1;
        var leading: usize = 0;
        while (leading < line_without_cr.len and
            (line_without_cr[leading] == ' ' or line_without_cr[leading] == '\t')) : (leading += 1)
        {}
        const line = line_without_cr[leading..];
        if (!std.mem.startsWith(u8, line, "///")) continue;
        const ref_rel = std.mem.indexOf(u8, line, "<reference") orelse continue;
        const path_rel = std.mem.indexOf(u8, line[ref_rel..], "path") orelse continue;
        var idx = ref_rel + path_rel + "path".len;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len or line[idx] != '=') continue;
        idx += 1;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len or (line[idx] != '\'' and line[idx] != '"')) continue;
        const quote = line[idx];
        idx += 1;
        const path_start = idx;
        while (idx < line.len and line[idx] != quote) : (idx += 1) {}
        if (idx >= line.len) continue;
        const path = line[path_start..idx];
        if (path.len == 0) continue;
        if (isHarnessProvidedReferencePath(path) or virtualReferencePathExists(source, path)) continue;
        if (try knownReferencePathExists(gpa, options, path)) continue;

        if (!referencePathHasExtension(path)) {
            if (try referencePathExistsWithSupportedExtension(gpa, io, path)) continue;
            const normalized = try normalizeReferencePathForDiagnostic(gpa, path);
            defer gpa.free(normalized);
            const message = try std.fmt.allocPrint(
                gpa,
                "Could not resolve the path '{s}' with the extensions: {s}.",
                .{ normalized, ts_reference_supported_extensions_display },
            );
            defer gpa.free(message);
            try appendDriverDiagnostic(
                gpa,
                c,
                @intCast(offset + leading + path_start),
                6231,
                message,
            );
            continue;
        }

        std.Io.Dir.cwd().access(io, path, .{}) catch {
            // tsc normalizes backslashes to forward slashes when
            // rendering TS6053 paths (Windows-style separators in the
            // `<reference path='..\\compiler\\io.ts'/>` source become
            // `../compiler/io.ts` in the diagnostic prose). Mirror that
            // here so fixtures like `parserharness.ts` match upstream.
            const normalized = try normalizeReferencePathForDiagnostic(gpa, path);
            defer gpa.free(normalized);
            const message = try std.fmt.allocPrint(gpa, "File '{s}' not found.", .{normalized});
            defer gpa.free(message);
            try appendDriverDiagnostic(
                gpa,
                c,
                @intCast(offset + leading + path_start),
                6053,
                message,
            );
        };
    }
}

fn knownReferencePathExists(
    gpa: std.mem.Allocator,
    options: CompileOptions,
    path: []const u8,
) CompileError!bool {
    if (options.known_reference_paths.len == 0) return false;
    const candidate = blk: {
        if (std.fs.path.isAbsolute(path)) {
            break :blk std.fs.path.resolvePosix(gpa, &.{path}) catch return error.OutOfMemory;
        }
        if (std.fs.path.dirname(options.importer_path)) |dir| {
            break :blk std.fs.path.resolvePosix(gpa, &.{ dir, path }) catch return error.OutOfMemory;
        }
        break :blk std.fs.path.resolvePosix(gpa, &.{path}) catch return error.OutOfMemory;
    };
    defer gpa.free(candidate);
    for (options.known_reference_paths) |known| {
        if (if (options.use_case_sensitive_file_names)
            std.mem.eql(u8, known, candidate)
        else
            std.ascii.eqlIgnoreCase(known, candidate)) return true;
    }
    return false;
}

fn reportMissingReferenceTypesDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    options: CompileOptions,
) CompileError!void {
    if (options.skip_lib_check and options.is_declaration_file) return;
    if (std.mem.indexOf(u8, source, "<reference") == null or
        std.mem.indexOf(u8, source, "types") == null)
    {
        return;
    }
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line_without_cr = std.mem.trim(u8, raw_line, "\r");
        defer offset += raw_line.len + 1;
        var leading: usize = 0;
        while (leading < line_without_cr.len and
            (line_without_cr[leading] == ' ' or line_without_cr[leading] == '\t')) : (leading += 1)
        {}
        const line = line_without_cr[leading..];
        if (!std.mem.startsWith(u8, line, "///")) continue;
        const ref_rel = std.mem.indexOf(u8, line, "<reference") orelse continue;
        const types_rel = std.mem.indexOf(u8, line[ref_rel..], "types") orelse continue;
        var idx = ref_rel + types_rel + "types".len;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len or line[idx] != '=') continue;
        idx += 1;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len or (line[idx] != '\'' and line[idx] != '"')) continue;
        const quote = line[idx];
        idx += 1;
        const types_start = idx;
        while (idx < line.len and line[idx] != quote) : (idx += 1) {}
        if (idx >= line.len) continue;
        const name = line[types_start..idx];
        if (name.len == 0) continue;
        if (knownTypeReferenceName(options, name)) continue;
        if (try referenceTypesDirectiveExists(gpa, io, source, name)) continue;
        const pos = offset + leading + types_start;
        if (diagnosticLineHasTsIgnore(source, pos)) continue;

        const message = try std.fmt.allocPrint(gpa, "Cannot find type definition file for '{s}'.", .{name});
        defer gpa.free(message);
        try appendDriverDiagnostic(
            gpa,
            c,
            @intCast(pos),
            2688,
            message,
        );
    }
}

fn reportMissingCompilerTypeReferenceDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    options: CompileOptions,
) CompileError!void {
    if (options.compiler_type_reference_names.len == 0) return;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    for (options.compiler_type_reference_names) |name| {
        if (name.len == 0 or std.mem.eql(u8, name, "*") or knownTypeReferenceName(options, name)) continue;
        if (try compilerTypeReferenceExists(gpa, io, source, name)) continue;
        const message = try std.fmt.allocPrint(gpa, "Cannot find type definition file for '{s}'.", .{name});
        try c.diagnostics.append(gpa, .{
            .phase = .bind,
            .pos = 0,
            .line = 1,
            .code = 2688,
            .is_global = true,
            .message = message,
        });
        c.has_errors = true;
    }
}

fn compilerTypeReferenceExists(
    gpa: std.mem.Allocator,
    io: std.Io,
    source: []const u8,
    name: []const u8,
) CompileError!bool {
    if (sourceDirectiveValue(source, "typeRoots")) |raw_roots| {
        var roots = std.mem.splitScalar(u8, raw_roots, ',');
        while (roots.next()) |raw_root| {
            const root = trimReferenceRoot(raw_root);
            if (root.len == 0) continue;
            if (try virtualReferenceTypesRootExists(gpa, source, root, name)) return true;
            if (try physicalReferenceTypesRootExists(gpa, io, root, name)) return true;
        }
        return false;
    }
    return try referenceTypesDirectiveExists(gpa, io, source, name);
}

fn knownTypeReferenceName(options: CompileOptions, name: []const u8) bool {
    for (options.known_type_reference_names) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

const ts_reference_supported_extensions = [_][]const u8{ ".ts", ".tsx", ".d.ts", ".cts", ".d.cts", ".mts", ".d.mts" };
const ts_reference_supported_extensions_display = "'.ts', '.tsx', '.d.ts', '.cts', '.d.cts', '.mts', '.d.mts'";

fn referencePathHasExtension(path: []const u8) bool {
    var i = path.len;
    while (i > 0) {
        i -= 1;
        switch (path[i]) {
            '.' => return true,
            '/', '\\' => return false,
            else => {},
        }
    }
    return false;
}

fn referencePathExistsWithSupportedExtension(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) CompileError!bool {
    for (ts_reference_supported_extensions) |extension| {
        const candidate = try std.fmt.allocPrint(gpa, "{s}{s}", .{ path, extension });
        defer gpa.free(candidate);
        std.Io.Dir.cwd().access(io, candidate, .{}) catch continue;
        return true;
    }
    return false;
}

fn referenceTypesDirectiveExists(
    gpa: std.mem.Allocator,
    io: std.Io,
    source: []const u8,
    name: []const u8,
) CompileError!bool {
    if (try virtualReferenceTypesDirectiveExists(gpa, source, name)) return true;
    if (try physicalReferenceTypesDirectiveExists(gpa, io, source, name)) return true;
    return false;
}

fn physicalReferenceTypesDirectiveExists(
    gpa: std.mem.Allocator,
    io: std.Io,
    source: []const u8,
    name: []const u8,
) CompileError!bool {
    if (sourceDirectiveValue(source, "typeRoots")) |raw_roots| {
        var roots = std.mem.splitScalar(u8, raw_roots, ',');
        while (roots.next()) |raw_root| {
            const root = trimReferenceRoot(raw_root);
            if (root.len == 0) continue;
            if (try physicalReferenceTypesRootExists(gpa, io, root, name)) return true;
        }
        // Fall through — see the virtual variant: typeRoots misses
        // still resolve via @types and the secondary package lookup.
    }
    const package_name = referenceTypePackageName(name);
    const subpath = referenceTypeSubpath(name, package_name);
    const types_pkg = try atTypesPackageName(gpa, package_name);
    defer gpa.free(types_pkg);
    const candidate = try std.fmt.allocPrint(gpa, "node_modules/@types/{s}{s}", .{ types_pkg, subpath });
    defer gpa.free(candidate);
    if (try physicalReferenceTypesPackageExists(gpa, io, candidate)) return true;
    const secondary = try std.fmt.allocPrint(gpa, "node_modules/{s}{s}", .{ package_name, subpath });
    defer gpa.free(secondary);
    return try physicalReferenceTypesPackageExists(gpa, io, secondary);
}

fn physicalReferenceTypesRootExists(
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    name: []const u8,
) CompileError!bool {
    const package_name = referenceTypePackageName(name);
    const subpath = referenceTypeSubpath(name, package_name);
    const package_dir = if (referenceRootIsAtTypes(root)) blk: {
        const types_pkg = try atTypesPackageName(gpa, package_name);
        defer gpa.free(types_pkg);
        break :blk try std.fmt.allocPrint(gpa, "{s}/{s}{s}", .{ root, types_pkg, subpath });
    } else try std.fmt.allocPrint(gpa, "{s}/{s}", .{ root, name });
    defer gpa.free(package_dir);
    return try physicalReferenceTypesPackageExists(gpa, io, package_dir);
}

fn physicalReferenceTypesPackageExists(
    gpa: std.mem.Allocator,
    io: std.Io,
    package_dir: []const u8,
) CompileError!bool {
    const direct = try std.fmt.allocPrint(gpa, "{s}.d.ts", .{package_dir});
    defer gpa.free(direct);
    if (std.Io.Dir.cwd().access(io, direct, .{})) return true else |_| {}
    const index = try std.fmt.allocPrint(gpa, "{s}/index.d.ts", .{package_dir});
    defer gpa.free(index);
    if (std.Io.Dir.cwd().access(io, index, .{})) return true else |_| {}
    return false;
}

fn virtualReferenceTypesDirectiveExists(
    gpa: std.mem.Allocator,
    source: []const u8,
    name: []const u8,
) CompileError!bool {
    if (sourceDirectiveValue(source, "typeRoots")) |raw_roots| {
        var roots = std.mem.splitScalar(u8, raw_roots, ',');
        while (roots.next()) |raw_root| {
            const root = trimReferenceRoot(raw_root);
            if (root.len == 0) continue;
            if (try virtualReferenceTypesRootExists(gpa, source, root, name)) return true;
        }
        // A typeRoots miss is not final: tsc still resolves the
        // reference through node_modules/@types and the secondary
        // node_modules/<name> lookup (library-reference-scoped-packages
        // resolves '@beep/boop' from node_modules/@types/beep__boop
        // despite `@typeRoots: types`).
    }
    const package_name = referenceTypePackageName(name);
    const subpath = referenceTypeSubpath(name, package_name);
    const types_pkg = try atTypesPackageName(gpa, name);
    defer gpa.free(types_pkg);
    const needle = try std.fmt.allocPrint(gpa, "node_modules/@types/{s}/", .{types_pkg});
    defer gpa.free(needle);
    if (virtualSourceHasTypePackage(source, needle, subpath)) return true;
    // Secondary lookup: a plain `node_modules/<name>/` package carrying
    // its own .d.ts (index.d.ts or a package.json-designated file)
    // satisfies `/// <reference types=...>` — library-reference-3/7/11/12.
    const secondary = try std.fmt.allocPrint(gpa, "node_modules/{s}/", .{package_name});
    defer gpa.free(secondary);
    return virtualSourceHasTypePackage(source, secondary, subpath);
}

fn virtualReferenceTypesRootExists(
    gpa: std.mem.Allocator,
    source: []const u8,
    root: []const u8,
    name: []const u8,
) CompileError!bool {
    const package_name = referenceTypePackageName(name);
    const subpath = referenceTypeSubpath(name, package_name);
    const needle = if (referenceRootIsAtTypes(root)) blk: {
        const types_pkg = try atTypesPackageName(gpa, package_name);
        defer gpa.free(types_pkg);
        break :blk try std.fmt.allocPrint(gpa, "{s}/{s}/", .{ root, types_pkg });
    } else try std.fmt.allocPrint(gpa, "{s}/{s}/", .{ root, package_name });
    defer gpa.free(needle);
    return virtualSourceHasTypePackage(source, needle, subpath);
}

fn virtualSourceHasTypePackage(source: []const u8, needle: []const u8, subpath: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const marker = std.mem.indexOf(u8, line, "@filename:") orelse
            (std.mem.indexOf(u8, line, "@Filename:") orelse continue);
        var path = std.mem.trim(u8, line[marker + "@filename:".len ..], " \t\r");
        while (std.mem.startsWith(u8, path, "/")) path = path[1..];
        const pos = std.mem.indexOf(u8, path, needle) orelse continue;
        const rest = path[pos + needle.len ..];
        if (referenceTypePackageRestMatches(rest, subpath)) return true;
    }
    return false;
}

fn referenceTypePackageRestMatches(rest: []const u8, subpath: []const u8) bool {
    if (std.mem.eql(u8, rest, "package.json")) return false;
    if (subpath.len == 0) return std.mem.endsWith(u8, rest, ".d.ts");
    const want_direct = if (std.mem.startsWith(u8, subpath, "/")) subpath[1..] else subpath;
    if (std.mem.eql(u8, rest, want_direct)) return std.mem.endsWith(u8, rest, ".d.ts");
    if (!std.mem.startsWith(u8, rest, want_direct)) return false;
    const tail = rest[want_direct.len..];
    return std.mem.eql(u8, tail, "/index.d.ts") or std.mem.eql(u8, tail, ".d.ts");
}

fn sourceDirectiveValue(source: []const u8, directive_name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (!std.mem.startsWith(u8, line, "//")) break;
        const at = std.mem.indexOfScalar(u8, line, '@') orelse continue;
        var rest = line[at + 1 ..];
        if (!std.mem.startsWith(u8, rest, directive_name)) continue;
        rest = rest[directive_name.len..];
        if (rest.len > 0 and rest[0] != ':' and rest[0] != ' ' and rest[0] != '\t' and rest[0] != '\r') continue;
        return std.mem.trim(u8, rest, " \t\r:");
    }
    return null;
}

fn trimReferenceRoot(raw: []const u8) []const u8 {
    var root = std.mem.trim(u8, raw, " \t\r");
    while (std.mem.startsWith(u8, root, "/")) root = root[1..];
    while (std.mem.startsWith(u8, root, "./")) root = root[2..];
    while (root.len > 0 and root[root.len - 1] == '/') root = root[0 .. root.len - 1];
    return root;
}

fn referenceRootIsAtTypes(root: []const u8) bool {
    return std.mem.endsWith(u8, root, "/node_modules/@types") or
        std.mem.eql(u8, root, "node_modules/@types");
}

fn referenceTypePackageName(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "@")) {
        const slash = std.mem.indexOfScalar(u8, name[1..], '/') orelse return name;
        const end = 1 + slash + 1;
        if (std.mem.indexOfScalar(u8, name[end..], '/')) |sub_slash| return name[0 .. end + sub_slash];
        return name;
    }
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return name;
    return name[0..slash];
}

fn referenceTypeSubpath(name: []const u8, package_name: []const u8) []const u8 {
    if (package_name.len >= name.len) return "";
    return name[package_name.len..];
}

fn atTypesPackageName(gpa: std.mem.Allocator, name: []const u8) CompileError![]u8 {
    if (std.mem.startsWith(u8, name, "@types/")) return gpa.dupe(u8, name["@types/".len..]);
    if (std.mem.startsWith(u8, name, "@")) {
        const slash = std.mem.indexOfScalar(u8, name[1..], '/') orelse return gpa.dupe(u8, name);
        const scope = name[1 .. 1 + slash];
        const tail_start = 1 + slash + 1;
        const tail_end = if (std.mem.indexOfScalar(u8, name[tail_start..], '/')) |sub_slash|
            tail_start + sub_slash
        else
            name.len;
        const tail = name[tail_start..tail_end];
        return std.fmt.allocPrint(gpa, "{s}__{s}", .{ scope, tail });
    }
    return gpa.dupe(u8, name);
}

fn normalizeReferencePathForDiagnostic(gpa: std.mem.Allocator, path: []const u8) CompileError![]u8 {
    const normalized = try gpa.alloc(u8, path.len);
    for (path, 0..) |ch, i| normalized[i] = if (ch == '\\') '/' else ch;
    return normalized;
}

/// Normalize a reference/section path for self-reference comparison:
/// strip leading `./` and `/` segments so `./a.ts`, `/a.ts`, and
/// `a.ts` all compare equal, matching how the harness anchors virtual
/// section names.
fn normalizeReferencePath(path: []const u8) []const u8 {
    var p = std.mem.trim(u8, path, " \t\r");
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    while (std.mem.startsWith(u8, p, "/")) p = p[1..];
    return p;
}

/// TS1006 "A file cannot have a reference to itself." — emitted when a
/// triple-slash `/// <reference path="X" />` directive resolves to the
/// same file that contains it. tsc's `processReferencedFiles` raises
/// this whenever the referenced file name equals the containing source
/// file's own name.
///
/// In Home's single-source harness model the "containing file" is the
/// enclosing `@filename:` section (multi-file fixtures) or, absent any
/// section, the compilation's `importer_path`. A reference path that
/// matches that name is a self-reference.
fn reportSelfReferencePathDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    options: CompileOptions,
) CompileError!void {
    if (std.mem.indexOf(u8, source, "<reference") == null or
        std.mem.indexOf(u8, source, "path") == null)
    {
        return;
    }

    var current_section: []const u8 = normalizeReferencePath(options.importer_path);
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line_without_cr = std.mem.trim(u8, raw_line, "\r");
        defer offset += raw_line.len + 1;

        // Track the active virtual-file section so the comparison
        // anchors at the file that physically contains the directive.
        if (std.mem.indexOf(u8, line_without_cr, "@filename:") orelse
            std.mem.indexOf(u8, line_without_cr, "@Filename:")) |marker|
        {
            const value = std.mem.trim(u8, line_without_cr[marker + "@filename:".len ..], " \t\r/*");
            current_section = normalizeReferencePath(value);
            continue;
        }
        if (current_section.len == 0) continue;

        var leading: usize = 0;
        while (leading < line_without_cr.len and
            (line_without_cr[leading] == ' ' or line_without_cr[leading] == '\t')) : (leading += 1)
        {}
        const line = line_without_cr[leading..];
        if (!std.mem.startsWith(u8, line, "///")) continue;
        const ref_rel = std.mem.indexOf(u8, line, "<reference") orelse continue;
        const path_rel = std.mem.indexOf(u8, line[ref_rel..], "path") orelse continue;
        var idx = ref_rel + path_rel + "path".len;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len or line[idx] != '=') continue;
        idx += 1;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (idx >= line.len or (line[idx] != '\'' and line[idx] != '"')) continue;
        const quote = line[idx];
        idx += 1;
        const path_start = idx;
        while (idx < line.len and line[idx] != quote) : (idx += 1) {}
        if (idx >= line.len) continue;
        const path = line[path_start..idx];
        if (path.len == 0) continue;

        // The reference is relative to the containing file's directory, so
        // `sub/index.d.ts` inside `index.d.ts` names a different file.
        const resolved = try std.fs.path.resolvePosix(gpa, &.{ std.fs.path.dirname(current_section) orelse "", path });
        defer gpa.free(resolved);
        if (std.mem.eql(u8, normalizeReferencePath(resolved), current_section)) {
            try appendDriverDiagnostic(
                gpa,
                c,
                @intCast(offset + leading + path_start),
                1006,
                "A file cannot have a reference to itself.",
            );
        }
    }
}

fn reportInvalidReferenceDirectiveSyntaxDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
) CompileError!void {
    if (std.mem.indexOf(u8, source, "<reference") == null) return;

    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line_without_cr = std.mem.trim(u8, raw_line, "\r");
        defer offset += raw_line.len + 1;

        var leading: usize = 0;
        while (leading < line_without_cr.len and
            (line_without_cr[leading] == ' ' or line_without_cr[leading] == '\t')) : (leading += 1)
        {}
        const line = line_without_cr[leading..];
        if (!std.mem.startsWith(u8, line, "///")) continue;

        var idx: usize = 3;
        while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
        if (!std.mem.startsWith(u8, line[idx..], "<reference")) continue;

        if (!isValidReferenceDirectiveElement(line[idx..])) {
            try c.diagnostics.append(gpa, .{
                .phase = .bind,
                .pos = @intCast(offset + leading),
                .line = 0,
                .code = 1084,
                .message = try gpa.dupe(u8, "Invalid 'reference' directive syntax."),
            });
            c.has_errors = true;
        } else if (invalidReferenceResolutionModeValuePos(line[idx..])) |rel_pos| {
            try appendDriverDiagnostic(
                gpa,
                c,
                @intCast(offset + leading + idx + rel_pos),
                1453,
                "`resolution-mode` should be either `require` or `import`.",
            );
        }
    }
}

fn invalidReferenceResolutionModeValuePos(text: []const u8) ?usize {
    const gt = std.mem.indexOfScalar(u8, text, '>') orelse return null;
    const element = text[0 .. gt + 1];
    var body = std.mem.trim(u8, element["<reference".len .. element.len - 1], " \t\r");
    if (body.len == 0 or body[body.len - 1] != '/') return null;
    const body_offset = std.mem.indexOf(u8, element, body) orelse return null;
    body = std.mem.trim(u8, body[0 .. body.len - 1], " \t\r");

    var idx: usize = 0;
    var has_types = false;
    var resolution_mode_value: ?[]const u8 = null;
    var resolution_mode_value_pos: usize = 0;
    while (idx < body.len) {
        while (idx < body.len and (body[idx] == ' ' or body[idx] == '\t')) : (idx += 1) {}
        if (idx >= body.len) break;
        const name_start = idx;
        while (idx < body.len and isReferenceDirectiveAttributeNameChar(body[idx])) : (idx += 1) {}
        if (idx == name_start) return null;
        const name = body[name_start..idx];
        while (idx < body.len and (body[idx] == ' ' or body[idx] == '\t')) : (idx += 1) {}
        if (idx >= body.len or body[idx] != '=') return null;
        idx += 1;
        while (idx < body.len and (body[idx] == ' ' or body[idx] == '\t')) : (idx += 1) {}
        if (idx >= body.len or (body[idx] != '"' and body[idx] != '\'')) return null;
        const quote = body[idx];
        idx += 1;
        const value_start = idx;
        while (idx < body.len and body[idx] != quote) : (idx += 1) {}
        if (idx >= body.len) return null;
        const value = body[value_start..idx];
        idx += 1;

        if (std.mem.eql(u8, name, "types")) has_types = true;
        if (std.mem.eql(u8, name, "resolution-mode")) {
            resolution_mode_value = value;
            resolution_mode_value_pos = body_offset + value_start;
        }
    }
    const mode = resolution_mode_value orelse return null;
    if (!has_types) return null;
    if (std.mem.eql(u8, mode, "import") or std.mem.eql(u8, mode, "require")) return null;
    return resolution_mode_value_pos;
}

fn isValidReferenceDirectiveElement(text: []const u8) bool {
    const gt = std.mem.indexOfScalar(u8, text, '>') orelse return false;
    const element = text[0 .. gt + 1];
    if (!std.mem.startsWith(u8, element, "<reference")) return false;
    if (element.len < "<reference".len + 2 or element[element.len - 1] != '>') return false;

    var body = std.mem.trim(u8, element["<reference".len .. element.len - 1], " \t\r");
    if (body.len == 0 or body[body.len - 1] != '/') return false;
    body = std.mem.trim(u8, body[0 .. body.len - 1], " \t\r");
    if (body.len == 0) return false;

    var idx: usize = 0;
    var saw_attr = false;
    while (idx < body.len) {
        while (idx < body.len and (body[idx] == ' ' or body[idx] == '\t')) : (idx += 1) {}
        if (idx >= body.len) break;

        const name_start = idx;
        while (idx < body.len and isReferenceDirectiveAttributeNameChar(body[idx])) : (idx += 1) {}
        if (idx == name_start) return false;
        while (idx < body.len and (body[idx] == ' ' or body[idx] == '\t')) : (idx += 1) {}
        if (idx >= body.len or body[idx] != '=') return false;
        idx += 1;
        while (idx < body.len and (body[idx] == ' ' or body[idx] == '\t')) : (idx += 1) {}
        if (idx >= body.len or (body[idx] != '"' and body[idx] != '\'')) return false;
        const quote = body[idx];
        idx += 1;
        while (idx < body.len and body[idx] != quote) : (idx += 1) {}
        if (idx >= body.len) return false;
        idx += 1;
        saw_attr = true;
    }
    return saw_attr;
}

fn isReferenceDirectiveAttributeNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-';
}

fn isHarnessProvidedReferencePath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/.lib/");
}

fn virtualReferencePathExists(source: []const u8, path: []const u8) bool {
    if (std.mem.indexOf(u8, source, "@filename:") == null and
        std.mem.indexOf(u8, source, "@Filename:") == null)
    {
        return false;
    }
    var normalized_path = path;
    while (std.mem.startsWith(u8, normalized_path, "./")) normalized_path = normalized_path[2..];
    while (std.mem.startsWith(u8, normalized_path, "/")) normalized_path = normalized_path[1..];
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const marker = std.mem.indexOf(u8, line, "@filename:") orelse
            (std.mem.indexOf(u8, line, "@Filename:") orelse continue);
        var virtual_path = std.mem.trim(u8, line[marker + "@filename:".len ..], " \t\r");
        while (std.mem.startsWith(u8, virtual_path, "./")) virtual_path = virtual_path[2..];
        while (std.mem.startsWith(u8, virtual_path, "/")) virtual_path = virtual_path[1..];
        if (std.mem.eql(u8, virtual_path, normalized_path)) return true;
        if (std.mem.lastIndexOfScalar(u8, virtual_path, '/')) |slash| {
            if (std.mem.eql(u8, virtual_path[slash + 1 ..], normalized_path)) return true;
        }
    }
    return false;
}

fn sourceMayContainAtDirective(source: []const u8, name: []const u8, case_sensitive: bool) bool {
    if (name.len == 0) return std.mem.indexOfScalar(u8, source, '@') != null;
    const first_lower = std.ascii.toLower(name[0]);
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, pos, '@')) |at| {
        const start = at + 1;
        if (start + name.len <= source.len) {
            const c0 = source[start];
            const first_ok = if (case_sensitive) c0 == name[0] else std.ascii.toLower(c0) == first_lower;
            if (first_ok) {
                const slice = source[start .. start + name.len];
                const match = if (case_sensitive)
                    std.mem.eql(u8, slice, name)
                else
                    std.ascii.eqlIgnoreCase(slice, name);
                if (match) return true;
            }
        }
        pos = start;
    }
    return false;
}

fn directiveValue(source: []const u8, name: []const u8) ?[]const u8 {
    if (!sourceMayContainAtDirective(source, name, true)) return null;
    var lines: DirectiveLines = .{ .source = source };
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r/*");
        if (!std.mem.startsWith(u8, line, "@")) continue;
        const rest = line[1..];
        if (!std.mem.startsWith(u8, rest, name)) continue;
        var value = std.mem.trim(u8, rest[name.len..], " \t:");
        if (std.mem.indexOfAny(u8, value, " \t*/\r")) |end| value = value[0..end];
        return value;
    }
    return null;
}

fn compilerOptionDirectiveValue(source: []const u8, name: []const u8) ?[]const u8 {
    if (!sourceMayContainAtDirective(source, name, false)) return null;
    var lines: DirectiveLines = .{ .source = source };
    while (lines.next()) |line_raw| {
        const marker = directiveValueStart(line_raw, name) orelse continue;
        var value = std.mem.trim(u8, marker, " \t:");
        if (std.mem.indexOf(u8, value, "*/")) |end| {
            value = value[0..end];
        }
        value = std.mem.trim(u8, value, " \t\r");
        if (value.len == 0) return null;
        return value;
    }
    return null;
}

fn sourceHasJsxCompilerOptionDirective(source: []const u8) bool {
    if (!sourceMayContainAtDirective(source, "jsx", false)) return false;
    var lines: DirectiveLines = .{ .source = source };
    while (lines.next()) |line_raw| {
        const marker = directiveValueStart(line_raw, "jsx") orelse continue;
        const trimmed = std.mem.trim(u8, marker, " \t");
        if (std.mem.startsWith(u8, trimmed, ":")) return true;
    }
    return false;
}

fn jsxOptionPresent(source: []const u8, options: CompileOptions) bool {
    if (options.jsx_option_present) return true;
    if (options.pub_tsconfig) |cfg| {
        if (cfg.compiler_options.jsx != null) return true;
    }
    return sourceHasJsxCompilerOptionDirective(source);
}

fn hasJsxSyntax(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "<>") != null or
        std.mem.indexOf(u8, source, "</") != null or
        std.mem.indexOf(u8, source, "/>") != null;
}

fn hasJsxFragmentSyntax(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "<>") != null;
}

fn firstJsxNodePosition(hir: *const Hir) u32 {
    var first: ?u32 = null;
    var node: NodeId = 0;
    while (node < hir.nodeCount()) : (node += 1) {
        switch (hir.kindOf(node)) {
            .jsx_element, .jsx_self_closing, .jsx_fragment => {
                const pos = hir.spanOf(node).start;
                if (first == null or pos < first.?) first = pos;
            },
            else => {},
        }
    }
    return first orelse 0;
}

fn jsxTransformEnabled(source: []const u8, options: CompileOptions) bool {
    // A `@jsx:` source directive (conformance fixtures) selects the JSX mode
    // directly and wins over tsconfig/emit defaults, mirroring
    // `jsxFragmentFactoryScopeRequired`. tsgo `GetJSXTransformEnabled` is
    // true only for `react`, `react-jsx`, and `react-jsxdev`; `preserve`
    // and `react-native` keep the syntax untransformed.
    if (compilerOptionDirectiveValue(source, "jsx")) |mode| {
        return std.mem.eql(u8, mode, "react") or
            std.mem.eql(u8, mode, "react-jsx") or
            std.mem.eql(u8, mode, "react-jsxdev");
    }
    if (options.pub_tsconfig) |cfg| {
        if (cfg.compiler_options.jsx) |jsx| {
            return switch (jsx) {
                .react, .react_jsx, .react_jsxdev => true,
                .preserve, .react_native => false,
            };
        }
    }
    if (!options.jsx_option_present) return false;
    return switch (options.emit.jsx_runtime) {
        .classic, .automatic, .automatic_dev => true,
        .preserve => false,
    };
}

fn jsxFactoryCompilerOptionPresent(source: []const u8, options: CompileOptions) bool {
    if (compilerOptionDirectiveValue(source, "jsxFactory") != null) return true;
    if (options.pub_tsconfig) |cfg| return cfg.compiler_options.jsx_factory != null;
    return !std.mem.eql(u8, options.emit.jsx_factory, "React.createElement");
}

fn jsxFragmentFactoryCompilerOptionPresent(source: []const u8, options: CompileOptions) bool {
    if (compilerOptionDirectiveValue(source, "jsxFragmentFactory") != null) return true;
    if (options.pub_tsconfig) |cfg| return cfg.compiler_options.jsx_fragment_factory != null;
    return !std.mem.eql(u8, options.emit.jsx_fragment_factory, "React.Fragment");
}

fn jsxFragmentFactoryScopeRequired(source: []const u8, options: CompileOptions) bool {
    const fragment_factory = compilerOptionDirectiveValue(source, "jsxFragmentFactory") orelse options.emit.jsx_fragment_factory;
    if (std.mem.eql(u8, fragment_factory, "null")) return false;
    // A `@jsx:` source directive (conformance fixtures) selects the runtime
    // directly and wins over the resolved emit runtime. Only the CLASSIC
    // runtime (`react`) lowers `<>` to `<factory>.Fragment`, so only it needs
    // the fragment factory in scope (TS2879). The automatic runtimes
    // (`react-jsx`/`react-jsxdev`) auto-import the fragment from the JSX
    // runtime, and `preserve`/`react-native` emit no factory call.
    if (compilerOptionDirectiveValue(source, "jsx")) |mode| {
        return std.mem.eql(u8, mode, "react");
    }
    const pragmas = ts_emit.parseJsxPragmas(source);
    const effective_rt = ts_emit.effectiveJsxRuntime(options.emit.jsx_runtime, pragmas);
    if (effective_rt == .automatic or effective_rt == .automatic_dev) return false;
    return effective_rt == .classic or jsxFragmentFactoryCompilerOptionPresent(source, options);
}

fn sourceMentionsIdentifierOutsideComments(source: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    var i: usize = 0;
    var in_block_comment = false;
    while (i < source.len) {
        if (in_block_comment) {
            if (i + 1 < source.len and source[i] == '*' and source[i + 1] == '/') {
                in_block_comment = false;
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        if (i + 1 < source.len and source[i] == '/' and source[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, source, i + 2, '\n') orelse source.len;
            continue;
        }
        if (i + 1 < source.len and source[i] == '/' and source[i + 1] == '*') {
            in_block_comment = true;
            i += 2;
            continue;
        }
        if (i + name.len <= source.len and std.mem.eql(u8, source[i .. i + name.len], name)) {
            const before_ok = i == 0 or !isIdentifierContinue(source[i - 1]);
            const after = i + name.len;
            const after_ok = after == source.len or !isIdentifierContinue(source[after]);
            if (before_ok and after_ok) return true;
        }
        i += 1;
    }
    return false;
}

fn sourceHasReactJsxReference(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "/.lib/react") != null;
}

fn classicJsxScopeName(source: []const u8, options: CompileOptions) []const u8 {
    if (compilerOptionDirectiveValue(source, "reactNamespace")) |name| return name;
    if (options.react_namespace) |name| return name;
    if (options.pub_tsconfig) |cfg| {
        if (cfg.compiler_options.react_namespace) |name| return name;
    }
    return "React";
}

fn appendJsxDirectiveDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    options: CompileOptions,
) CompileError!void {
    if (!options.is_tsx or !hasJsxSyntax(source)) return;
    const pragmas = ts_emit.parseJsxPragmas(source);
    const has_fragment = hasJsxFragmentSyntax(source);
    const has_jsx_frag_pragma = pragmas.jsx_fragment_factory != null or
        directiveValue(source, "jsxFrag") != null or
        directiveValue(source, "jsxfrag") != null;
    const jsx_option_mode = if (sourceHasJsxCompilerOptionDirective(source)) compilerOptionDirectiveValue(source, "jsx") else null;
    const jsx_import_source = pragmas.jsx_import_source orelse compilerOptionDirectiveValue(source, "jsxImportSource");
    const effective_rt: ts_emit.JsxRuntime = if (jsx_option_mode) |mode| blk: {
        if (std.mem.startsWith(u8, mode, "react-jsxdev")) break :blk .automatic_dev;
        if (std.mem.startsWith(u8, mode, "react-jsx")) break :blk .automatic;
        if (std.mem.eql(u8, mode, "preserve") or std.mem.eql(u8, mode, "react-native")) break :blk .preserve;
        break :blk .classic;
    } else ts_emit.effectiveJsxRuntime(options.emit.jsx_runtime, pragmas);
    const automatic_runtime = effective_rt == .automatic or effective_rt == .automatic_dev;
    if (automatic_runtime) {
        const config_import_source: ?[]const u8 = if (options.pub_tsconfig) |cfg|
            cfg.compiler_options.jsx_import_source
        else
            null;
        const import_source = jsx_import_source orelse config_import_source orelse options.emit.jsx_import_source;
        const automatic_dev = effective_rt == .automatic_dev;
        const suffix = if (automatic_dev) "jsx-dev-runtime" else "jsx-runtime";
        const runtime = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ import_source, suffix });
        defer gpa.free(runtime);
        const containing_file = if (options.importer_path.len > 0) options.importer_path else "/__root__.tsx";
        const runtime_exists = (std.mem.eql(u8, import_source, "react") and sourceHasReactJsxReference(source)) or if (options.external_resolver) |resolver|
            resolver.resolve(runtime, containing_file) != null
        else
            std.mem.indexOf(u8, source, runtime) != null;
        if (!runtime_exists) {
            const msg = try std.fmt.allocPrint(
                gpa,
                "This JSX tag requires the module path '{s}' to exist, but none could be found. Make sure you have types for the appropriate package installed.",
                .{runtime},
            );
            defer gpa.free(msg);
            const pos = firstJsxNodePosition(&c.hir);
            try appendDriverDiagnostic(gpa, c, pos, 2875, msg);
        }
    }

    const jsx_pragma_factory = pragmas.jsx_factory orelse if (jsx_option_mode == null) directiveValue(source, "jsx") else null;
    if (jsx_pragma_factory) |mode| {
        if (!std.mem.eql(u8, mode, "preserve") and
            !std.mem.eql(u8, mode, "react") and
            !std.mem.startsWith(u8, mode, "react-jsx") and
            has_fragment and
            !has_jsx_frag_pragma and
            !sourceHasJsxCompilerOptionDirective(source))
        {
            try appendDriverDiagnostic(gpa, c, 0, 17017, "An @jsxFrag pragma is required when using an @jsx pragma with JSX fragments.");
        }
    }
}

/// True when the effective JSX mode is the classic `react` runtime.
/// tsgo emits TS2874 per opening-like element only under `JsxEmitReact`;
/// the checker resolves the factory scope name per element, so the
/// driver just forwards the mode.
fn jsxClassicRuntime(source: []const u8, options: CompileOptions) bool {
    if (compilerOptionDirectiveValue(source, "jsx")) |mode| {
        return std.mem.eql(u8, mode, "react");
    }
    const pragmas = ts_emit.parseJsxPragmas(source);
    if (options.pub_tsconfig) |cfg| {
        if (cfg.compiler_options.jsx) |jsx| {
            const base: ts_emit.JsxRuntime = switch (jsx) {
                .react => .classic,
                .react_jsx => .automatic,
                .react_jsxdev => .automatic_dev,
                .preserve, .react_native => .preserve,
            };
            return ts_emit.effectiveJsxRuntime(base, pragmas) == .classic;
        }
        return false;
    }
    if (!options.jsx_option_present) return false;
    return ts_emit.effectiveJsxRuntime(options.emit.jsx_runtime, pragmas) == .classic;
}

/// Apply tsconfig.compilerOptions to a CompileOptions. Useful when
/// callers want to derive options from a config file.
pub fn optionsFromConfig(cfg: *const tsconfig_mod.TsConfig) CompileOptions {
    var opts: CompileOptions = .{};
    opts.pub_tsconfig = cfg;
    opts.no_check = cfg.compiler_options.no_check orelse false;
    opts.declaration_emit = cfg.compiler_options.declaration == true or cfg.compiler_options.composite == true;
    opts.home_options = cfg.home_options;
    if (cfg.compiler_options.jsx) |jsx| {
        applyJsxOption(&opts, jsx);
    }
    if (cfg.compiler_options.jsx_factory) |fac| {
        opts.emit.jsx_factory = fac;
    }
    if (cfg.compiler_options.jsx_fragment_factory) |frag| {
        opts.emit.jsx_fragment_factory = frag;
    }
    if (cfg.compiler_options.jsx_import_source) |imp_src| {
        opts.emit.jsx_import_source = imp_src;
    }
    if (cfg.compiler_options.target) |t| {
        applyTargetOption(&opts, t);
    }
    if (cfg.compiler_options.module) |m| {
        applyModuleOption(&opts, m);
    }
    if (cfg.compiler_options.module_resolution) |module_resolution| {
        applyModuleResolutionOption(&opts, module_resolution);
    }
    if (cfg.compiler_options.es_module_interop) |on| {
        opts.emit.es_module_interop = on;
    }
    if (cfg.compiler_options.import_helpers) |on| {
        opts.emit.import_helpers = on;
    }
    if (cfg.compiler_options.no_emit_helpers) |on| {
        opts.emit.no_emit_helpers = on;
    }
    if (cfg.compiler_options.experimental_decorators) |on| {
        opts.experimental_decorators = on;
        opts.emit.experimental_decorators = on;
    }
    if (cfg.compiler_options.emit_decorator_metadata) |on| {
        opts.emit_decorator_metadata = on;
        opts.emit.emit_decorator_metadata = on;
    }
    if (cfg.compiler_options.use_define_for_class_fields) |on| {
        opts.emit.use_define_for_class_fields = on;
        opts.emit.use_define_for_class_fields_explicit = true;
    }
    if (cfg.compiler_options.remove_comments) |on| {
        opts.emit.remove_comments = on;
    }
    if (cfg.compiler_options.preserve_const_enums) |on| {
        opts.emit.preserve_const_enums = on;
    }
    if (cfg.compiler_options.isolated_modules) |on| {
        opts.isolated_modules = on;
        opts.emit.isolated_modules = on;
    }
    if (cfg.compiler_options.allow_importing_ts_extensions) |on| {
        opts.allow_importing_ts_extensions = on;
    }
    if (cfg.compiler_options.module_detection) |md| {
        opts.module_detection = md;
    }
    if (cfg.compiler_options.rewrite_relative_import_extensions) |on| {
        opts.rewrite_relative_import_extensions = on;
        opts.emit.rewrite_relative_import_extensions = on;
    }
    if (cfg.compiler_options.always_strict) |on| {
        opts.always_strict = on;
    }
    if (cfg.compiler_options.react_namespace) |ns| {
        opts.react_namespace = ns;
    }
    if (cfg.compiler_options.skip_lib_check) |on| {
        opts.skip_lib_check = on;
    }
    if (cfg.compiler_options.skip_default_lib_check) |on| {
        opts.skip_default_lib_check = on;
    }
    opts.allow_js = tsconfig_mod.effectiveAllowJs(cfg.compiler_options);
    opts.check_js = cfg.compiler_options.check_js orelse false;
    opts.check_js_disabled = cfg.compiler_options.check_js == false;
    opts.max_node_module_js_depth = cfg.compiler_options.max_node_module_js_depth orelse 0;
    opts.no_emit = cfg.compiler_options.no_emit orelse false;
    opts.no_lib = cfg.compiler_options.no_lib orelse false;
    opts.no_resolve = cfg.compiler_options.no_resolve orelse false;
    opts.force_consistent_casing_in_file_names = cfg.compiler_options.force_consistent_casing_in_file_names orelse true;
    if (cfg.compiler_options.types) |names| {
        opts.compiler_type_reference_names = names;
    }
    return opts;
}

test "driver: config library and resolution gates retain true and false" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |enabled| {
        var config = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
        config.compiler_options.no_lib = enabled;
        config.compiler_options.no_resolve = enabled;
        const options = optionsFromConfig(&config);
        try T.expectEqual(enabled, options.no_lib);
        try T.expectEqual(enabled, options.no_resolve);
    }
}

test "driver: native strict defaults and independent configured overrides" {
    const cases = [_]struct {
        config: []const u8,
        strict: ?bool = null,
        flags: ?StrictFlags = null,
        implicit_any: bool,
        null_assignment: bool,
        unknown_catch: u32,
    }{
        .{ .config = "{}", .implicit_any = true, .null_assignment = true, .unknown_catch = 18046 },
        .{ .config = "{\"compilerOptions\":{\"strict\":false}}", .implicit_any = false, .null_assignment = false, .unknown_catch = 0 },
        .{ .config = "{\"compilerOptions\":{\"strict\":true}}", .implicit_any = true, .null_assignment = true, .unknown_catch = 18046 },
        .{ .config = "{\"compilerOptions\":{\"noImplicitAny\":false}}", .implicit_any = false, .null_assignment = true, .unknown_catch = 18046 },
        .{ .config = "{\"compilerOptions\":{\"strict\":false,\"useUnknownInCatchVariables\":true}}", .implicit_any = false, .null_assignment = false, .unknown_catch = 2339 },
        .{ .config = "{\"compilerOptions\":{\"strictNullChecks\":false,\"useUnknownInCatchVariables\":false}}", .implicit_any = true, .null_assignment = false, .unknown_catch = 0 },
        .{ .config = "{\"compilerOptions\":{\"strict\":true}}", .strict = false, .implicit_any = false, .null_assignment = false, .unknown_catch = 0 },
        .{ .config = "{\"compilerOptions\":{\"strict\":false,\"noImplicitAny\":false}}", .strict = true, .implicit_any = false, .null_assignment = true, .unknown_catch = 18046 },
        .{ .config = "{}", .flags = .{}, .implicit_any = false, .null_assignment = false, .unknown_catch = 0 },
    };
    const source =
        \\export function echo(value) { return value; }
        \\export const text: string = null;
        \\try {} catch (error) { error.message; }
    ;
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        var config = try tsconfig_mod.parseString(T.allocator, arena.allocator(), case.config);
        var options = optionsFromConfig(&config);
        options.no_emit = true;
        options.strict = case.strict;
        options.strict_flags = case.flags;
        var c = try compileSource(T.allocator, source, options);
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        var implicit_any = false;
        var null_assignment = false;
        var unknown_catch: u32 = 0;
        for (c.diagnostics.items) |diagnostic| switch (diagnostic.code) {
            7006 => implicit_any = true,
            2322 => null_assignment = true,
            18046, 2339 => unknown_catch = diagnostic.code,
            else => {},
        };
        try T.expectEqual(case.implicit_any, implicit_any);
        try T.expectEqual(case.null_assignment, null_assignment);
        try T.expectEqual(case.unknown_catch, unknown_catch);
    }
}

/// Resolve strict-family defaults once for every compiler phase. The optional
/// full flag set is already resolved by its caller and retains that contract.
/// TypeScript 7's alwaysStrict default is independent of the strict family.
fn effectiveStrictFlags(options: CompileOptions) StrictFlags {
    var co: tsconfig_mod.CompilerOptions = if (options.pub_tsconfig) |cfg| cfg.compiler_options else .{};
    if (options.strict) |enabled| co.strict = enabled;
    options.strict_overrides.apply(&co);
    var flags: StrictFlags = options.strict_flags orelse .{
        .no_implicit_any = tsconfig_mod.effectiveStrictOption(co, co.no_implicit_any),
        .no_implicit_this = tsconfig_mod.effectiveStrictOption(co, co.no_implicit_this),
        .strict_function_types = tsconfig_mod.effectiveStrictOption(co, co.strict_function_types),
        .strict_bind_call_apply = tsconfig_mod.effectiveStrictOption(co, co.strict_bind_call_apply),
        .strict_builtin_iterator_return = tsconfig_mod.effectiveStrictOption(co, co.strict_builtin_iterator_return),
        .strict_null_checks = tsconfig_mod.effectiveStrictOption(co, co.strict_null_checks),
        .strict_property_initialization = tsconfig_mod.effectiveStrictOption(co, co.strict_property_initialization),
        .use_unknown_in_catch_variables = tsconfig_mod.effectiveStrictOption(co, co.use_unknown_in_catch_variables),
        .no_unused_parameters = co.no_unused_parameters orelse false,
        .no_unused_locals = co.no_unused_locals orelse false,
        .no_unchecked_indexed_access = co.no_unchecked_indexed_access orelse false,
        .exact_optional_property_types = co.exact_optional_property_types orelse false,
        .isolated_modules = co.isolated_modules orelse false,
        .erasable_syntax_only = co.erasable_syntax_only orelse false,
        .verbatim_module_syntax = co.verbatim_module_syntax orelse false,
        .allow_synthetic_default_imports = co.allow_synthetic_default_imports orelse true,
        .no_unchecked_side_effect_imports = co.no_unchecked_side_effect_imports orelse true,
        .allow_arbitrary_extensions = co.allow_arbitrary_extensions orelse false,
        .allow_umd_global_access = co.allow_umd_global_access orelse false,
        .isolated_declarations = co.isolated_declarations orelse false,
        .declaration = options.declaration_emit or (co.declaration orelse false) or (co.composite orelse false),
        .resolve_json_module = effectiveResolveJsonModule(options),
        .no_implicit_override = co.no_implicit_override orelse false,
        .no_property_access_from_index_signature = co.no_property_access_from_index_signature orelse false,
        .no_implicit_returns = co.no_implicit_returns orelse false,
        .no_fallthrough_cases_in_switch = co.no_fallthrough_cases_in_switch orelse false,
        .allow_unreachable_code = co.allow_unreachable_code,
        .allow_unused_labels = co.allow_unused_labels,
        .always_strict = co.always_strict orelse true,
    };
    if (options.verbatim_module_syntax) |value| flags.verbatim_module_syntax = value;
    if (options.isolated_modules) |value| flags.isolated_modules = value;
    if (options.always_strict) flags.always_strict = true;
    if (options.strict_overrides.no_unchecked_side_effect_imports) |value| flags.no_unchecked_side_effect_imports = value;
    if (options.strict_overrides.allow_arbitrary_extensions) |value| flags.allow_arbitrary_extensions = value;
    return flags;
}

test "driver: native strict parsing is independent of strict family" {
    for ([_]?bool{ null, false, true }) |strict| {
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        var cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
        cfg.compiler_options.strict = strict;
        for ([_]bool{ false, true }) |configured| {
            var options: CompileOptions = if (configured) optionsFromConfig(&cfg) else .{};
            options.strict = strict;
            options.no_emit = true;
            var c = try compileSource(T.allocator, "function f(arguments: any) {}", options);
            defer {
                c.deinit();
                T.allocator.destroy(c);
            }
            var count: usize = 0;
            for (c.diagnostics.items) |diagnostic| {
                if (diagnostic.code == 1100) count += 1;
            }
            try T.expectEqual(@as(usize, 1), count);
        }
    }
}

test "driver: native iterator intrinsic retains independent strict override" {
    for ([_]bool{ false, true }) |enabled| {
        var c = try compileSource(T.allocator,
            \\type BuiltinIteratorReturn = intrinsic;
            \\export const value: number = null as any as BuiltinIteratorReturn;
        , .{ .no_emit = true, .strict_overrides = .{ .strict_builtin_iterator_return = enabled } });
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        var mismatch: usize = 0;
        for (c.diagnostics.items) |diagnostic| {
            if (diagnostic.code == 2322) mismatch += 1;
        }
        try T.expectEqual(@as(usize, @intFromBool(enabled)), mismatch);
    }
}

test "driver: native strict binding checks distinguish ambient functions from variables" {
    const Case = struct { source: []const u8, declaration: bool = false, restricted: usize = 0, implementation: usize = 0 };
    for ([_]Case{
        .{ .source = "declare function eval(code: string): any;", .declaration = true },
        .{ .source = "declare var eval: any;", .declaration = true, .restricted = 1 },
        .{ .source = "declare function f(arguments: any): void;", .declaration = true },
        .{ .source = "declare namespace N { function eval(code: string): any; }", .declaration = true },
        .{ .source = "declare function eval(code: string): any;" },
        .{ .source = "declare function eval(code: string) { return code; }", .implementation = 1 },
        .{ .source = "function eval(code: string) { return code; }", .restricted = 1 },
    }) |case| {
        var c = try compileSource(T.allocator, case.source, .{ .no_emit = true, .is_declaration_file = case.declaration });
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        var restricted: usize = 0;
        var implementation: usize = 0;
        for (c.diagnostics.items) |diagnostic| {
            if (diagnostic.code == 1100) restricted += 1;
            if (diagnostic.code == 1183) implementation += 1;
        }
        try T.expectEqual(case.restricted, restricted);
        try T.expectEqual(case.implementation, implementation);
    }
}

fn jsonCompilerOptions(options: CompileOptions, source: []const u8) tsconfig_mod.CompilerOptions {
    var co: tsconfig_mod.CompilerOptions = if (options.pub_tsconfig) |cfg| cfg.compiler_options else .{};
    if (co.module == null) {
        if (tsconfig_mod.Module.fromString(options.module_kind)) |module| co.module = module;
    }
    if (co.module_resolution == null) {
        if (tsconfig_mod.ModuleResolution.fromString(options.module_resolution)) |mode| co.module_resolution = mode;
    }
    if (options.resolve_json_module) |enabled| co.resolve_json_module = enabled;
    if (directiveValue(source, "module")) |name| {
        if (tsconfig_mod.Module.fromString(name)) |module| co.module = module;
    }
    if (directiveValue(source, "moduleResolution")) |name| {
        if (tsconfig_mod.ModuleResolution.fromString(name)) |mode| co.module_resolution = mode;
    }
    if (directiveBool(source, "resolveJsonModule")) |enabled| co.resolve_json_module = enabled;
    return co;
}

pub fn effectiveResolveJsonModule(options: CompileOptions) bool {
    return tsconfig_mod.effectiveResolveJsonModule(jsonCompilerOptions(options, ""));
}

/// Apply one resolved JSX option to every compiler phase that consumes it.
/// CLI and tsconfig callers share this path so parsing, checking, and emit
/// cannot observe different effective modes.
pub fn applyJsxOption(opts: *CompileOptions, jsx: tsconfig_mod.Jsx) void {
    opts.jsx_option_present = true;
    opts.is_tsx = true;
    opts.jsx_preserve_option = jsx == .preserve;
    opts.emit.jsx_runtime = switch (jsx) {
        .react => .classic,
        .react_jsx => .automatic,
        .react_jsxdev => .automatic_dev,
        .preserve, .react_native => .preserve,
    };
}

/// Apply one resolved language target to syntax checks and JavaScript emit.
pub fn applyTargetOption(opts: *CompileOptions, target: tsconfig_mod.Target) void {
    opts.emit.es_target = switch (target) {
        .es3, .es5 => .es5,
        .es2015 => .es2015,
        .es2016 => .es2016,
        .es2017 => .es2017,
        .es2018 => .es2018,
        .es2019 => .es2019,
        .es2020 => .es2020,
        .es2021 => .es2021,
        .es2022 => .es2022,
        .es2023 => .es2023,
        .es2024, .es2025, .esnext => .esnext,
    };
    opts.syntax_target_es2015 = switch (target) {
        .es3, .es5 => false,
        else => true,
    };
}

/// Apply one resolved module kind to checking and JavaScript emit.
pub fn applyModuleOption(opts: *CompileOptions, module: tsconfig_mod.Module) void {
    opts.module_kind = @tagName(module);
    opts.emit.module_kind = switch (module) {
        .commonjs, .amd, .umd, .system => .commonjs,
        else => .esm,
    };
}

/// Apply one resolved module-resolution strategy to the checker.
pub fn applyModuleResolutionOption(opts: *CompileOptions, module_resolution: tsconfig_mod.ModuleResolution) void {
    opts.module_resolution = @tagName(module_resolution);
}

pub const CompileError = error{
    OutOfMemory,
    LexError,
    ParseError,
    BindError,
    EmitError,
};

/// Lightweight emit result used by `emitWithCache` — JS bytes
/// plus diagnostic summary, no HIR / symbols / interner. Faster
/// to fetch from cache than reconstructing a full `Compilation`.
pub const EmitResult = struct {
    js: []const u8,
    diagnostic_count: u32,
    has_errors: bool,
    /// True when the result came from the cache; false on a
    /// fresh pipeline run.
    from_cache: bool,

    pub fn deinit(self: *EmitResult, gpa: std.mem.Allocator) void {
        gpa.free(self.js);
    }
};

/// Compile-or-cached-fetch. On a cache hit, returns the cached
/// JS without running lex/parse/bind/check/emit. On a miss, runs
/// the full pipeline, stores the result in the cache, and returns
/// it. The cache key is the versioned, length-framed digest of source
/// and `config_blob`, the caller-supplied tsconfig fingerprint.
pub fn emitWithCache(
    gpa: std.mem.Allocator,
    source: []const u8,
    cache: *ts_cache.Cache,
    config_blob: []const u8,
    options: CompileOptions,
) !EmitResult {
    // Fold all emit- and check-affecting CompileOptions into the cache key with length framing
    // so differing targets, JSX factories, decorators, strictness, or emit flags never collide.
    const ext = if (options.importer_path.len > 0) std.fs.path.extension(options.importer_path) else "";
    const optBool = struct {
        fn enc(v: ?bool) u8 {
            return if (v) |b| (if (b) '1' else '0') else '_';
        }
    }.enc;
    // One format call takes at most 32 arguments.
    const source_config = try std.fmt.allocPrint(
        gpa,
        "{d}:{s}\x00tsx={d};decl={d};esm={d};mod={s};tgt={s};jsx={s};jsxf={d}:{s};jsxff={d}:{s};jsxis={d}:{s};ext={d}:{s}",
        .{
            config_blob.len,
            config_blob,
            @intFromBool(options.is_tsx),
            @intFromBool(options.is_declaration_file),
            @intFromBool(options.package_type_module),
            @tagName(options.emit.module_kind),
            @tagName(options.emit.es_target),
            @tagName(options.emit.jsx_runtime),
            options.emit.jsx_factory.len,
            options.emit.jsx_factory,
            options.emit.jsx_fragment_factory.len,
            options.emit.jsx_fragment_factory,
            options.emit.jsx_import_source.len,
            options.emit.jsx_import_source,
            ext.len,
            ext,
        },
    );
    defer gpa.free(source_config);
    const emit_config = try std.fmt.allocPrint(
        gpa,
        "{s};udcf={d};edec={d};edmeta={d};imph={d};noeh={d};rmc={d}",
        .{
            source_config,
            @intFromBool(options.emit.use_define_for_class_fields),
            @intFromBool(options.emit.experimental_decorators),
            @intFromBool(options.emit.emit_decorator_metadata),
            @intFromBool(options.emit.import_helpers),
            @intFromBool(options.emit.no_emit_helpers),
            @intFromBool(options.emit.remove_comments),
        },
    );
    defer gpa.free(emit_config);
    const effective_config = try std.fmt.allocPrint(
        gpa,
        "{s};astr={d};vms={c};str={c};nchk={d};esmi={d};dli={d};rrie={d};pdi={d};fme={d};iso={c};ajs={d};cjs={d};cjsd={d};ocdec={c};ocmeta={c};snd={c};lua={c};od={s};de={d};ne={d};jsxp={d};jsxpr={d};es15={d};orrie={d};aite={d};tla={d}",
        .{
            emit_config,
            @intFromBool(options.always_strict),
            optBool(options.verbatim_module_syntax),
            optBool(options.strict),
            @intFromBool(options.no_check),
            @intFromBool(options.emit.es_module_interop),
            @intFromBool(options.emit.downlevel_iteration),
            @intFromBool(options.emit.rewrite_relative_import_extensions),
            @intFromBool(options.emit.preserve_dynamic_import),
            @intFromBool(options.emit.force_module_emit),
            optBool(options.isolated_modules),
            @intFromBool(options.allow_js),
            @intFromBool(options.check_js),
            @intFromBool(options.check_js_disabled),
            optBool(options.experimental_decorators),
            optBool(options.emit_decorator_metadata),
            optBool(options.home_options.sound),
            optBool(options.home_options.list_unmodeled_any),
            if (options.home_options.overload_diagnostics) |od| @tagName(od) else "_",
            @intFromBool(options.declaration_emit),
            @intFromBool(options.no_emit),
            @intFromBool(options.jsx_option_present),
            @intFromBool(options.jsx_preserve_option),
            @intFromBool(options.syntax_target_es2015),
            @intFromBool(options.rewrite_relative_import_extensions),
            @intFromBool(options.allow_importing_ts_extensions),
            @intFromBool(options.allow_top_level_await),
        },
    );
    defer gpa.free(effective_config);

    const key = ts_cache.Cache.computeKey(source, effective_config);
    if (cache.get(key) catch null) |cached| {
        return .{
            .js = cached.js,
            .diagnostic_count = cached.diagnostic_count,
            .has_errors = cached.has_errors,
            .from_cache = true,
        };
    }
    var c = try compileSource(gpa, source, options);
    defer {
        c.deinit();
        gpa.destroy(c);
    }
    const js_dupe = try gpa.dupe(u8, c.js);
    errdefer gpa.free(js_dupe);
    try cache.put(key, .{
        .js = c.js,
        .diagnostic_count = @intCast(c.diagnostics.items.len),
        .has_errors = c.has_errors,
    });
    return .{
        .js = js_dupe,
        .diagnostic_count = @intCast(c.diagnostics.items.len),
        .has_errors = c.has_errors,
        .from_cache = false,
    };
}

/// Compile a TS source string end-to-end. The caller owns the
/// returned `Compilation` and must call `deinit` on it.
pub fn compileSource(
    gpa: std.mem.Allocator,
    source: []const u8,
    options: CompileOptions,
) CompileError!*Compilation {
    const c = try prepareSource(gpa, source, options);
    errdefer {
        c.deinit();
        gpa.destroy(c);
    }
    if (!options.bind_only) try checkPreparedSource(c, options);
    return c;
}

pub const EmittedWithSourceMap = struct {
    js: []u8,
    mappings: []u8,
};

/// Emit executable code alongside its V3 base64-VLQ source-map `mappings`
/// string so runtime stack traces can map emitted positions back to original
/// source lines and columns (#1147). Caller owns both slices.
pub fn emitPreparedSourceWithSourceMap(
    c: *const Compilation,
    options: ts_emit.Options,
    source_name: []const u8,
) CompileError!EmittedWithSourceMap {
    if (c.root == hir_mod.none_node_id) return error.ParseError;
    for (c.diagnostics.items) |diagnostic| {
        if (diagnostic.isSyntactic()) return error.ParseError;
    }
    var sm = ts_emit.SourceMap.init(c.gpa, source_name);
    defer sm.deinit();
    sm.include_sources_content = false;
    const src_idx = sm.addSource(source_name, null) catch return error.OutOfMemory;

    var emit_opts = options;
    emit_opts.source_map = &sm;
    emit_opts.source_map_src_idx = src_idx;

    var printer = ts_emit.Printer.init(c.gpa, &c.hir, &c.interner, emit_opts);
    defer printer.deinit();
    printer.setSource(c.source);
    printer.printSourceFile(c.root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.EmitError,
    };
    const js = printer.toOwnedSlice() catch return error.OutOfMemory;
    errdefer c.gpa.free(js);
    const mappings = sm.encodeMappingsAlloc() catch return error.OutOfMemory;
    return .{ .js = js, .mappings = mappings };
}

/// Emit executable code from a prepared source without semantic typechecking.
/// Runtime hosts need TypeScript erasure, not diagnostics for JavaScript bundles.
/// Keep syntax recovery out of execution; compileSource/checkPreparedSource remain
/// the checked compiler path. The caller owns the returned JavaScript bytes.
pub fn emitPreparedSource(c: *const Compilation, options: ts_emit.Options) CompileError![]u8 {
    if (c.root == hir_mod.none_node_id) return error.ParseError;
    for (c.diagnostics.items) |diagnostic| {
        if (diagnostic.isSyntactic()) return error.ParseError;
    }
    var printer = ts_emit.Printer.init(c.gpa, &c.hir, &c.interner, options);
    defer printer.deinit();
    printer.setSource(c.source);
    printer.printSourceFile(c.root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.EmitError,
    };
    return printer.toOwnedSlice() catch return error.OutOfMemory;
}

/// Parse and bind a source without checking or emitting it. Source bytes
/// remain caller-owned. Keep the parser-affecting options unchanged when
/// passing this result to checkPreparedSource; program semantic facts can
/// be supplied after the full import closure has been discovered.
pub fn prepareSource(
    gpa: std.mem.Allocator,
    source: []const u8,
    options: CompileOptions,
) CompileError!*Compilation {
    const c = gpa.create(Compilation) catch return error.OutOfMemory;
    errdefer gpa.destroy(c);

    c.* = .{
        .gpa = gpa,
        .source = source,
        .source_markers = SourceMarkerIndex.scan(source),
        .interner = undefined,
        .hir = undefined,
        .tokens = undefined,
        .root = hir_mod.none_node_id,
        .module = undefined,
        .type_interner = undefined,
        .type_engine = undefined,
        .js = &.{},
        .diagnostics = .empty,
        .references = .empty,
        .has_errors = false,
    };
    errdefer {
        for (c.diagnostics.items) |d| {
            gpa.free(d.message);
            freeDiagnosticChain(gpa, d.chain);
            freeDiagnosticRelated(gpa, d.related);
        }
        c.diagnostics.deinit(gpa);
        for (c.references.items) |r| gpa.free(r.name);
        c.references.deinit(gpa);
    }

    c.interner = if (options.shared_strings) |shared|
        shared.share()
    else
        string_interner.Interner.init(gpa) catch return error.OutOfMemory;
    errdefer c.interner.deinit();

    c.hir = hir_mod.Hir.init(gpa) catch return error.OutOfMemory;
    errdefer c.hir.deinit();

    const directive_source = if (c.source_markers.contains("@")) source else "";
    if (options.report_deprecated_target_es5 and !ignoresTypeScriptSixDeprecations(directive_source, options)) {
        const msg = try gpa.dupe(u8, "Option 'target=ES5' is deprecated and will stop functioning in TypeScript 7.0. Specify compilerOption '\"ignoreDeprecations\": \"6.0\"' to silence this error.");
        errdefer gpa.free(msg);
        try c.diagnostics.append(gpa, .{
            .phase = .parse,
            .pos = 0,
            .line = 0,
            .code = 5107,
            .is_global = true,
            .message = msg,
        });
        c.has_errors = true;
    }

    try reportDeprecatedOptionDirectives(gpa, c, directive_source, options);
    try reportJsxFactoryOptionDiagnostics(gpa, c, directive_source, options);

    if (c.source_markers.contains("<reference")) {
        try reportInvalidReferenceDirectiveSyntaxDiagnostics(gpa, c, source);
        try reportSelfReferencePathDiagnostics(gpa, c, source, options);
        try extractReferenceDirectives(gpa, c, source);
    }
    try appendJsonModuleValidationDiagnostics(gpa, c, source, options.importer_path);

    // ------ Lex ------
    var tsx_lex_source: ?[]u8 = null;
    if (options.is_tsx and std.mem.indexOfScalar(u8, source, '\\') != null) {
        tsx_lex_source = try sanitizeTsxLexSource(gpa, source);
    }
    defer if (tsx_lex_source) |buf| gpa.free(buf);
    const lex_source = tsx_lex_source orelse source;
    var scanner = ts_lexer.Scanner.init(gpa, lex_source);
    if (options.is_tsx) scanner.setInJsxContext(true);
    defer scanner.deinit(gpa);
    c.tokens = scanner.tokenize(gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            // Lex error — record diagnostics and return a fully
            // deinitializable partial compilation. Some scanner
            // errors are the expected outcome for conformance parser
            // fixtures, so callers still need a diagnostic-bearing
            // result rather than an ownership-poisoned half object.
            c.has_errors = true;
            c.tokens = .empty;
            errdefer c.tokens.deinit(gpa);
            for (scanner.diagnostics.items) |d| {
                if (options.is_tsx and scannerDiagnosticIsSuppressedInJsxText(d.message) and
                    isDiagnosticInsideJsxText(source, d.pos))
                {
                    continue;
                }
                const normalized = normalizeScannerDiagnostic(d.message);
                if (scannerDiagnosticIsInvalidStringTemplateEscape(normalized) and
                    d.in_tagged_template)
                {
                    continue;
                }
                const msg = try gpa.dupe(u8, normalized.message);
                errdefer gpa.free(msg);
                try c.diagnostics.append(gpa, .{
                    .phase = .lex,
                    .pos = tsxScannerDiagnosticPos(source, options.is_tsx, normalized.code, d.pos),
                    .line = d.line,
                    .code = normalized.code,
                    .message = msg,
                });
            }
            var bind = binder.Binder.init(gpa, &c.hir, &c.interner, options.file_id) catch return error.OutOfMemory;
            c.module = bind.module;
            bind.deinit();
            errdefer {
                c.module.deinit();
                gpa.destroy(c.module);
            }
            c.type_interner = ts_checker.Interner.initExclusive(gpa) catch return error.OutOfMemory;
            errdefer c.type_interner.deinit();
            c.type_engine = ts_checker.Engine.init(gpa, &c.type_interner) catch return error.OutOfMemory;
            errdefer c.type_engine.deinit();
            c.js = try gpa.dupe(u8, "");
            sortDiagnosticsBySourceOrder(c.diagnostics.items);
            deduplicateSortedDiagnostics(gpa, &c.diagnostics);
            return c;
        },
    };
    errdefer c.tokens.deinit(gpa);

    // Tokenization gives parsing a source-proportional upper estimate for
    // hot HIR storage. Reserve once so the parallel node columns and child
    // edge pool do not independently reallocate and copy the same growing
    // source graph. Recovery can still grow beyond this exact hint.
    c.hir.reserveForTokenCount(c.tokens.items.len) catch return error.OutOfMemory;

    // Drain scanner diagnostics.
    for (scanner.diagnostics.items) |d| {
        if (options.is_tsx and scannerDiagnosticIsSuppressedInJsxText(d.message) and
            isDiagnosticInsideJsxText(source, d.pos))
        {
            continue;
        }
        const normalized = normalizeScannerDiagnostic(d.message);
        if (scannerDiagnosticIsInvalidStringTemplateEscape(normalized) and
            d.in_tagged_template)
        {
            continue;
        }
        const msg = try gpa.dupe(u8, normalized.message);
        errdefer gpa.free(msg);
        try c.diagnostics.append(gpa, .{
            .phase = .lex,
            .pos = tsxScannerDiagnosticPos(source, options.is_tsx, normalized.code, d.pos),
            .line = d.line,
            .code = normalized.code,
            .message = msg,
        });
        c.has_errors = true;
    }

    // ------ Parse ------
    const source_has_virtual_filename = c.source_markers.contains("@filename:") or
        c.source_markers.contains("@Filename:");
    var parser = ts_parser.Parser.initWithMarkers(gpa, &c.hir, &c.interner, source, c.tokens.items, .{
        .has_virtual_sections = source_has_virtual_filename,
        .has_jsdoc = c.source_markers.contains("/**"),
        .has_at = c.source_markers.contains("@"),
        .has_import_or_export = c.source_markers.contains("import") or c.source_markers.contains("export"),
    });
    parser.setTsx(options.is_tsx);
    parser.setAllowTopLevelAwait(options.allow_top_level_await);
    const is_declaration_file = options.is_declaration_file or
        (pathIsDeclarationLike(options.importer_path) and
            (!source_has_virtual_filename or
                !sourceHasNonDeclarationVirtualSection(source)));
    parser.setDeclarationFile(is_declaration_file);
    parser.setJavaScriptFile(pathIsJsLike(options.importer_path));
    parser.setJSDocDiagnostics(options.report_jsdoc_diagnostics);
    parser.setStrictMode(effectiveStrictFlags(options).always_strict);
    parser.setTargetEs2015OrLater(options.syntax_target_es2015);
    defer parser.deinit();

    c.root = (if (pathIsJsonModule(options.importer_path) and !source_has_virtual_filename)
        parser.parseJsonSourceFile()
    else
        parser.parseSourceFile()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            c.has_errors = true;
            // Use a synthesized empty block as the root so downstream
            // phases have something safe to walk.
            var b = hir_mod.Builder.init(&c.hir);
            defer b.deinit();
            break :blk b.addBlock(.{ .start = 0, .end = 0 }, &.{}) catch hir_mod.none_node_id;
        },
    };
    var has_syntactic_parse_diagnostics = false;
    for (parser.diagnostics.items) |d| {
        if (!ts_parser.diagnosticIsSyntacticParseError(d)) continue;
        has_syntactic_parse_diagnostics = true;
        break;
    }
    for (parser.diagnostics.items) |d| {
        if (options.skip_lib_check and is_declaration_file and
            !ts_parser.diagnosticIsSyntacticParseError(d)) continue;
        if (has_syntactic_parse_diagnostics and
            !ts_parser.diagnosticIsSyntacticParseError(d) and
            !parserDiagnosticSurvivesParseErrors(d, source)) continue;
        if (options.suppress_js_check_diagnostics and d.code == 8013) continue;
        const is_syntactic = ts_parser.diagnosticIsSyntacticParseError(d) or d.code == 8009 or d.code == 8012;
        if (!is_syntactic and diagnosticLineHasTsIgnore(source, d.pos)) continue;
        // Copy parser-level related-info anchors (TS1007 matched-pair
        // hints, etc.) into the unified driver diagnostic. Parser
        // entries live in `diag_arena`; we dup each message to gpa so
        // it outlives the parser.
        const related: []const RelatedInfo = blk: {
            if (d.related.len == 0) break :blk &.{};
            const out = try gpa.alloc(RelatedInfo, d.related.len);
            errdefer gpa.free(out);
            var filled: usize = 0;
            errdefer for (out[0..filled]) |r| gpa.free(r.message);
            for (d.related, 0..) |r, i| {
                out[i] = .{
                    .code = r.code,
                    .message = try gpa.dupe(u8, r.message),
                    .pos = r.pos,
                    .span_len = r.span_len,
                };
                filled = i + 1;
            }
            break :blk out;
        };
        errdefer freeDiagnosticRelated(gpa, related);
        const msg = try gpa.dupe(u8, d.message);
        errdefer gpa.free(msg);
        try c.diagnostics.append(gpa, .{
            .phase = .parse,
            // JS-only syntax has its own upstream syntactic bucket even
            // when the same code is not a SourceFile.parseDiagnostics entry.
            .is_syntactic = is_syntactic,
            .pos = d.pos,
            .line = d.line,
            .code = d.code,
            .span_len = d.span_len,
            .message = msg,
            .related = related,
        });
        c.has_errors = true;
    }
    // Drop any scanner-emitted TS1127 ("Invalid character.") diagnostics
    // that fall inside a regex span the parser later claimed via
    // `parseRegexLiteralExpression`. The scanner walks linearly and
    // didn't know `\` (and other stray bytes) actually belonged to a
    // regex body. Mirrors tsc's `reScanSlashToken` flow.
    if (parser.regex_rescan_spans.items.len > 0) {
        var idx: usize = 0;
        while (idx < c.diagnostics.items.len) {
            const d = c.diagnostics.items[idx];
            if (d.phase == .lex and d.code == 1127) {
                var drop = false;
                for (parser.regex_rescan_spans.items) |sp| {
                    if (d.pos >= sp.start and d.pos < sp.end) {
                        drop = true;
                        break;
                    }
                }
                if (drop) {
                    gpa.free(d.message);
                    _ = c.diagnostics.orderedRemove(idx);
                    continue;
                }
            }
            idx += 1;
        }
    }
    // A template's tag is parser context, so the initial scanner cannot know
    // whether invalid escape sequences should produce cooked-text errors.
    // Drop only those lexer diagnostics inside spans the parser later claimed
    // as tagged templates, matching tsgo's tagged-template rescan mode.
    if (parser.tagged_template_spans.items.len > 0) {
        var idx: usize = 0;
        while (idx < c.diagnostics.items.len) {
            const d = c.diagnostics.items[idx];
            if (d.phase == .lex and scannerDiagnosticIsInvalidStringTemplateEscape(.{
                .code = d.code,
                .message = d.message,
            })) {
                var drop = false;
                for (parser.tagged_template_spans.items) |sp| {
                    if (d.pos >= sp.start and d.pos <= sp.end) {
                        drop = true;
                        break;
                    }
                }
                if (drop) {
                    gpa.free(d.message);
                    _ = c.diagnostics.orderedRemove(idx);
                    continue;
                }
            }
            idx += 1;
        }
    }
    try appendJsxDirectiveDiagnostics(gpa, c, source, options);
    c.is_declaration_file = is_declaration_file;
    c.has_syntactic_parse_diagnostics = has_syntactic_parse_diagnostics;
    c.jsx_comma_recovery_spans = parser.jsx_comma_recovery_spans;
    parser.jsx_comma_recovery_spans = .empty;
    errdefer c.jsx_comma_recovery_spans.deinit(gpa);

    // ------ Bind ------
    var bind = binder.Binder.init(gpa, &c.hir, &c.interner, options.file_id) catch return error.OutOfMemory;
    defer bind.deinit();
    errdefer {
        bind.module.deinit();
        gpa.destroy(bind.module);
    }

    bind.bindSourceFile(c.root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            c.has_errors = true;
        },
    };
    for (bind.diagnostics.items) |d| {
        try c.diagnostics.append(gpa, .{
            .phase = .bind,
            .pos = 0,
            .line = 0,
            .message = try gpa.dupe(u8, d.message),
        });
        c.has_errors = true;
    }
    c.module = bind.module;

    // Initialize owned type storage even for bind-only and recovery results.
    c.type_interner = ts_checker.Interner.initExclusive(gpa) catch return error.OutOfMemory;
    errdefer c.type_interner.deinit();
    c.type_engine = ts_checker.Engine.init(gpa, &c.type_interner) catch return error.OutOfMemory;
    errdefer c.type_engine.deinit();
    c.check_state = .bound;
    if (options.no_check) discardNoCheckDiagnostics(c);
    sortDiagnosticsBySourceOrder(c.diagnostics.items);
    deduplicateSortedDiagnostics(gpa, &c.diagnostics);
    return c;
}

fn noCheckNeedsTypeInformation(options: CompileOptions) bool {
    if (options.declaration_emit) return true;
    if (options.strict_flags) |co| if (co.declaration) return true;
    if (options.pub_tsconfig) |cfg| return cfg.compiler_options.declaration == true or cfg.compiler_options.composite == true;
    return false;
}

/// Declaration serialization diagnostics remain critical under noCheck.
/// Their checker implementation is shared with the inference needed for d.ts.
fn isDeclarationEmitDiagnostic(code: u32) bool {
    return switch (code) {
        2527, 2742, 4002...4103, 4106...4108, 7056, 9005...9039 => true,
        else => false,
    };
}

fn discardNoCheckDiagnostics(c: *Compilation) void {
    var kept: usize = 0;
    c.has_errors = false;
    for (c.diagnostics.items) |diagnostic| {
        if (diagnostic.isSyntactic() or diagnostic.is_global or diagnostic.phase == .emit) {
            c.diagnostics.items[kept] = diagnostic;
            kept += 1;
            if (diagnostic.category == .error_) c.has_errors = true;
        } else {
            c.gpa.free(diagnostic.message);
            freeDiagnosticChain(c.gpa, diagnostic.chain);
            freeDiagnosticRelated(c.gpa, diagnostic.related);
        }
    }
    c.diagnostics.items.len = kept;
}

/// Return true for Node ESM/CJS dual-mode module kinds (`node16`..`nodenext`).
pub fn isNodeModuleKind(kind: []const u8) bool {
    return std.ascii.eqlIgnoreCase(kind, "node16") or
        std.ascii.eqlIgnoreCase(kind, "node18") or
        std.ascii.eqlIgnoreCase(kind, "node20") or
        std.ascii.eqlIgnoreCase(kind, "nodenext");
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

/// Resolve per-file JavaScript emit options, including Node16/Node18/Node20/NodeNext
/// dual ESM/CJS module format selection (`.mts`/`.mjs` always ESM, `.cts`/`.cjs`
/// always CJS, `.ts`/`.tsx`/`.js`/`.jsx` determined by nearest `package.json`
/// `"type": "module"`).
pub fn resolveFileEmitOptions(
    base_emit: ts_emit.Options,
    options: CompileOptions,
    file_path: []const u8,
    package_type_module: bool,
) ts_emit.Options {
    var emit_opts = base_emit;
    if (file_path.len > 0 and emit_opts.jsx_file_name == null) {
        emit_opts.jsx_file_name = file_path;
    }
    if (options.isolated_modules == true) emit_opts.isolated_modules = true;
    if (options.rewrite_relative_import_extensions) emit_opts.rewrite_relative_import_extensions = true;
    if (options.strict_flags) |flags| {
        emit_opts.strict_null_checks = flags.strict_null_checks;
    } else if (options.strict_overrides.strict_null_checks) |snc| {
        emit_opts.strict_null_checks = snc;
    } else if (options.pub_tsconfig) |cfg| {
        const strict_on = options.strict orelse (cfg.compiler_options.strict orelse true);
        emit_opts.strict_null_checks = cfg.compiler_options.strict_null_checks orelse strict_on;
    } else if (options.strict) |strict_on| {
        emit_opts.strict_null_checks = strict_on;
    }
    const effective_md = options.module_detection orelse
        if (options.pub_tsconfig) |cfg| cfg.compiler_options.module_detection else null;
    const is_js_file = endsWithIgnoreCase(file_path, ".js") or
        endsWithIgnoreCase(file_path, ".jsx") or
        endsWithIgnoreCase(file_path, ".mjs") or
        endsWithIgnoreCase(file_path, ".cjs");
    if (effective_md) |md| {
        if (std.ascii.eqlIgnoreCase(md, "force") and !is_js_file) {
            emit_opts.force_module_emit = true;
        }
    }
    if (std.ascii.eqlIgnoreCase(options.module_kind, "preserve")) {
        emit_opts.emit_empty_module_marker = false;
        emit_opts.preserve_dynamic_import = true;
        emit_opts.es_module_interop = true;
    }
    if (isNodeModuleKind(options.module_kind)) {
        if (endsWithIgnoreCase(file_path, ".mts") or endsWithIgnoreCase(file_path, ".mjs") or endsWithIgnoreCase(file_path, ".d.mts")) {
            emit_opts.module_kind = .esm;
        } else if (endsWithIgnoreCase(file_path, ".cts") or endsWithIgnoreCase(file_path, ".cjs") or endsWithIgnoreCase(file_path, ".d.cts")) {
            emit_opts.module_kind = .commonjs;
        } else {
            emit_opts.module_kind = if (package_type_module) .esm else .commonjs;
        }
        emit_opts.preserve_dynamic_import = true;
        emit_opts.es_module_interop = true;
        const legacy_detection = if (effective_md) |md| std.ascii.eqlIgnoreCase(md, "legacy") else false;
        if (!legacy_detection and !is_js_file) {
            emit_opts.force_module_emit = true;
        }
    }
    return emit_opts;
}

fn emitPreparedJavaScript(c: *Compilation, options: CompileOptions) CompileError!void {
    const gpa = c.gpa;
    const source = c.source;
    // ------ Emit ------
    if (options.no_emit) {
        c.js = try gpa.dupe(u8, "");
    } else {
        const emit_opts = resolveFileEmitOptions(options.emit, options, options.importer_path, options.package_type_module);
        var printer = ts_emit.Printer.init(gpa, &c.hir, &c.interner, emit_opts);
        defer printer.deinit();
        // The printer needs the source text to render span-based literals
        // verbatim (regex `/…/flags`, numeric literals) rather than falling
        // back to placeholders.
        printer.setSource(source);
        if (c.root != hir_mod.none_node_id) {
            printer.printSourceFile(c.root) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    if (!options.continue_on_error) return error.EmitError;
                    try c.diagnostics.append(gpa, .{
                        .phase = .emit,
                        .pos = 0,
                        .line = 0,
                        .message = try gpa.dupe(u8, "emit error"),
                    });
                    c.has_errors = true;
                },
            };
        }
        c.js = printer.toOwnedSlice() catch return error.OutOfMemory;
    }
}

/// Finish a prepared source in place, preserving its HIR, tokens and binder
/// owners. Completed checks are idempotent for the same options; this is not
/// an incremental recheck API. On failure the caller must destroy the result.
/// Scanner recovery without a usable root remains an untyped result.
pub fn checkPreparedSource(c: *Compilation, options: CompileOptions) CompileError!void {
    if (c.check_state == .checked or c.check_state == .unchecked) return;
    const can_check = c.check_state == .bound;
    std.debug.assert((can_check or c.check_state == .unavailable) and !options.bind_only);
    c.check_state = .checking;
    const gpa = c.gpa;
    const source = c.source;
    const directive_source = if (c.source_markers.contains("@")) source else "";
    const source_has_references = c.source_markers.contains("<reference");
    const source_has_virtual_filename = c.source_markers.contains("@filename:") or
        c.source_markers.contains("@Filename:");
    const has_syntactic_parse_diagnostics = c.has_syntactic_parse_diagnostics;
    const effective_import_helpers = options.emit.import_helpers or (directiveBool(directive_source, "importHelpers") orelse false);
    const effective_experimental_decorators = legacyDecoratorsEnabled(directive_source, options);
    // Missing-reference checks depend on the completed program, not parsing.
    const effective_no_resolve = if (options.pub_tsconfig) |cfg|
        cfg.compiler_options.no_resolve orelse options.no_resolve
    else
        options.no_resolve;
    if (source_has_references and !effective_no_resolve) {
        try reportMissingReferencePathDiagnostics(gpa, c, source, options);
        try reportMissingReferenceTypesDiagnostics(gpa, c, source, options);
    }
    try reportMissingCompilerTypeReferenceDiagnostics(gpa, c, source, options);
    if (!can_check) {
        sortDiagnosticsBySourceOrder(c.diagnostics.items);
        deduplicateSortedDiagnostics(gpa, &c.diagnostics);
        c.check_state = if (options.no_check) .unchecked else .checked;
        return;
    }
    if (options.no_check and !noCheckNeedsTypeInformation(options)) {
        discardNoCheckDiagnostics(c);
        try emitPreparedJavaScript(c, options);
        sortDiagnosticsBySourceOrder(c.diagnostics.items);
        deduplicateSortedDiagnostics(gpa, &c.diagnostics);
        c.check_state = .unchecked;
        return;
    }
    if (options.declaration_reads) |reads| if (reads.len == 0) {
        std.debug.assert(options.skip_lib_check and c.is_declaration_file and options.no_emit);
        try emitPreparedJavaScript(c, options);
        sortDiagnosticsBySourceOrder(c.diagnostics.items);
        deduplicateSortedDiagnostics(gpa, &c.diagnostics);
        c.check_state = .unchecked;
        return;
    };
    // Declaration emit still needs Home's checked metadata. This inference
    // pass does not establish semantic validation when noCheck is enabled.
    // ------ Type check ------
    var checker = ts_checker.Checker.init(gpa, &c.hir, &c.type_interner, &c.interner, &c.type_engine);
    defer checker.deinit();
    checker.setModule(c.module);
    checker.setSourceWithMarkers(source, c.source_markers);
    checker.setTsx(options.is_tsx);
    checker.setIsDeclarationFile(c.is_declaration_file);
    checker.setSkipDeclarationValidation(options.skip_lib_check and c.is_declaration_file);
    checker.setDeclarationReads(options.declaration_reads);
    // tsc/tsgo suppress every grammar diagnostic (`grammarErrorOnNode`)
    // once the source file has any parse error. Mirror that by telling
    // the checker whether the parser produced a true syntactic diagnostic.
    // Home currently emits TS1163 (yield outside a generator) and TS18028
    // (private names below ES2015) from the parser, but upstream emits both
    // as grammar errors. They therefore must not populate
    // SourceFile.parseDiagnostics or suppress sibling checker grammar errors.
    checker.setHasParseDiagnostics(has_syntactic_parse_diagnostics);
    checker.setJsxCommaRecoverySpans(c.jsx_comma_recovery_spans.items);
    checker.setJsxOptionPresent(jsxOptionPresent(directive_source, options));
    checker.setJsxPreserveOption(options.jsx_preserve_option);
    const jsx_pragmas = ts_emit.parseJsxPragmas(directive_source);
    checker.setJsxFactoryName(jsx_pragmas.jsx_factory orelse compilerOptionDirectiveValue(directive_source, "jsxFactory") orelse options.emit.jsx_factory);
    checker.setJsxNamespaceName(classicJsxScopeName(directive_source, options));
    checker.setJsxFragmentFactoryContext(
        jsxTransformEnabled(directive_source, options),
        jsxFactoryCompilerOptionPresent(directive_source, options),
        jsxFragmentFactoryCompilerOptionPresent(directive_source, options),
        jsx_pragmas.jsx_fragment_factory orelse compilerOptionDirectiveValue(directive_source, "jsxFragmentFactory") orelse options.emit.jsx_fragment_factory,
        jsxFragmentFactoryScopeRequired(directive_source, options),
    );
    checker.setJsxClassicRuntime(jsxClassicRuntime(directive_source, options));
    const virtual_filename_is_js = if (source_has_virtual_filename)
        virtualFilenameIsJs(source)
    else
        false;
    checker.setCheckJsEnabled(!options.suppress_js_check_diagnostics and
        (virtual_filename_is_js or pathIsJsLike(options.importer_path)));
    checker.setAllowJsEnabled(options.allow_js);
    checker.setNoEmitEnabled(options.no_emit);
    checker.setEmitImplicitAnySuggestions(options.include_suggestions);
    checker.setHomeRuleOptions(.{
        .sound = options.home_options.sound orelse false,
        .list_unmodeled_any = options.home_options.list_unmodeled_any orelse false,
        .overload_diagnostics = switch (options.home_options.overload_diagnostics orelse .legacy_5x) {
            .legacy_5x => .legacy_5x,
            .native_7x => .native_7x,
        },
    });
    checker.setTargetEmitEs5(options.emit.es_target == .es5);
    checker.setTargetEs5Baseline(options.report_deprecated_target_es5);
    checker.setTargetSupportsTopLevelAwait(options.emit.es_target.supportsNativeAsync());
    checker.setIntlNumberFormatModernOptions(@backingInt(options.emit.es_target) >= @backingInt(EsTarget.es2023));
    checker.setPrivateIdentifierDownlevelCollisionEnabled(!options.no_emit and !options.emit.es_target.supportsNativePrivateFields());
    checker.setReflectSuperStaticInitializerCollisionEnabled(!options.emit.es_target.supportsNativeClassFields());
    checker.setAllowImportingTsExtensionsEnabled(options.allow_importing_ts_extensions or
        if (options.pub_tsconfig) |cfg| cfg.compiler_options.allow_importing_ts_extensions orelse false else false);
    checker.setRewriteRelativeImportExtensionsEnabled(options.rewrite_relative_import_extensions);
    if (explicitLegacyDecoratorsOption(directive_source, options)) |on| {
        checker.setExperimentalDecoratorsEnabled(on);
    }
    if (options.external_resolver) |er| checker.setExternalResolver(er);
    checker.setResolvedLibrarySelection(options.resolved_library_selection);
    if (options.script_object_expandos.len > 0) {
        checker.setScriptObjectExpandos(options.script_object_expandos);
    }
    if (options.program_global_var_names.len > 0) {
        checker.setProgramGlobalVarNames(options.program_global_var_names);
    }
    if (options.program_global_value_names.len > 0) {
        checker.setProgramGlobalValueNames(options.program_global_value_names);
    }
    if (options.program_global_value_types.len > 0) {
        checker.setProgramGlobalValueTypes(options.program_global_value_types);
    }
    if (options.program_global_type_names.len > 0) {
        checker.setProgramGlobalTypeNames(options.program_global_type_names);
    }
    if (options.program_global_types.len > 0) {
        checker.setProgramGlobalTypes(options.program_global_types);
    }
    if (options.program_checked_types.len > 0) {
        try checker.importProgramTypeMetadata(options.program_checked_types);
    }
    checker.skip_mapped_origin_flush = options.skip_mapped_origin_flush;
    if (options.ambient_global_namespace_roots.len > 0) {
        checker.setAmbientGlobalNamespaceRoots(options.ambient_global_namespace_roots);
    }
    if (options.program_has_jsx_intrinsic_elements) {
        checker.setProgramHasJsxIntrinsicElements(true);
    }
    if (options.module_interface_augmentations.len > 0) {
        checker.setModuleInterfaceAugmentations(options.module_interface_augmentations);
    }
    if (options.program_exported_classes.len > 0) {
        checker.setProgramExportedClasses(options.program_exported_classes);
    }
    if (options.program_exported_values.len > 0) {
        checker.setProgramExportedValues(options.program_exported_values);
    }
    if (options.program_ambient_modules.len > 0) {
        checker.setProgramAmbientModules(options.program_ambient_modules);
    }
    if (options.program_exported_types.len > 0) {
        checker.setProgramExportedTypes(options.program_exported_types);
    }
    if (options.program_global_type_declarations.len > 0) {
        checker.setProgramGlobalTypeDeclarations(options.program_global_type_declarations);
    }
    if (options.program_ambient_module_interface_exports.len > 0) {
        checker.setProgramAmbientModuleInterfaceExports(options.program_ambient_module_interface_exports);
    }
    if (options.program_commonjs_exports.len > 0) {
        checker.setProgramCommonJsExports(options.program_commonjs_exports);
    }
    if (options.program_umd_globals.len > 0) {
        checker.setProgramUmdGlobals(options.program_umd_globals);
    }
    if (options.importer_path.len > 0) checker.setImporterPath(options.importer_path);
    if (options.module_resolution.len > 0) checker.setModuleResolution(options.module_resolution);
    if (options.module_kind.len > 0) checker.setModuleKind(options.module_kind);
    checker.setPackageTypeModule(options.package_type_module);
    checker.setConfiguredLibraries(null, options.no_lib);
    if (options.pub_tsconfig) |cfg| {
        if (cfg.compiler_options.module) |m| checker.setModuleKind(@tagName(m));
        checker.setConfiguredLibraries(cfg.compiler_options.lib, cfg.compiler_options.no_lib orelse options.no_lib);
        // TypeScript's unspecified target resolves through LatestStandard,
        // which is ES2025 at the pinned typescript-go revision.
        checker.setConfiguredTargetLibTier(switch (cfg.compiler_options.target orelse .es2025) {
            .es3, .es5 => 5,
            .es2015 => 2015,
            .es2016 => 2016,
            .es2017 => 2017,
            .es2018 => 2018,
            .es2019 => 2019,
            .es2020 => 2020,
            .es2021 => 2021,
            .es2022 => 2022,
            .es2023 => 2023,
            .es2024 => 2024,
            .es2025 => 2025,
            .esnext => std.math.maxInt(u16),
        });
    }
    checker.strict_flags.resolve_json_module = tsconfig_mod.effectiveResolveJsonModule(jsonCompilerOptions(options, source));
    checker.setStrictFlags(effectiveStrictFlags(options));
    c.strict_null_checks = checker.strict_flags.strict_null_checks;
    if (c.root != hir_mod.none_node_id) {
        checker.checkSourceFile(c.root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    var has_invalid_character_diagnostic = false;
    for (c.diagnostics.items) |existing| {
        if (existing.code == 1127) {
            has_invalid_character_diagnostic = true;
            break;
        }
    }
    const SyntacticDiagKey = struct {
        code: u32,
        pos: u32,
        message: []const u8,
    };
    const SyntacticDiagCtx = struct {
        pub fn hash(_: @This(), k: SyntacticDiagKey) u64 {
            var h = std.hash.Wyhash.init(@as(u64, k.code) ^ (@as(u64, k.pos) << 32));
            h.update(k.message);
            return h.final();
        }
        pub fn eql(_: @This(), a: SyntacticDiagKey, b: SyntacticDiagKey) bool {
            return a.code == b.code and a.pos == b.pos and std.mem.eql(u8, a.message, b.message);
        }
    };
    var syntactic_diags: std.HashMapUnmanaged(SyntacticDiagKey, void, SyntacticDiagCtx, 80) = .empty;
    defer syntactic_diags.deinit(gpa);
    for (c.diagnostics.items) |existing| {
        if (existing.isSyntactic()) {
            try syntactic_diags.put(gpa, .{
                .code = existing.code,
                .pos = existing.pos,
                .message = existing.message,
            }, {});
        }
    }
    if (!options.no_check) try c.merged_index_conflicts.appendSlice(gpa, checker.merged_index_conflicts.items);
    const suppress_declaration_semantic_diagnostics = options.skip_lib_check and c.is_declaration_file;
    checker_diagnostics: for (checker.diagnostics.items) |d| {
        // `skipLibCheck` skips semantic diagnostics originating in `.d.ts`
        // files, but those files still have to be checked so their resolved
        // metadata survives the driver pass. Lexer/parser/binder diagnostics
        // were recorded before this boundary and remain visible.
        if (suppress_declaration_semantic_diagnostics) continue;
        if (options.no_check and !isDeclarationEmitDiagnostic(d.code)) continue;
        var diag_pos = d.pos orelse c.hir.spanOf(d.node).start;
        var diagnostic_message = d.message;
        if (d.code == ts_checker.check.TsCodes.ts_only_decl_in_js and
            c.hir.kindOf(d.node) == .import_decl and
            hir_mod.importOf(&c.hir, d.node).is_type_only)
        {
            diag_pos = c.hir.spanOf(d.node).start;
            diagnostic_message = "'import type' declarations can only be used in TypeScript files.";
        }
        // Discovery already owns syntactic diagnostics. Legacy checker paths
        // can inspect the same syntax, but must not publish it a second time.
        if (syntactic_diags.contains(.{ .code = d.code, .pos = diag_pos, .message = diagnostic_message }))
            continue :checker_diagnostics;
        const suppress_js_check_diagnostics = options.suppress_js_check_diagnostics or
            sourceIsUncheckedJsAtPos(source, diag_pos, options.allow_js, options.check_js);
        if (suppress_js_check_diagnostics and options.check_js_disabled) continue;
        if (suppress_js_check_diagnostics and !checkerDiagnosticSurfacesInUncheckedJs(d.code, diagnostic_message, source)) continue;
        if (has_syntactic_parse_diagnostics and
            d.code == ts_checker.check.TsCodes.destructuring_decl_must_have_initializer)
        {
            continue;
        }
        if (has_invalid_character_diagnostic and d.code == ts_checker.check.TsCodes.variable_implicitly_any_declaration) continue;
        // Suggestion-category diagnostics (TS7043-TS7050) only surface
        // when the caller opted in. They are never errors and never
        // appear in `.errors.txt` baselines, so conformance / normal
        // compilation skip them. Double-guarded: the checker only emits
        // them when `include_suggestions` set the corresponding flag.
        const is_suggestion = d.category == .suggestion;
        if (is_suggestion and !options.include_suggestions) continue;
        const diag_span_len = diagnosticSpanLen(&c.hir, c.tokens.items, d.node, diag_pos, d.code, d.return_relation_owner != hir_mod.none_node_id);

        // TS2300 (parser) vs TS2451 (checker) coalesce: tsc emits ONLY
        // TS2451 for `let`/`const` destructuring duplicate-binding
        // diagnostics. The parser conservatively emits TS2300 because
        // it doesn't know the enclosing decl-kind; when the checker
        // promotes a position to TS2451, remove the matching TS2300.
        // Mirrors `destructuringSameNames` baseline.
        if (d.code == 2451) {
            var pi: usize = 0;
            while (pi < c.diagnostics.items.len) {
                const existing = c.diagnostics.items[pi];
                if (existing.code == 2300 and existing.pos == diag_pos) {
                    _ = syntactic_diags.remove(.{
                        .code = existing.code,
                        .pos = existing.pos,
                        .message = existing.message,
                    });
                    gpa.free(existing.message);
                    freeDiagnosticChain(gpa, existing.chain);
                    freeDiagnosticRelated(gpa, existing.related);
                    _ = c.diagnostics.orderedRemove(pi);
                    continue;
                }
                pi += 1;
            }
        }

        const msg = try gpa.dupe(u8, diagnostic_message);
        errdefer gpa.free(msg);
        const chain = try dupeCheckerChain(gpa, d.chain);
        errdefer freeDiagnosticChain(gpa, chain);
        const related = try dupeCheckerRelated(gpa, &c.hir, d.related);
        errdefer freeDiagnosticRelated(gpa, related);
        try c.diagnostics.append(gpa, .{
            .phase = if (isDeclarationEmitDiagnostic(d.code)) .emit else .bind,
            .pos = diag_pos,
            .line = 0,
            .span_len = diag_span_len,
            .code = d.code,
            .code_prefix = switch (d.code_prefix) {
                .TS => .TS,
                .HM => .HM,
            },
            .message = msg,
            .chain = chain,
            .related = related,
            .category = switch (d.category) {
                .error_ => .error_,
                .warning => .warning,
                .suggestion => .suggestion,
            },
            .is_global = d.is_global,
        });
        // Only error-category diagnostics flip `has_errors`, which gates emit
        // fallback and process exit status. Warnings and suggestions do not.
        if (d.category == .error_) c.has_errors = true;
    }

    if (!options.no_check and effective_import_helpers and !effective_experimental_decorators and
        !options.suppress_import_helper_diagnostics)
    {
        try appendMissingImportedHelperDiagnostics(
            gpa,
            c,
            source,
            helperDiagnosticsUseCommonJsModule(source, options),
            options.emit.es_module_interop or (directiveBool(directive_source, "esModuleInterop") orelse false),
            options.emit.es_target != .esnext,
            options.emit.es_target == .es5,
            options.emit.es_target != .esnext or
                options.resource_management_helpers_required or
                sourceTargetNeedsResourceLowering(source),
        );
    }

    if (options.no_check) discardNoCheckDiagnostics(c);
    try emitPreparedJavaScript(c, options);

    // Diagnostics were appended in phase order (lex -> parse -> bind ->
    // check -> emit). Upstream tsc emits in source order — top-to-bottom
    // by `(line, col)`. `pos` (byte offset) is monotonic with
    // `(line, col)`, so sorting by `pos` is equivalent and avoids
    // re-walking newlines.
    sortDiagnosticsBySourceOrder(c.diagnostics.items);
    deduplicateSortedDiagnostics(gpa, &c.diagnostics);

    if (!options.skip_take_checked_types) {
        try checker.nameProgramGlobalTypes(options.program_checked_types);
        try checker.takeCheckedTypes(&c.checked_types);
        c.checked_types_ready = c.root != hir_mod.none_node_id;
    } else {
        c.checked_types_ready = false;
    }
    c.check_state = if (options.no_check) .unchecked else .checked;
}

fn diagnosticSpanLen(hir: *const Hir, tokens: []const Token, node: NodeId, pos: u32, code: u32, is_return_relation: bool) u32 {
    // TS6305 owns the module string token, not the enclosing import's
    // semicolon or import attributes. Preserve the scanner's raw span so
    // escaped and non-ASCII specifiers keep their original source extent.
    if (code == ts_checker.check.TsCodes.project_reference_output_not_built) {
        for (tokens) |token| {
            if (token.span.start == pos and token.kind == .string_literal) return token.span.end - token.span.start;
        }
    }
    if (node == hir_mod.none_node_id) return 0;
    // Assignment errors own the left-hand side. A return relation against
    // that assignment owns the complete returned expression instead.
    if (!is_return_relation and code == ts_checker.check.TsCodes.type_not_assignable and hir.kindOf(node) == .assignment) {
        const target = hir_mod.assignmentOf(hir, node).target;
        const target_span = hir.spanOf(target);
        if (pos == target_span.start and target_span.end > target_span.start) {
            return target_span.end - target_span.start;
        }
    }
    const span = hir.spanOf(node);
    if (span.end <= span.start) return 0;
    if (pos < span.start or pos >= span.end) return 0;
    return span.end - pos;
}

test "driver: missing reference output spans the quoted module token" {
    const source = "import { value } from \"../lib/index\";";
    const compilation = try compileSource(std.testing.allocator, source, .{});
    defer {
        compilation.deinit();
        std.testing.allocator.destroy(compilation);
    }
    const start: u32 = 22;
    try std.testing.expectEqual(@as(u32, 14), diagnosticSpanLen(&compilation.hir, compilation.tokens.items, compilation.root, start, ts_checker.check.TsCodes.project_reference_output_not_built, false));
}

/// TypeScript's `sortAndDeduplicateDiagnostics` drops exact duplicates after
/// sorting. The checker can reach one mismatch through more than one
/// traversal — a tuple-typed target behind an object-literal property or an
/// array element does so once per path, doubling with every nesting level —
/// and tsc reports it once. Identity is the whole rendered diagnostic, so two
/// different messages at the same position both survive.
///
/// Each `Compilation` owns one file's diagnostics, so `pos` identifies a
/// location here. The removed entries own their `message`, `chain` and
/// `related` allocations, which `Compilation.deinit` frees by walking the
/// list, so they are freed as they are dropped.
fn deduplicateSortedDiagnostics(gpa: std.mem.Allocator, diags: *std.ArrayListUnmanaged(Diagnostic)) void {
    if (diags.items.len < 2) return;
    var kept: usize = 0;
    for (diags.items) |candidate| {
        var duplicate = false;
        // Only the run sharing this position can hold a duplicate, and
        // `std.mem.sort` is not stable, so scan that whole run rather than
        // just the previous entry.
        var back: usize = kept;
        while (back > 0) : (back -= 1) {
            const previous = diags.items[back - 1];
            if (previous.pos != candidate.pos) break;
            if (diagnosticsAreIdentical(previous, candidate)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) {
            gpa.free(candidate.message);
            freeDiagnosticChain(gpa, candidate.chain);
            freeDiagnosticRelated(gpa, candidate.related);
            continue;
        }
        diags.items[kept] = candidate;
        kept += 1;
    }
    diags.items.len = kept;
}

fn diagnosticsAreIdentical(a: Diagnostic, b: Diagnostic) bool {
    if (a.pos != b.pos or a.line != b.line or a.span_len != b.span_len) return false;
    if (a.code != b.code or a.code_prefix != b.code_prefix) return false;
    if (a.category != b.category or a.phase != b.phase) return false;
    if (a.is_global != b.is_global or a.is_syntactic != b.is_syntactic) return false;
    if (!std.mem.eql(u8, a.message, b.message)) return false;
    if (!diagnosticChainsAreIdentical(a.chain, b.chain)) return false;
    if (a.related.len != b.related.len) return false;
    for (a.related, b.related) |x, y| {
        if (x.code != y.code or x.code_prefix != y.code_prefix) return false;
        if (x.pos != y.pos or x.span_len != y.span_len) return false;
        if (!std.mem.eql(u8, x.message, y.message)) return false;
        if ((x.file == null) != (y.file == null)) return false;
        if (x.file) |xf| if (!std.mem.eql(u8, xf, y.file.?)) return false;
    }
    return true;
}

fn diagnosticChainsAreIdentical(a: []const DiagnosticChainEntry, b: []const DiagnosticChainEntry) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.code != y.code or x.code_prefix != y.code_prefix) return false;
        if (!std.mem.eql(u8, x.message, y.message)) return false;
        if (!diagnosticChainsAreIdentical(x.children, y.children)) return false;
    }
    return true;
}

/// Order diagnostics like TypeScript's `compareDiagnostics`: by position, then
/// span length, then code. Parser recovery keeps a few pairs in another order;
/// those are applied afterwards, since as part of the comparison they would
/// contradict the code order and leave the sort without a defined result.
fn sortDiagnosticsBySourceOrder(diags: []Diagnostic) void {
    const lessThan = struct {
        fn lt(_: void, a: Diagnostic, b: Diagnostic) bool {
            if (a.pos != b.pos) return a.pos < b.pos;
            // An identifier-level diagnostic (e.g. TS2454) shares the binary
            // expression's start with a wider operator diagnostic (TS2365).
            if (a.span_len != b.span_len) return a.span_len < b.span_len;
            if (a.code != b.code) return a.code < b.code;
            // Equal-span diagnostics must not inherit the order in which
            // contextual and declared return relations happened to run.
            return std.mem.order(u8, a.message, b.message) == .lt;
        }
    }.lt;
    std.mem.sort(Diagnostic, diags, {}, lessThan);

    var start: usize = 0;
    for (diags, 0..) |diagnostic, i| {
        if (diagnostic.pos != diags[start].pos) start = i;
        for (diags[start..i], start..) |earlier, j| {
            if (!reportedBeforeRecovery(diagnostic, earlier)) continue;
            std.mem.copyBackwards(Diagnostic, diags[j + 1 .. i + 1], diags[j..i]);
            diags[j] = diagnostic;
            break;
        }
    }
}

/// Whether tsgo reports `first` ahead of `second` at the same position
/// whatever their spans and codes are. No code is on both sides, so the pairs
/// cannot contradict each other.
fn reportedBeforeRecovery(first: Diagnostic, second: Diagnostic) bool {
    return switch (first.code) {
        // A malformed Closure-style JSDoc typedef binds the missing
        // declaration before parser recovery reports the closing brace, and
        // the binder reports duplicates before the checker's TS2393.
        2300 => second.code == 1005 or second.code == 2393,
        // A missing first comma operand creates both TS2695 and TS1109.
        // Reserved array-binding recovery parses the comma tail as a malformed
        // parenthesized expression. Other TS1005/TS2695 pairs, such as a
        // missing comma after `new`, keep their normal code order.
        2695 => second.code == 1109 or
            (second.code == 1005 and std.mem.eql(u8, second.message, "'(' expected.")),
        // A template token recovered as a missing parameter, and a malformed
        // JSDoc heritage tag recovered as a missing type name.
        7006, 8023 => second.code == 1003,
        else => false,
    };
}

fn explicitLegacyDecoratorsOption(source: []const u8, options: CompileOptions) ?bool {
    if (directiveBool(source, "experimentalDecorators")) |on| return on;
    if (options.experimental_decorators) |on| return on;
    if (options.pub_tsconfig) |cfg| {
        if (cfg.compiler_options.experimental_decorators) |on| return on;
    }
    return null;
}

fn legacyDecoratorsEnabled(source: []const u8, options: CompileOptions) bool {
    return explicitLegacyDecoratorsOption(source, options) orelse false;
}

fn appendMissingImportedHelperDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    commonjs_module: bool,
    es_module_interop: bool,
    lower_stage3_decorators: bool,
    lower_array_spread: bool,
    lower_resource_declarations: bool,
) CompileError!void {
    const tslib_source = tslibDeclarationSource(source) orelse {
        if (sourceExternalEmitHelperPosition(c, source, commonjs_module, es_module_interop, lower_array_spread, lower_resource_declarations)) |pos| {
            try c.diagnostics.append(gpa, .{
                .phase = .bind,
                .pos = @intCast(pos),
                .line = 0,
                .span_len = 0,
                .code = 2354,
                .message = try gpa.dupe(u8, "This syntax requires an imported helper but module 'tslib' cannot be found."),
            });
            c.has_errors = true;
        }
        return;
    };
    try appendImportedPrivateHelperArityDiagnostics(gpa, c, source, tslib_source);
    if (lower_array_spread) try appendImportedArraySpreadHelperArityDiagnostic(gpa, c, tslib_source);
    try appendMissingStage3DecoratorHelperDiagnostics(gpa, c, source, tslib_source, lower_stage3_decorators);
    if (commonjs_module and es_module_interop) try appendMissingCommonJsInteropHelperDiagnostics(gpa, c, tslib_source);
}

fn helperDiagnosticsUseCommonJsModule(source: []const u8, options: CompileOptions) bool {
    if (options.emit.module_kind == .commonjs) return true;
    if (moduleKindLowersToCommonJs(options.module_kind)) return true;
    if (directiveValue(source, "module")) |module| {
        if (moduleKindLowersToCommonJs(firstCsvField(module))) return true;
    }
    if (directiveValue(source, "Module")) |module| {
        if (moduleKindLowersToCommonJs(firstCsvField(module))) return true;
    }
    return false;
}

const Stage3HelperFlags = struct {
    decorate: bool = true,
    prop_key: bool = false,
    run_initializers: bool = true,
    set_function_name: bool = false,
};

const Stage3DecorationUse = struct {
    use: HelperUse,
    flags: Stage3HelperFlags,
};

pub fn appendMissingStage3DecoratorHelperDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    tslib_source: []const u8,
    lower_decorators: bool,
) !void {
    if (!lower_decorators) return;
    var uses: std.ArrayListUnmanaged(Stage3DecorationUse) = .empty;
    defer uses.deinit(gpa);
    try collectStage3DecorationUses(gpa, c, source, &uses);
    std.mem.sort(Stage3DecorationUse, uses.items, {}, struct {
        fn lessThan(_: void, a: Stage3DecorationUse, b: Stage3DecorationUse) bool {
            return a.use.pos < b.use.pos;
        }
    }.lessThan);

    var requested = Stage3HelperFlags{ .decorate = false, .run_initializers = false };
    for (uses.items) |entry| {
        const helpers = [_]struct { name: []const u8, needed: bool, requested: *bool }{
            .{ .name = "__esDecorate", .needed = entry.flags.decorate, .requested = &requested.decorate },
            .{ .name = "__propKey", .needed = entry.flags.prop_key, .requested = &requested.prop_key },
            .{ .name = "__runInitializers", .needed = entry.flags.run_initializers, .requested = &requested.run_initializers },
            .{ .name = "__setFunctionName", .needed = entry.flags.set_function_name, .requested = &requested.set_function_name },
        };
        for (helpers) |helper| {
            if (!helper.needed or helper.requested.*) continue;
            helper.requested.* = true;
            if (std.mem.indexOf(u8, tslib_source, helper.name) == null) {
                try appendMissingNamedHelperDiagnostic(gpa, c, helper.name, entry.use);
            }
        }
    }
}

fn collectStage3DecorationUses(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    uses: *std.ArrayListUnmanaged(Stage3DecorationUse),
) !void {
    const attached = try gpa.alloc(bool, @intCast(c.hir.nodeCount()));
    defer gpa.free(attached);
    @memset(attached, false);

    var node: NodeId = 1;
    while (node < c.hir.nodeCount()) : (node += 1) {
        if (c.hir.kindOf(node) != .parameter) continue;
        for (hir_mod.parameterDecorators(&c.hir, node)) |decorator| attached[decorator] = true;
    }

    node = 1;
    while (node < c.hir.nodeCount()) : (node += 1) {
        const kind = c.hir.kindOf(node);
        if (kind != .class_decl and kind != .class_expr) continue;
        const members = hir_mod.classMembers(&c.hir, node);
        var i: usize = 0;
        while (i < members.len) : (i += 1) {
            if (c.hir.kindOf(members[i]) != .decorator) continue;
            const first = members[i];
            var j = i;
            while (j < members.len and c.hir.kindOf(members[j]) == .decorator) : (j += 1) {
                attached[members[j]] = true;
            }
            if (j >= members.len) break;
            const target = members[j];
            const target_kind = c.hir.kindOf(target);
            const name: NodeId = switch (target_kind) {
                .fn_decl, .fn_expr, .arrow_fn => hir_mod.fnDeclOf(&c.hir, target).name,
                .object_property => hir_mod.objectPropertyOf(&c.hir, target).key,
                else => hir_mod.none_node_id,
            };
            var flags = Stage3HelperFlags{};
            if (target_kind == .object_property) {
                const property = hir_mod.objectPropertyOf(&c.hir, target);
                flags.prop_key = property.is_computed;
                flags.set_function_name = property.is_accessor and sourceNodeIsPrivateName(&c.hir, source, name);
            } else if (target_kind == .fn_decl or target_kind == .fn_expr or target_kind == .arrow_fn) {
                flags.prop_key = classFunctionNameIsComputed(&c.hir, source, target, name);
                flags.set_function_name = sourceNodeIsPrivateName(&c.hir, source, name);
            }
            const span = c.hir.spanOf(first);
            try uses.append(gpa, .{
                .use = .{ .pos = span.start, .span_len = span.end - span.start },
                .flags = flags,
            });
            i = j;
        }
    }

    node = 1;
    while (node < c.hir.nodeCount()) : (node += 1) {
        if (c.hir.kindOf(node) != .decorator or attached[node]) continue;
        const span = c.hir.spanOf(node);
        const class_node = followingDecoratedClassDeclaration(&c.hir, source, span.end) orelse continue;
        try uses.append(gpa, .{
            .use = .{ .pos = span.start, .span_len = span.end - span.start },
            .flags = .{ .set_function_name = classDeclarationNeedsSetFunctionName(&c.hir, source, class_node) },
        });
    }

    node = 1;
    while (node < c.hir.nodeCount()) : (node += 1) {
        if (c.hir.kindOf(node) != .class_expr) continue;
        const use = classExpressionDecoratorUse(source, c.hir.spanOf(node).start) orelse continue;
        const shape = classExpressionNamedEvaluationShape(&c.hir, node);
        try uses.append(gpa, .{
            .use = use,
            .flags = .{
                .set_function_name = hir_mod.classOf(&c.hir, node).name == hir_mod.none_node_id and shape.named,
                .prop_key = shape.computed,
            },
        });
    }
}

fn sourceNodeIsPrivateName(hir: *const hir_mod.Hir, source: []const u8, node: NodeId) bool {
    if (node == hir_mod.none_node_id) return false;
    const span = hir.spanOf(node);
    return span.start < span.end and span.end <= source.len and source[span.start] == '#';
}

fn classFunctionNameIsComputed(hir: *const hir_mod.Hir, source: []const u8, target: NodeId, name: NodeId) bool {
    if (name == hir_mod.none_node_id) return false;
    const target_span = hir.spanOf(target);
    const name_span = hir.spanOf(name);
    if (target_span.start >= name_span.end or name_span.end > source.len) return false;
    return std.mem.indexOfScalar(u8, source[target_span.start..name_span.end], '[') != null;
}

fn followingDecoratedClassDeclaration(hir: *const hir_mod.Hir, source: []const u8, after: usize) ?NodeId {
    var best: ?NodeId = null;
    var best_start: usize = std.math.maxInt(usize);
    var node: NodeId = 1;
    while (node < hir.nodeCount()) : (node += 1) {
        if (hir.kindOf(node) != .class_decl) continue;
        const span = hir.spanOf(node);
        if (span.start < after or span.start >= best_start or span.start > source.len) continue;
        if (std.mem.trim(u8, source[after..span.start], " \t\r\n").len != 0) continue;
        best = node;
        best_start = span.start;
    }
    return best;
}

fn classDeclarationNeedsSetFunctionName(hir: *const hir_mod.Hir, source: []const u8, class_node: NodeId) bool {
    if (hir_mod.classOf(hir, class_node).name == hir_mod.none_node_id) return true;
    for (hir_mod.classMembers(hir, class_node)) |member| {
        switch (hir.kindOf(member)) {
            .fn_decl, .fn_expr, .arrow_fn => {
                const function = hir_mod.fnDeclOf(hir, member);
                if (function.flags.is_static and sourceNodeIsPrivateName(hir, source, function.name)) return true;
            },
            .object_property => {
                const property = hir_mod.objectPropertyOf(hir, member);
                if (property.is_static and
                    (sourceNodeIsPrivateName(hir, source, property.key) or property.value != hir_mod.none_node_id)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn classExpressionDecoratorUse(source: []const u8, class_start: usize) ?HelperUse {
    if (class_start == 0 or class_start > source.len) return null;
    const search_start = class_start -| 1024;
    const relative_at = std.mem.lastIndexOfScalar(u8, source[search_start..class_start], '@') orelse return null;
    const at = search_start + relative_at;
    const between = source[at..class_start];
    if (std.mem.indexOfScalar(u8, between, ';') != null or
        std.mem.indexOfScalar(u8, between, '{') != null or
        std.mem.indexOfScalar(u8, between, '}') != null or
        std.mem.indexOf(u8, between, "//") != null) return null;
    const trimmed = std.mem.trimEnd(u8, between, " \t\r\n");
    if (trimmed.len <= 1) return null;
    return .{ .pos = at, .span_len = trimmed.len };
}

const NamedEvaluationShape = struct { named: bool = false, computed: bool = false };

fn classExpressionNamedEvaluationShape(hir: *const hir_mod.Hir, class_node: NodeId) NamedEvaluationShape {
    var shape = NamedEvaluationShape{};
    var child = class_node;
    var parent = hir.parentOf(child);
    while (parent != hir_mod.none_node_id) : ({
        child = parent;
        parent = hir.parentOf(parent);
    }) {
        switch (hir.kindOf(parent)) {
            .var_decl, .let_decl, .const_decl => {
                shape.named = hir_mod.varDeclOf(hir, parent).init == child;
                return shape;
            },
            .assignment => {
                shape.named = hir_mod.assignmentOf(hir, parent).value == child;
                return shape;
            },
            .parameter => {
                shape.named = hir_mod.parameterOf(hir, parent).default_value == child;
                return shape;
            },
            .object_property => {
                const property = hir_mod.objectPropertyOf(hir, parent);
                shape.named = property.value == child;
                shape.computed = shape.named and property.is_computed;
                return shape;
            },
            .export_decl => {
                shape.named = hir_mod.exportOf(hir, parent).decl == child;
                return shape;
            },
            .class_decl, .class_expr, .fn_decl, .fn_expr, .arrow_fn => return shape,
            else => {},
        }
    }
    return shape;
}

fn moduleKindLowersToCommonJs(module: []const u8) bool {
    return std.ascii.eqlIgnoreCase(module, "commonjs") or
        std.ascii.eqlIgnoreCase(module, "amd") or
        std.ascii.eqlIgnoreCase(module, "system") or
        std.ascii.eqlIgnoreCase(module, "umd");
}

fn appendImportedPrivateHelperArityDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    tslib_source: []const u8,
) CompileError!void {
    const hash_pos = firstPrivateIdentifierHash(source) orelse return;
    const uses = privateHelperUses(source);
    const checks = [_]struct { name: []const u8, required: usize, use: ?HelperUse }{
        .{ .name = "__classPrivateFieldGet", .required = 4, .use = uses.get },
        .{ .name = "__classPrivateFieldSet", .required = 5, .use = uses.set },
    };
    for (checks) |check| {
        const actual = helperParameterCount(tslib_source, check.name) orelse {
            if (check.use) |use| try appendMissingNamedHelperDiagnostic(gpa, c, check.name, use);
            continue;
        };
        if (actual >= check.required) continue;
        const msg = try std.fmt.allocPrint(
            gpa,
            "This syntax requires an imported helper named '{s}' with {d} parameters, which is not compatible with the one in 'tslib'. Consider upgrading your version of 'tslib'.",
            .{ check.name, check.required },
        );
        try c.diagnostics.append(gpa, .{
            .phase = .bind,
            .pos = @intCast(if (check.use) |use| use.pos else hash_pos),
            .line = 0,
            .span_len = @intCast(check.name.len),
            .code = 2807,
            .message = msg,
        });
        c.has_errors = true;
    }
}

fn appendImportedArraySpreadHelperArityDiagnostic(
    gpa: std.mem.Allocator,
    c: *Compilation,
    tslib_source: []const u8,
) CompileError!void {
    const use = firstArraySpreadUse(&c.hir) orelse return;
    const actual = helperParameterCount(tslib_source, "__spreadArray") orelse {
        try appendMissingNamedHelperDiagnostic(gpa, c, "__spreadArray", use);
        return;
    };
    if (actual >= 3) return;
    const msg = try gpa.dupe(
        u8,
        "This syntax requires an imported helper named '__spreadArray' with 3 parameters, which is not compatible with the one in 'tslib'. Consider upgrading your version of 'tslib'.",
    );
    try c.diagnostics.append(gpa, .{
        .phase = .bind,
        .pos = @intCast(use.pos),
        .line = 0,
        .span_len = @intCast(use.span_len),
        .code = 2807,
        .message = msg,
    });
    c.has_errors = true;
}

fn appendMissingCommonJsInteropHelperDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    tslib_source: []const u8,
) CompileError!void {
    var node: NodeId = 1;
    while (node < c.hir.nodeCount()) : (node += 1) {
        if (c.hir.kindOf(node) != .import_decl) continue;
        const import = hir_mod.importOf(&c.hir, node);
        if (import.is_type_only or import.is_require_equals or import.import_equals != hir_mod.none_node_id) continue;
        const helper: []const u8 = if (import.namespace_binding != hir_mod.none_node_id)
            "__importStar"
        else if (import.default_binding != hir_mod.none_node_id)
            "__importDefault"
        else
            continue;
        if (std.mem.indexOf(u8, tslib_source, helper) != null) continue;
        const span = c.hir.spanOf(node);
        try appendMissingNamedHelperDiagnostic(gpa, c, helper, .{
            .pos = span.start,
            .span_len = span.end - span.start,
        });
    }
    if (std.mem.indexOf(u8, tslib_source, "__importDefault") == null) {
        if (firstCommonJsInteropDefaultReExportPosition(c)) |pos| {
            try appendMissingNamedHelperDiagnostic(gpa, c, "__importDefault", .{
                .pos = pos,
                .span_len = "default".len,
            });
        }
    }
}

fn appendMissingNamedHelperDiagnostic(
    gpa: std.mem.Allocator,
    c: *Compilation,
    helper: []const u8,
    use: HelperUse,
) CompileError!void {
    for (c.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 2343 and
            diagnostic.pos == @as(u32, @intCast(use.pos)) and
            std.mem.indexOf(u8, diagnostic.message, helper) != null)
        {
            return;
        }
    }
    const msg = try std.fmt.allocPrint(
        gpa,
        "This syntax requires an imported helper named '{s}' which does not exist in 'tslib'. Consider upgrading your version of 'tslib'.",
        .{helper},
    );
    try c.diagnostics.append(gpa, .{
        .phase = .bind,
        .pos = @intCast(use.pos),
        .line = 0,
        .span_len = @intCast(use.span_len),
        .code = 2343,
        .message = msg,
    });
    c.has_errors = true;
}

const HelperUse = struct {
    pos: usize,
    span_len: usize,
};

const PrivateHelperUses = struct {
    get: ?HelperUse = null,
    set: ?HelperUse = null,
};

fn privateHelperUses(source: []const u8) PrivateHelperUses {
    var uses: PrivateHelperUses = .{};
    var search_from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, search_from, '#')) |hash| {
        search_from = hash + 1;
        if (positionInLineComment(source, hash) or positionInBlockComment(source, hash)) continue;
        if (hash == 0 or source[hash - 1] != '.') continue;
        if (hash + 1 >= source.len or !isIdentifierStart(source[hash + 1])) continue;
        var after_name = hash + 2;
        while (after_name < source.len and isIdentifierContinue(source[after_name])) after_name += 1;
        const op = skipTrivia(source, after_name);
        const simple_write = op < source.len and source[op] == '=' and
            (op + 1 >= source.len or (source[op + 1] != '=' and source[op + 1] != '>'));
        const compound_write = op + 1 < source.len and source[op + 1] == '=' and
            std.mem.indexOfScalar(u8, "+-*/%&|^", source[op]) != null;
        const update = op + 1 < source.len and
            ((source[op] == '+' and source[op + 1] == '+') or
                (source[op] == '-' and source[op + 1] == '-'));
        const destructuring_write = privateAccessIsInDestructuringAssignment(source, hash - 1);
        var access_start = hash - 1;
        while (access_start > 0 and isIdentifierContinue(source[access_start - 1])) access_start -= 1;
        const use: HelperUse = .{ .pos = access_start, .span_len = after_name - access_start };
        const writes = simple_write or compound_write or update or destructuring_write;
        if (writes and uses.set == null) uses.set = use;
        if ((!simple_write or compound_write or update) and !destructuring_write and uses.get == null) uses.get = use;
        if (uses.get != null and uses.set != null) break;
    }
    return uses;
}

fn privateAccessIsInDestructuringAssignment(source: []const u8, access_start: usize) bool {
    var depth: usize = 0;
    var open_brace: ?usize = null;
    var cursor = access_start;
    while (cursor > 0) {
        cursor -= 1;
        switch (source[cursor]) {
            '}' => depth += 1,
            '{' => {
                if (depth == 0) {
                    open_brace = cursor;
                    break;
                }
                depth -= 1;
            },
            ';' => if (depth == 0) break,
            else => {},
        }
    }
    const open = open_brace orelse return false;
    depth = 0;
    cursor = open;
    while (cursor < source.len) : (cursor += 1) {
        switch (source[cursor]) {
            '{' => depth += 1,
            '}' => {
                if (depth == 0) return false;
                depth -= 1;
                if (depth != 0) continue;
                var after = skipTrivia(source, cursor + 1);
                while (after < source.len and source[after] == ')') after = skipTrivia(source, after + 1);
                return after < source.len and source[after] == '=' and
                    (after + 1 >= source.len or (source[after + 1] != '=' and source[after + 1] != '>'));
            },
            else => {},
        }
    }
    return false;
}

fn sourceExternalEmitHelperPosition(
    c: *const Compilation,
    source: []const u8,
    commonjs_module: bool,
    es_module_interop: bool,
    lower_array_spread: bool,
    lower_resource_declarations: bool,
) ?usize {
    var best: ?usize = null;
    if (firstPrivateIdentifierHash(source)) |hash| best = minOptionalPos(best, hash);
    if (lower_array_spread) {
        if (firstArraySpreadUse(&c.hir)) |use| best = minOptionalPos(best, use.pos);
    }
    if (lower_resource_declarations) {
        if (firstResourceDeclarationPosition(&c.hir)) |using_pos| best = minOptionalPos(best, using_pos);
    }
    if (commonjs_module) {
        if (firstExportStarAsNamespace(source)) |export_pos| best = minOptionalPos(best, export_pos);
    }
    if (commonjs_module and es_module_interop) {
        if (firstCommonJsInteropImportPosition(c)) |import_pos| best = minOptionalPos(best, import_pos);
        if (firstCommonJsInteropDefaultReExportPosition(c)) |export_pos| best = minOptionalPos(best, export_pos);
    }
    return best;
}

fn firstArraySpreadUse(hir: *const Hir) ?HelperUse {
    var best: ?HelperUse = null;
    var node: NodeId = 1;
    while (node < hir.nodeCount()) : (node += 1) {
        if (hir.kindOf(node) != .array_literal) continue;
        for (hir_mod.arrayLiteralElements(hir, node)) |element| {
            if (element == hir_mod.none_node_id or hir.kindOf(element) != .spread) continue;
            const span = hir.spanOf(element);
            const use: HelperUse = .{ .pos = span.start, .span_len = span.end - span.start };
            if (best == null or use.pos < best.?.pos) best = use;
        }
    }
    return best;
}

fn firstCommonJsInteropImportPosition(c: *const Compilation) ?usize {
    var best: ?usize = null;
    var node: NodeId = 1;
    while (node < c.hir.nodeCount()) : (node += 1) {
        if (c.hir.kindOf(node) != .import_decl) continue;
        const import = hir_mod.importOf(&c.hir, node);
        if (import.is_type_only or import.is_require_equals or import.import_equals != hir_mod.none_node_id) continue;
        if (import.default_binding == hir_mod.none_node_id and import.namespace_binding == hir_mod.none_node_id) continue;
        best = minOptionalPos(best, c.hir.spanOf(node).start);
    }
    return best;
}

fn firstCommonJsInteropDefaultReExportPosition(c: *const Compilation) ?usize {
    var best: ?usize = null;
    var node: NodeId = 1;
    while (node < c.hir.nodeCount()) : (node += 1) {
        if (c.hir.kindOf(node) != .export_decl) continue;
        const export_decl = hir_mod.exportOf(&c.hir, node);
        if (export_decl.is_type_only or c.interner.get(export_decl.module).len == 0) continue;
        for (hir_mod.exportNamed(&c.hir, node)) |specifier_node| {
            if (c.hir.kindOf(specifier_node) != .import_specifier) continue;
            const specifier = hir_mod.importSpecifierOf(&c.hir, specifier_node);
            if (specifier.is_type_only or !std.mem.eql(u8, c.interner.get(specifier.imported), "default")) continue;
            best = minOptionalPos(best, @intCast(specifier.imported_pos));
        }
    }
    return best;
}

fn sourceTargetNeedsResourceLowering(source: []const u8) bool {
    const target = compilerOptionDirectiveValue(source, "target") orelse return false;
    var parts = std.mem.splitScalar(u8, target, ',');
    while (parts.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t\r");
        if (std.ascii.eqlIgnoreCase(part, "esnext")) return false;
    }
    return true;
}

fn firstResourceDeclarationPosition(hir: *const Hir) ?usize {
    var best: ?usize = null;
    var node: NodeId = 1;
    while (node < hir.nodeCount()) : (node += 1) {
        switch (hir.kindOf(node)) {
            .var_decl, .let_decl, .const_decl => {},
            else => continue,
        }
        const decl = hir_mod.varDeclOf(hir, node);
        if (!decl.is_using and !decl.is_await_using) continue;
        const pos: usize = hir.spanOf(node).start;
        best = minOptionalPos(best, pos);
    }
    return best;
}

fn minOptionalPos(current: ?usize, candidate: usize) usize {
    return if (current) |pos| @min(pos, candidate) else candidate;
}

fn firstExportStarAsNamespace(source: []const u8) ?usize {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, source, i, "export")) |export_pos| {
        i = export_pos + "export".len;
        if (positionInLineComment(source, export_pos) or positionInBlockComment(source, export_pos)) continue;
        if (export_pos > 0 and isIdentifierContinue(source[export_pos - 1])) continue;
        if (i < source.len and isIdentifierContinue(source[i])) continue;

        var p = skipTrivia(source, i);
        if (p >= source.len or source[p] != '*') continue;
        p = skipTrivia(source, p + 1);
        if (p + "as".len > source.len or !std.mem.eql(u8, source[p .. p + "as".len], "as")) continue;
        if (p > 0 and isIdentifierContinue(source[p - 1])) continue;
        if (p + "as".len < source.len and isIdentifierContinue(source[p + "as".len])) continue;
        return export_pos;
    }
    return null;
}

fn firstPrivateIdentifierHash(source: []const u8) ?usize {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, i, '#')) |hash| {
        if (positionInLineComment(source, hash) or positionInBlockComment(source, hash)) {
            i = hash + 1;
            continue;
        }
        if (hash + 1 < source.len and isIdentifierStart(source[hash + 1])) return hash;
        i = hash + 1;
    }
    return null;
}

fn helperParameterCount(tslib_source: []const u8, name: []const u8) ?usize {
    const name_pos = std.mem.indexOf(u8, tslib_source, name) orelse return null;
    const open_rel = std.mem.indexOfScalar(u8, tslib_source[name_pos + name.len ..], '(') orelse return null;
    const params_start = name_pos + name.len + open_rel + 1;
    const close_rel = std.mem.indexOfScalar(u8, tslib_source[params_start..], ')') orelse return null;
    const params = std.mem.trim(u8, tslib_source[params_start .. params_start + close_rel], " \t\r\n");
    if (params.len == 0) return 0;
    var count: usize = 1;
    for (params) |c_param| {
        if (c_param == ',') count += 1;
    }
    return count;
}

fn skipTrivia(source: []const u8, start: usize) usize {
    var i = start;
    while (i < source.len) : (i += 1) {
        switch (source[i]) {
            ' ', '\t', '\r', '\n' => continue,
            else => return i,
        }
    }
    return i;
}

fn positionInLineComment(source: []const u8, pos: usize) bool {
    var line_start = pos;
    while (line_start > 0 and source[line_start - 1] != '\n') : (line_start -= 1) {}
    if (std.mem.indexOf(u8, source[line_start..pos], "//")) |_| return true;
    return false;
}

fn positionInBlockComment(source: []const u8, pos: usize) bool {
    const open = std.mem.lastIndexOf(u8, source[0..pos], "/*") orelse return false;
    const close = std.mem.lastIndexOf(u8, source[0..pos], "*/") orelse return true;
    return open > close;
}

fn isIdentifierStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isIdentifierContinue(c: u8) bool {
    return isIdentifierStart(c) or std.ascii.isDigit(c);
}

fn tslibDeclarationSource(source: []const u8) ?[]const u8 {
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, source, search_from, "@filename:")) |marker| {
        const path_start = marker + "@filename:".len;
        const line_end = std.mem.indexOfScalarPos(u8, source, path_start, '\n') orelse source.len;
        const path = std.mem.trim(u8, source[path_start..line_end], " \t\r");
        const basename = std.fs.path.basename(path);
        const is_tslib_declaration = std.mem.eql(u8, basename, "tslib.d.ts") or
            (std.mem.eql(u8, basename, "index.d.ts") and
                (std.mem.endsWith(u8, path, "/tslib/index.d.ts") or
                    std.mem.endsWith(u8, path, "\\tslib\\index.d.ts")));
        if (is_tslib_declaration) {
            const body_start = line_end + @as(usize, if (line_end < source.len) 1 else 0);
            var next_search = body_start;
            while (std.mem.indexOfPos(u8, source, next_search, "@filename:")) |next_marker| {
                var line_start = next_marker;
                while (line_start > 0 and source[line_start - 1] != '\n') : (line_start -= 1) {}
                const prefix = std.mem.trim(u8, source[line_start..next_marker], " \t\r/");
                if (prefix.len == 0) return source[body_start..line_start];
                next_search = next_marker + "@filename:".len;
            }
            return source[body_start..];
        }
        search_from = line_end;
    }
    return null;
}

fn isDiagnosticInsideJsxText(source: []const u8, pos: u32) bool {
    if (pos >= source.len) return false;
    var i: usize = @intCast(pos);
    var saw_opening_end = false;
    while (i > 0) {
        i -= 1;
        switch (source[i]) {
            '>' => {
                saw_opening_end = true;
                break;
            },
            '<', '{', '}' => return false,
            else => {},
        }
    }
    if (!saw_opening_end) return false;

    var j: usize = @intCast(pos);
    while (j < source.len) : (j += 1) {
        switch (source[j]) {
            '<' => return true,
            '{', '}' => return false,
            else => {},
        }
    }
    return false;
}

const NormalizedScannerDiagnostic = struct {
    code: u32 = 0,
    message: []const u8,
};

fn scannerDiagnosticIsUnexpectedCharacter(message: []const u8) bool {
    return std.mem.eql(u8, message, "unexpected character") or
        std.mem.eql(u8, message, "Invalid character.");
}

fn scannerDiagnosticIsSuppressedInJsxText(message: []const u8) bool {
    return scannerDiagnosticIsUnexpectedCharacter(message) or
        std.mem.eql(u8, message, "An identifier or keyword cannot immediately follow a numeric literal.");
}

fn normalizeScannerDiagnostic(message: []const u8) NormalizedScannerDiagnostic {
    if (scannerDiagnosticIsUnexpectedCharacter(message)) {
        return .{ .code = 1127, .message = "Invalid character." };
    }
    // The scanner emits a lowercase "unterminated template literal"
    // message when it walks off the end of a backtick literal.
    // Upstream tsc reports this as TS1160 with sentence-case
    // ("Unterminated template literal.") — matching that here so
    // exact-baseline conformance fixtures like
    // `labeledStatementDeclarationListInLoopNoCrash3/4` pass.
    if (std.mem.eql(u8, message, "unterminated template literal")) {
        return .{ .code = 1160, .message = "Unterminated template literal." };
    }
    // The scanner emits a lowercase "unterminated string literal" (with
    // an optional " at EOF" suffix when it walks past EOF without seeing
    // the closing quote). tsc reports both shapes uniformly as TS1002
    // with sentence-case ("Unterminated string literal.") — match that
    // exactly so exact-baseline fixtures like `scannerStringLiterals`
    // ratchet through.
    if (std.mem.eql(u8, message, "unterminated string literal") or
        std.mem.eql(u8, message, "unterminated string literal at EOF"))
    {
        return .{ .code = 1002, .message = "Unterminated string literal." };
    }
    // TS1126 — backslash immediately before EOF inside a string
    // literal. tsc emits "Unexpected end of text." instead of the
    // generic TS1002 for this specific shape. Mirrors
    // `unterminatedStringLiteralWithBackslash1.ts(1,3)`.
    if (std.mem.eql(u8, message, "Unexpected end of text.")) {
        return .{ .code = 1126, .message = "Unexpected end of text." };
    }
    if (std.mem.eql(u8, message, "'*/' expected") or std.mem.eql(u8, message, "'*/' expected.")) {
        return .{ .code = 1010, .message = "'*/' expected." };
    }
    if (std.mem.eql(u8, message, "Numeric separators are not allowed here.")) {
        return .{ .code = 6188, .message = message };
    }
    if (std.mem.eql(u8, message, "Multiple consecutive numeric separators are not permitted.")) {
        return .{ .code = 6189, .message = message };
    }
    if (std.mem.eql(u8, message, "An identifier or keyword cannot immediately follow a numeric literal.")) {
        return .{ .code = 1351, .message = message };
    }
    if (std.mem.eql(u8, message, "A bigint literal cannot use exponential notation.")) {
        return .{ .code = 1352, .message = message };
    }
    if (std.mem.eql(u8, message, "A bigint literal must be an integer.")) {
        return .{ .code = 1353, .message = message };
    }
    if (std.mem.eql(u8, message, "Digit expected.")) {
        return .{ .code = 1124, .message = message };
    }
    if (std.mem.eql(u8, message, "Hexadecimal digit expected.")) {
        return .{ .code = 1125, .message = message };
    }
    if (std.mem.eql(u8, message, "Binary digit expected.")) {
        return .{ .code = 1177, .message = message };
    }
    if (std.mem.eql(u8, message, "Octal digit expected.")) {
        return .{ .code = 1178, .message = message };
    }
    if (std.mem.eql(u8, message, "Unterminated Unicode escape sequence.")) {
        return .{ .code = 1199, .message = message };
    }
    // TS1198 — `\u{N}` extended unicode escape whose codepoint
    // exceeds the Unicode Scalar Value cap (0x10FFFF). Scanner
    // emits at the first hex digit so `(line, col)` matches the
    // upstream baseline (`unicodeExtendedEscapesIn{Strings,Templates}07/12`).
    if (std.mem.eql(u8, message, "An extended Unicode escape value must be between 0x0 and 0x10FFFF inclusive.")) {
        return .{ .code = 1198, .message = message };
    }
    // Sentence-case + TS1002 for the scanner's lowercase
    // "unterminated string literal" messages. Mirrors tsc which
    // emits `Unterminated string literal.` when a string token
    // hits EOL/EOF without its closing quote — fixture
    // `unicodeExtendedEscapesInStrings25` baselines this exact
    // text/code pair.
    if (std.mem.eql(u8, message, "unterminated string literal") or
        std.mem.eql(u8, message, "unterminated string literal at EOF"))
    {
        return .{ .code = 1002, .message = "Unterminated string literal." };
    }
    if (std.mem.eql(u8, message, "Unexpected '}'. Did you mean to escape it with backslash?")) {
        return .{ .code = 1508, .message = message };
    }
    if (std.mem.startsWith(u8, message, "Octal escape sequences are not allowed. Use the syntax ")) {
        return .{ .code = 1487, .message = message };
    }
    if (std.mem.startsWith(u8, message, "Escape sequence '") and
        std.mem.endsWith(u8, message, "' is not allowed."))
    {
        return .{ .code = 1488, .message = message };
    }
    // TS1499 — invalid regex flag character (anything outside the
    // ES2024 set g/i/m/s/u/y/d/v). Scanner emits at the offending
    // flag column so the (line, col) anchor matches tsc.
    if (std.mem.eql(u8, message, "Unknown regular expression flag.")) {
        return .{ .code = 1499, .message = message };
    }
    if (std.mem.eql(u8, message, "File appears to be binary.")) {
        return .{ .code = 1490, .message = message };
    }
    if (std.mem.eql(u8, message, "Merge conflict marker encountered.")) {
        return .{ .code = 1185, .message = message };
    }
    if (std.mem.eql(u8, message, "'#!' can only be used at the start of a file.")) {
        return .{ .code = 18026, .message = message };
    }
    return .{ .message = message };
}

fn scannerDiagnosticIsInvalidStringTemplateEscape(d: NormalizedScannerDiagnostic) bool {
    return switch (d.code) {
        1125, 1127, 1199, 1487, 1488 => true,
        else => false,
    };
}

fn tsxScannerDiagnosticPos(source: []const u8, is_tsx: bool, code: u32, original: u32) u32 {
    if (!is_tsx or code != 1002 or original == 0) return original;
    var pos: usize = @min(@as(usize, original), source.len);
    if (pos > 0 and source[pos - 1] == '\n') pos -= 1;
    if (pos > 0 and source[pos - 1] == '\r') pos -= 1;
    return @intCast(pos);
}

fn isJsxTagNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isJsxTagNameCont(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c == '-' or c == '.' or c == ':';
}

fn prevAllowsJsxOrRegex(source: []const u8, pos: usize) bool {
    var j = pos;
    while (j > 0 and (source[j - 1] == ' ' or source[j - 1] == '\t' or source[j - 1] == '\r' or source[j - 1] == '\n')) {
        j -= 1;
    }
    if (j == 0) return true;
    const prev = source[j - 1];
    switch (prev) {
        '(', '[', '{', ',', ';', ':', '?', '!', '&', '|', '^', '+', '-', '*', '%', '~', '=', '>' => return true,
        else => {},
    }
    if (std.ascii.isAlphanumeric(prev) or prev == '_' or prev == '$') {
        var start = j;
        while (start > 0 and (std.ascii.isAlphanumeric(source[start - 1]) or source[start - 1] == '_' or source[start - 1] == '$')) {
            start -= 1;
        }
        const word = source[start..j];
        const kws = [_][]const u8{ "return", "yield", "await", "throw", "case", "default", "of", "in", "else", "do", "export", "void", "typeof", "delete", "new" };
        for (kws) |kw| {
            if (std.mem.eql(u8, word, kw)) return true;
        }
    }
    return false;
}

fn jsxOpeningTagHasClosingOrSelfClose(source: []const u8, lt_pos: usize) bool {
    if (lt_pos + 1 >= source.len) return false;
    if (source[lt_pos + 1] == '>') {
        // Fragment `<>`: check for a matching `</>` later in the source.
        return std.mem.indexOf(u8, source[lt_pos + 2 ..], "</>") != null;
    }
    if (!isJsxTagNameStart(source[lt_pos + 1])) return false;
    var name_end = lt_pos + 2;
    while (name_end < source.len and isJsxTagNameCont(source[name_end])) : (name_end += 1) {}
    const tag_name = source[lt_pos + 1 .. name_end];
    if (name_end < source.len) {
        const after = source[name_end];
        if (after != '>' and after != '/' and after != '<' and
            after != ' ' and after != '\t' and after != '\r' and after != '\n')
        {
            return false;
        }
    }
    // Scan forward through the opening tag (respecting strings and `{...}` / `<...>`).
    var k = name_end;
    var angle_depth: u32 = 0;
    var brace_depth: u32 = 0;
    var q: u8 = 0;
    while (k < source.len) : (k += 1) {
        const ch = source[k];
        if (q != 0) {
            if (brace_depth > 0 and ch == '\\' and k + 1 < source.len) {
                k += 1;
            } else if (ch == q) {
                q = 0;
            }
            continue;
        }
        if (ch == '"' or ch == '\'' or (brace_depth > 0 and ch == '`')) {
            q = ch;
            continue;
        }
        if (ch == '{') {
            brace_depth += 1;
            continue;
        }
        if (ch == '}' and brace_depth > 0) {
            brace_depth -= 1;
            continue;
        }
        if (brace_depth > 0) continue;
        if (ch == '<') {
            angle_depth += 1;
            continue;
        }
        if (ch == '>') {
            if (angle_depth > 0) {
                angle_depth -= 1;
                continue;
            }
            // Self-closing tag `<Tag ... />`: unconditionally JSX!
            if (k > lt_pos and source[k - 1] == '/') return true;
            // Opening tag `<Tag ...>`: require a matching `</Tag` later so
            // TypeScript type assertions (`<Foo>x`) and generic arrows
            // (`<T>(x) => x`) are not mistaken for JSX.
            var search = k + 1;
            while (std.mem.indexOfPos(u8, source, search, "</")) |close_idx| {
                const rest = source[close_idx + 2 ..];
                if (std.mem.startsWith(u8, rest, tag_name)) {
                    const after_close = close_idx + 2 + tag_name.len;
                    if (after_close < source.len) {
                        const ac = source[after_close];
                        if (ac == '>' or ac == ' ' or ac == '\t' or ac == '\r' or ac == '\n') return true;
                    }
                }
                search = close_idx + 2;
            }
            return false;
        }
    }
    return false;
}

/// Sanitize backslashes that appear strictly inside genuine JSX text regions
/// or before closing quotes of JSX attribute string literals, without ever
/// mutating ordinary TypeScript strings, template literals, comments, or
/// regex literals.
fn sanitizeTsxLexSource(gpa: std.mem.Allocator, source: []const u8) ![]u8 {
    var out = try gpa.dupe(u8, source);
    errdefer gpa.free(out);

    const Mode = enum { code, jsx_tag, jsx_text, template };
    const Frame = struct {
        mode: Mode,
        brace_depth: u32 = 0,
        jsx_depth: u32 = 0,
    };

    var stack: std.ArrayListUnmanaged(Frame) = .empty;
    defer stack.deinit(gpa);

    var mode: Mode = .code;
    var brace_depth: u32 = 0;
    var jsx_depth: u32 = 0;
    var jsx_attr_quote: u8 = 0;
    var tag_angle_depth: u32 = 0;

    var i: usize = 0;
    while (i < out.len) {
        const c = out[i];
        switch (mode) {
            .code => {
                // Skip single-line comments.
                if (c == '/' and i + 1 < out.len and out[i + 1] == '/') {
                    i += 2;
                    while (i < out.len and out[i] != '\n' and out[i] != '\r') : (i += 1) {}
                    continue;
                }
                // Skip block comments.
                if (c == '/' and i + 1 < out.len and out[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < out.len and !(out[i] == '*' and out[i + 1] == '/')) : (i += 1) {}
                    if (i + 1 < out.len) i += 2 else i = out.len;
                    continue;
                }
                // Skip JS string literals completely untouched (respecting `\` escapes).
                if (c == '"' or c == '\'') {
                    const q = c;
                    i += 1;
                    while (i < out.len) : (i += 1) {
                        if (out[i] == '\\') {
                            i += 1;
                            if (i >= out.len) break;
                            continue;
                        }
                        if (out[i] == q or out[i] == '\n' or out[i] == '\r') {
                            if (out[i] == q) i += 1;
                            break;
                        }
                    }
                    continue;
                }
                // Enter template literal mode so `${...}` interpolations are tracked properly.
                if (c == '`') {
                    try stack.append(gpa, .{ .mode = .code, .brace_depth = brace_depth, .jsx_depth = jsx_depth });
                    mode = .template;
                    i += 1;
                    continue;
                }
                // Skip regex literals completely untouched when `/` starts an expression.
                if (c == '/' and prevAllowsJsxOrRegex(out, i)) {
                    var j = i + 1;
                    var in_class = false;
                    var closed = false;
                    while (j < out.len) : (j += 1) {
                        const rc = out[j];
                        if (rc == '\n' or rc == '\r') break;
                        if (rc == '\\') {
                            j += 1;
                            if (j >= out.len) break;
                            continue;
                        }
                        if (rc == '[') {
                            in_class = true;
                        } else if (rc == ']' and in_class) {
                            in_class = false;
                        } else if (rc == '/' and !in_class) {
                            closed = true;
                            j += 1;
                            break;
                        }
                    }
                    if (closed) {
                        i = j;
                        continue;
                    }
                }
                if (c == '{') {
                    brace_depth += 1;
                    i += 1;
                    continue;
                }
                if (c == '}') {
                    if (brace_depth > 0) {
                        brace_depth -= 1;
                    } else if (stack.items.len > 0) {
                        const parent = stack.pop().?;
                        mode = parent.mode;
                        brace_depth = parent.brace_depth;
                        jsx_depth = parent.jsx_depth;
                    }
                    // Ordinary unmatched or top-level `}` in TS code stays in `.code`.
                    i += 1;
                    continue;
                }
                if (c == '<' and prevAllowsJsxOrRegex(out, i) and jsxOpeningTagHasClosingOrSelfClose(out, i)) {
                    if (i + 1 < out.len and out[i + 1] == '>') {
                        jsx_depth += 1;
                        mode = .jsx_text;
                        i += 2;
                        continue;
                    }
                    mode = .jsx_tag;
                    jsx_attr_quote = 0;
                    tag_angle_depth = 0;
                    i += 1;
                    continue;
                }
                i += 1;
            },
            .template => {
                if (c == '\\') {
                    i += 2;
                    continue;
                }
                if (c == '`') {
                    if (stack.items.len > 0) {
                        const parent = stack.pop().?;
                        mode = parent.mode;
                        brace_depth = parent.brace_depth;
                        jsx_depth = parent.jsx_depth;
                    } else {
                        mode = .code;
                    }
                    i += 1;
                    continue;
                }
                if (c == '$' and i + 1 < out.len and out[i + 1] == '{') {
                    try stack.append(gpa, .{ .mode = .template, .brace_depth = brace_depth, .jsx_depth = jsx_depth });
                    mode = .code;
                    brace_depth = 0;
                    i += 2;
                    continue;
                }
                i += 1;
            },
            .jsx_tag => {
                if (jsx_attr_quote != 0) {
                    if (c == '\\' and i + 1 < out.len and out[i + 1] == jsx_attr_quote) {
                        out[i] = ' ';
                        i += 1;
                        continue;
                    }
                    if (c == jsx_attr_quote) jsx_attr_quote = 0;
                    i += 1;
                    continue;
                }
                if (c == '"' or c == '\'') {
                    jsx_attr_quote = c;
                    i += 1;
                    continue;
                }
                if (c == '{') {
                    try stack.append(gpa, .{ .mode = .jsx_tag, .brace_depth = brace_depth, .jsx_depth = jsx_depth });
                    mode = .code;
                    brace_depth = 0;
                    i += 1;
                    continue;
                }
                if (c == '<') {
                    tag_angle_depth += 1;
                    i += 1;
                    continue;
                }
                if (c == '>') {
                    if (tag_angle_depth > 0) {
                        tag_angle_depth -= 1;
                        i += 1;
                        continue;
                    }
                    const self_closing = i > 0 and out[i - 1] == '/';
                    if (self_closing) {
                        mode = if (jsx_depth > 0) .jsx_text else .code;
                    } else {
                        jsx_depth += 1;
                        mode = .jsx_text;
                    }
                    i += 1;
                    continue;
                }
                i += 1;
            },
            .jsx_text => {
                if (c == '<') {
                    if (i + 1 < out.len and out[i + 1] == '/') {
                        // Closing JSX tag `</...>`: advance to `>` and pop a JSX element level.
                        i += 2;
                        while (i < out.len and out[i] != '>') : (i += 1) {}
                        if (i < out.len) i += 1;
                        if (jsx_depth > 0) jsx_depth -= 1;
                        if (jsx_depth == 0) mode = .code;
                        continue;
                    }
                    if (i + 1 < out.len and out[i + 1] == '>') {
                        jsx_depth += 1;
                        i += 2;
                        continue;
                    }
                    if (i + 1 < out.len and isJsxTagNameStart(out[i + 1])) {
                        mode = .jsx_tag;
                        jsx_attr_quote = 0;
                        tag_angle_depth = 0;
                        i += 1;
                        continue;
                    }
                    i += 1;
                    continue;
                }
                if (c == '{') {
                    try stack.append(gpa, .{ .mode = .jsx_text, .brace_depth = brace_depth, .jsx_depth = jsx_depth });
                    mode = .code;
                    brace_depth = 0;
                    i += 1;
                    continue;
                }
                if (c == '\\') {
                    out[i] = ' ';
                }
                i += 1;
            },
        }
    }
    return out;
}

fn sourceIsUncheckedJs(source: []const u8) bool {
    return sourceIsUncheckedJsAtPos(source, 0, false, false);
}

fn sourceIsUncheckedJsAtPos(source: []const u8, pos: usize, allow_js_enabled: bool, check_js_enabled: bool) bool {
    const allow_js = allow_js_enabled or (directiveBool(source, "allowJs") orelse false);
    if (!allow_js) return false;
    if (check_js_enabled) return false;
    if (directiveBool(source, "checkJs") orelse false) return false;
    if (sourceHasTsCheck(source)) return false;
    const filename = virtualFilenameAtPos(source, pos) orelse return virtualFilenameIsJs(source);
    return virtualFilenameValueIsJsLike(filename);
}

/// True when the fixture sets `// @checkJS: false` (or `@checkJs: false`)
/// explicitly — tsc treats this as a stronger opt-out that ALSO
/// suppresses binder/grammar-shape diagnostics (like TS2451) that would
/// otherwise surface under bare `// @allowJS: true`. Mirrors the
/// upstream baseline split between `plainJSRedeclare` (no `@checkJS`,
/// emits TS2451) and `plainJSRedeclare3` (`@checkJS: false`, clean).
fn sourceExplicitlyDisablesCheckJs(source: []const u8) bool {
    const v = directiveBool(source, "checkJs") orelse return false;
    return !v;
}

fn parserDiagnosticSurvivesParseErrors(diagnostic: ts_parser.Diagnostic, source: []const u8) bool {
    return switch (diagnostic.code) {
        1029,
        1030,
        1036,
        1048,
        1089,
        1101,
        1104,
        1105,
        1107,
        1115,
        1116,
        1123,
        1163,
        1184,
        1210,
        1215,
        1255,
        17012,
        18010,
        18019,
        => true,
        1155 => diagnosticLineContainsText(source, diagnostic.pos, "export const"),
        1212, 1214 => std.mem.indexOf(u8, diagnostic.message, "'yield'") != null,
        1031 => diagnosticLineContainsPrivateIdentifier(source, diagnostic.pos) or
            std.mem.indexOf(u8, diagnostic.message, "'declare' modifier") != null,
        1042 => diagnosticLineContainsPrivateIdentifier(source, diagnostic.pos),
        else => false,
    };
}

fn diagnosticLineContainsText(source: []const u8, pos: usize, needle: []const u8) bool {
    if (pos > source.len) return false;
    const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..pos], '\n')) |index| index + 1 else 0;
    const line_end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
    return std.mem.indexOf(u8, source[line_start..line_end], needle) != null;
}

fn diagnosticLineContainsPrivateIdentifier(source: []const u8, pos: usize) bool {
    return diagnosticLineContainsText(source, pos, "#");
}

fn checkerDiagnosticSurfacesInUncheckedJs(code: u32, message: []const u8, source: []const u8) bool {
    if (plainJsGrammarDiagnosticCode(code)) return true;
    if (code == ts_checker.check.TsCodes.private_name_not_declared) return true;
    if (code == ts_checker.check.TsCodes.property_does_not_exist and std.mem.indexOf(u8, message, "'#") != null) return true;
    if (code == ts_checker.check.TsCodes.await_only_in_async) return true;
    // TS8037 — "Type satisfaction expressions can only be used in
    // TypeScript files." ALWAYS surfaces in JS files (with or without
    // `--checkJs`) because it flags TS syntax that isn't valid
    // JavaScript at all, independent of type checking. Mirrors tsc
    // which emits this unconditionally for JS sources. Fires for
    // `typeSatisfaction_js`.
    if (code == ts_checker.check.TsCodes.ts_only_satisfies_in_js) return true;
    // TS8004 — generic declarations (`function f<T>() {}` /
    // `class C<T> {}`) are TS-only syntax in JS files. Like TS8037,
    // this surfaces under bare `--allowJs` without `--checkJs`.
    if (code == ts_checker.check.TsCodes.ts_only_type_parameter_in_js) return true;
    // TS8017 — bodyless function, constructor, and method signatures
    // are parsed in JS files but rejected as TS-only syntax by
    // `getJSSyntacticDiagnosticsForFile`, independent of `checkJs`.
    if (code == ts_checker.check.TsCodes.ts_only_signature_decl_in_js) return true;
    // TS2839 — strict equality between fresh object/array/function
    // references is reported even in unchecked `--allowJs` files.
    // Mirrors `plainJSTypeErrors`, where `{} === {}` errors while
    // loose `{} == {}` stays accepted.
    if (code == ts_checker.check.TsCodes.object_reference_comparison) return true;
    // TS2451 — cross-declaration block-scoped duplicates fire as
    // binder/grammar errors in tsc even under `--allowJs` without
    // `--checkJs`. Suppressed only when the fixture explicitly opts
    // out with `// @checkJS: false`. Mirrors fixtures
    // `plainJSRedeclare` (emits) vs `plainJSRedeclare3` (clean).
    if (code == ts_checker.check.TsCodes.cannot_redeclare_block_scoped) {
        return !sourceExplicitlyDisablesCheckJs(source);
    }
    // TS2528 — duplicate default exports are binder/module-shape
    // diagnostics, so they still surface in `allowJs` files even
    // without `checkJs`. Explicit `@checkJS: false` keeps the stronger
    // opt-out behavior used by other binder diagnostics above.
    if (code == ts_checker.check.TsCodes.multiple_default_exports) {
        return !sourceExplicitlyDisablesCheckJs(source);
    }
    if (code == ts_checker.check.TsCodes.subsequent_var_type_mismatch) {
        return virtualFilenameHasTs(source) and !sourceExplicitlyDisablesCheckJs(source);
    }
    return false;
}

/// Checker-side subset of tsgo's compiler.program `plainJSErrors` set.
/// Parser diagnostics bypass this filter; these entries are grammar or
/// binder-shape diagnostics that Home currently produces during checking and
/// TypeScript retains even when `allowJs` is enabled without `checkJs`.
fn plainJsGrammarDiagnosticCode(code: u32) bool {
    return switch (code) {
        1005,
        1009,
        1013,
        1014,
        1029,
        1030,
        1031,
        1042,
        1044,
        1048,
        1049,
        1053,
        1054,
        1089,
        1090,
        1091,
        1097,
        1104,
        1105,
        1106,
        1107,
        1113,
        1114,
        1115,
        1116,
        1123,
        1155,
        1156,
        1162,
        1171,
        1172,
        1174,
        1182,
        1184,
        1186,
        1188,
        1189,
        1190,
        1191,
        1193,
        1197,
        1200,
        1211,
        1248,
        1255,
        1258,
        1308,
        1312,
        1325,
        1341,
        1358,
        1368,
        1450,
        1451,
        1473,
        1474,
        18006,
        18013,
        18016,
        18028,
        18038,
        18041,
        2410,
        2462,
        2480,
        2492,
        2501,
        2566,
        2803,
        5076,
        8009,
        8012,
        => true,
        else => false,
    };
}

fn diagnosticLineHasTsIgnore(source: []const u8, pos: usize) bool {
    const diag_line = byteOffsetToLine(source, pos);
    if (diag_line == 0) return false;
    var line_no: u32 = 0;
    var pending_ignore = false;
    var i: usize = 0;
    while (true) {
        const line_start = i;
        var line_end = line_start;
        while (line_end < source.len and source[line_end] != '\n') : (line_end += 1) {}
        var line = source[line_start..line_end];
        line = std.mem.trim(u8, line, " \t\r");
        const is_blank = line.len == 0;
        const is_ignore = lineHasDirective(line, "@ts-ignore");
        const is_expect = lineHasDirective(line, "@ts-expect-error");
        const is_directive = is_ignore or is_expect or lineHasDirective(line, "@ts-nocheck");
        if (is_ignore) pending_ignore = true;
        if (!is_blank and !is_directive) {
            if (pending_ignore and line_no == diag_line) return true;
            pending_ignore = false;
        }
        if (line_no >= diag_line or line_end >= source.len) break;
        i = line_end + 1;
        line_no += 1;
    }
    return false;
}

fn lineHasDirective(line: []const u8, directive: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "//")) return false;
    const rest = std.mem.trim(u8, line[2..], " \t");
    return std.mem.startsWith(u8, rest, directive);
}

fn byteOffsetToLine(source: []const u8, pos: usize) u32 {
    const limit = @min(pos, source.len);
    var line: u32 = 0;
    for (source[0..limit]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

/// Whether a JavaScript file is type-checked, following typescript-go's
/// `IsCheckJSEnabledForFile`: a file-level `// @ts-check` (or the
/// conformance `// @checkJs:` directive) wins over the project's `checkJs`.
/// An unchecked file reports only the plain-JS diagnostics
/// (`checkerDiagnosticSurfacesInUncheckedJs`); `// @ts-nocheck` is handled
/// by the checker.
pub fn jsSourceIsTypeChecked(source: []const u8, check_js: bool) bool {
    if (sourceHasTsCheck(source)) return true;
    if (directiveBool(source, "checkJs")) |on| return on;
    return check_js;
}

fn sourceHasTsCheck(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "@ts-check") != null;
}

fn virtualFilenameIsJs(source: []const u8) bool {
    var fallback_is_js = false;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const marker = directiveValueStart(line, "filename") orelse continue;
        const value = std.mem.trim(u8, marker, " \t");
        if (!virtualFilenameValueIsCode(value)) continue;
        const is_js = virtualFilenameValueIsJsLike(value);
        if (!virtualPathIsNodeModules(value)) return is_js;
        fallback_is_js = is_js;
    }
    return fallback_is_js;
}

fn virtualFilenameAtPos(source: []const u8, pos: usize) ?[]const u8 {
    var offset: usize = 0;
    var last_filename: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        if (offset > pos) break;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (directiveValueStart(line, "filename")) |marker| {
            const value = std.mem.trim(u8, marker, " \t");
            if (virtualFilenameValueIsCode(value)) last_filename = value;
        }
        offset += raw_line.len + 1;
    }
    return last_filename;
}

fn virtualFilenameValueIsCode(value: []const u8) bool {
    return virtualFilenameValueIsJsLike(value) or
        std.mem.endsWith(u8, value, ".ts") or
        std.mem.endsWith(u8, value, ".tsx") or
        std.mem.endsWith(u8, value, ".mts") or
        std.mem.endsWith(u8, value, ".cts") or
        std.mem.endsWith(u8, value, ".hm") or
        std.mem.endsWith(u8, value, ".home");
}

fn virtualFilenameValueIsJsLike(value: []const u8) bool {
    return std.mem.endsWith(u8, value, ".js") or
        std.mem.endsWith(u8, value, ".jsx") or
        std.mem.endsWith(u8, value, ".mjs") or
        std.mem.endsWith(u8, value, ".cjs");
}

fn virtualFilenameHasTs(source: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const marker = directiveValueStart(line, "filename") orelse continue;
        const value = std.mem.trim(u8, marker, " \t");
        if (std.mem.endsWith(u8, value, ".ts") or
            std.mem.endsWith(u8, value, ".tsx") or
            std.mem.endsWith(u8, value, ".mts") or
            std.mem.endsWith(u8, value, ".cts"))
        {
            return true;
        }
    }
    return false;
}

fn pathIsJsLike(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".js") or
        std.mem.endsWith(u8, path, ".jsx") or
        std.mem.endsWith(u8, path, ".mjs") or
        std.mem.endsWith(u8, path, ".cjs");
}

fn pathIsJsonModule(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".json");
}

fn pathIsDeclarationLike(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, ".d.ts")) return true;
    if (std.mem.endsWith(u8, path, ".d.mts")) return true;
    if (std.mem.endsWith(u8, path, ".d.cts")) return true;
    if (std.mem.endsWith(u8, path, ".d.hm")) return true;
    if (std.mem.endsWith(u8, path, ".d.home")) return true;
    return std.mem.endsWith(u8, path, ".ts") and std.mem.indexOf(u8, path, ".d.") != null;
}

/// True when the source is a multi-file fixture (`// @filename:` virtual
/// sections) and at least one section names a non-declaration code file
/// (`.ts`/`.tsx`/`.js`/`.jsx`/`.mts`/`.cts`/`.mjs`/`.cjs`/`.hm`/`.home`).
///
/// The whole-buffer `is_declaration_file` parse flag is derived from
/// `importer_path`, which for a multi-file fixture only describes the FIRST
/// virtual section. When that first section is a `.d.ts` neighbour but a
/// later section is real `.tsx`/`.ts` code (e.g. `tsxDynamicTagName8`:
/// `react.d.ts` then `app.tsx`), treating the concatenated buffer as ambient
/// falsely fires parse/check diagnostics like TS1039 on class-field
/// initializers in the non-ambient section. Per-section declaration-ness is
/// already handled downstream by the checker's `@filename:` scan, so suppress
/// the whole-file override in that case.
fn sourceHasNonDeclarationVirtualSection(source: []const u8) bool {
    var line_start: usize = 0;
    while (line_start < source.len) {
        const line_end = std.mem.indexOfScalarPos(u8, source, line_start, '\n') orelse source.len;
        const line = source[line_start..line_end];
        const marker = std.mem.indexOf(u8, line, "@filename:") orelse
            std.mem.indexOf(u8, line, "@Filename:");
        if (marker) |m| {
            const name = std.mem.trim(u8, line[m + "@filename:".len ..], " \t\r");
            if ((pathIsJsLike(name) or
                std.mem.endsWith(u8, name, ".ts") or
                std.mem.endsWith(u8, name, ".tsx") or
                std.mem.endsWith(u8, name, ".mts") or
                std.mem.endsWith(u8, name, ".cts") or
                std.mem.endsWith(u8, name, ".hm") or
                std.mem.endsWith(u8, name, ".home")) and
                !pathIsDeclarationLike(name))
            {
                return true;
            }
        }
        if (line_end >= source.len) break;
        line_start = line_end + 1;
    }
    return false;
}

fn firstCsvField(s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, ',')) |c| return s[0..c];
    return s;
}

fn virtualPathIsNodeModules(path: []const u8) bool {
    var p = path;
    while (std.mem.startsWith(u8, p, "/")) p = p[1..];
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    return std.mem.startsWith(u8, p, "node_modules/") or
        std.mem.indexOf(u8, p, "/node_modules/") != null;
}

fn appendJsonModuleValidationDiagnostics(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    path: []const u8,
) CompileError!void {
    if (!pathIsJsonModule(path) or sourceHasNonDeclarationVirtualSection(source)) return;
    var i: usize = 0;
    while (i < source.len) {
        i = skipJsonTrivia(source, i);
        if (i >= source.len) break;
        i = try validateJsonModuleValue(gpa, c, source, i);
    }
}

fn validateJsonModuleValue(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    start: usize,
) CompileError!usize {
    var i = skipJsonTrivia(source, start);
    if (i >= source.len) return i;
    switch (source[i]) {
        '{' => return try validateJsonModuleObject(gpa, c, source, i + 1),
        '[' => return try validateJsonModuleArray(gpa, c, source, i + 1),
        '"' => return jsonStringEnd(source, i, '"') orelse (i + 1),
        '\'' => {
            try appendJsonDoubleQuoteDiagnostic(gpa, c, @intCast(i), 1);
            return jsonStringEnd(source, i, '\'') orelse (i + 1);
        },
        '-' => {
            i += 1;
            while (i < source.len and std.ascii.isDigit(source[i])) i += 1;
            return i;
        },
        else => {
            while (i < source.len and
                source[i] != ',' and
                source[i] != '}' and
                source[i] != ']')
            {
                i += 1;
            }
            return i;
        },
    }
}

fn validateJsonModuleObject(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    start: usize,
) CompileError!usize {
    var i = start;
    while (i < source.len) {
        i = skipJsonTrivia(source, i);
        if (i >= source.len) return i;
        if (source[i] == '}') return i + 1;
        if (source[i] == ',') {
            i += 1;
            continue;
        }

        if (source[i] != '"') {
            const key_end = jsonModuleInvalidObjectKeyEnd(source, i);
            try appendJsonDoubleQuoteDiagnostic(gpa, c, @intCast(i), @intCast(@max(@as(usize, 1), key_end - i)));
            i = key_end;
        } else {
            i = jsonStringEnd(source, i, '"') orelse (i + 1);
        }

        i = skipJsonTrivia(source, i);
        if (i < source.len and source[i] == ':') {
            i = try validateJsonModuleValue(gpa, c, source, i + 1);
        }
    }
    return i;
}

fn validateJsonModuleArray(
    gpa: std.mem.Allocator,
    c: *Compilation,
    source: []const u8,
    start: usize,
) CompileError!usize {
    var i = start;
    while (i < source.len) {
        i = skipJsonTrivia(source, i);
        if (i >= source.len) return i;
        if (source[i] == ']') return i + 1;
        if (source[i] == ',') {
            i += 1;
            continue;
        }
        i = try validateJsonModuleValue(gpa, c, source, i);
    }
    return i;
}

fn jsonModuleInvalidObjectKeyEnd(source: []const u8, start: usize) usize {
    if (start < source.len and source[start] == '\'') {
        return jsonStringEnd(source, start, '\'') orelse (start + 1);
    }
    var i = start;
    while (i < source.len and
        source[i] != ':' and
        source[i] != ',' and
        source[i] != '}')
    {
        i += 1;
    }
    return i;
}

fn appendJsonDoubleQuoteDiagnostic(
    gpa: std.mem.Allocator,
    c: *Compilation,
    pos_byte: u32,
    span_len: u32,
) CompileError!void {
    try c.diagnostics.append(gpa, .{
        .phase = .parse,
        .is_syntactic = true,
        .pos = pos_byte,
        .line = 0,
        .span_len = span_len,
        .code = 1327,
        .message = try gpa.dupe(u8, "String literal with double quotes expected."),
    });
    c.has_errors = true;
}

fn skipJsonTrivia(source: []const u8, start: usize) usize {
    var i = start;
    while (i < source.len) {
        switch (source[i]) {
            ' ', '\t', '\r', '\n' => i += 1,
            '/' => {
                if (i + 1 < source.len and source[i + 1] == '/') {
                    i += 2;
                    while (i < source.len and source[i] != '\n') i += 1;
                } else if (i + 1 < source.len and source[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < source.len and !(source[i] == '*' and source[i + 1] == '/')) i += 1;
                    if (i + 1 < source.len) i += 2;
                } else {
                    return i;
                }
            },
            else => return i,
        }
    }
    return i;
}

fn jsonStringEnd(source: []const u8, quote: usize, quote_char: u8) ?usize {
    var i = quote + 1;
    while (i < source.len) : (i += 1) {
        if (source[i] == '\\') {
            i += 1;
            continue;
        }
        if (source[i] == quote_char) return i + 1;
    }
    return null;
}

fn directiveBool(source: []const u8, name: []const u8) ?bool {
    if (!sourceMayContainAtDirective(source, name, false)) return null;
    var lines: DirectiveLines = .{ .source = source };
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const marker = directiveValueStart(line, name) orelse continue;
        const value = std.mem.trim(u8, marker, " \t");
        if (std.mem.startsWith(u8, value, ":")) {
            const rest = std.mem.trim(u8, value[1..], " \t");
            if (parseBoolWord(rest)) |b| return b;
        } else if (parseBoolWord(value)) |b| {
            return b;
        }
    }
    return null;
}

fn directiveValueStart(line: []const u8, name: []const u8) ?[]const u8 {
    const at = std.mem.indexOfScalar(u8, line, '@') orelse return null;
    const after_at = line[at + 1 ..];
    if (after_at.len < name.len) return null;
    if (!std.ascii.eqlIgnoreCase(after_at[0..name.len], name)) return null;
    if (after_at.len > name.len and isDirectiveNameChar(after_at[name.len])) return null;
    return after_at[name.len..];
}

fn parseBoolWord(value: []const u8) ?bool {
    var end: usize = 0;
    while (end < value.len and std.ascii.isAlphabetic(value[end])) : (end += 1) {}
    const word = value[0..end];
    if (std.ascii.eqlIgnoreCase(word, "true")) return true;
    if (std.ascii.eqlIgnoreCase(word, "false")) return false;
    return null;
}

fn isDirectiveNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "driver: runtime emission erases types while checked compilation retains diagnostics" {
    const source = "const answer: number = 'runtime'; answer;";
    var prepared = try prepareSource(T.allocator, source, .{});
    defer {
        prepared.deinit();
        T.allocator.destroy(prepared);
    }
    const js = try emitPreparedSource(prepared, .{ .module_kind = .commonjs });
    defer T.allocator.free(js);
    try T.expect(std.mem.indexOf(u8, js, ": number") == null);
    try T.expect(std.mem.indexOf(u8, js, "runtime") != null);
    try T.expect(!prepared.checked_types_ready);
    var checked = try compileSource(T.allocator, source, .{ .no_emit = true });
    defer {
        checked.deinit();
        T.allocator.destroy(checked);
    }
    var saw_type_error = false;
    for (checked.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 2322) saw_type_error = true;
    }
    try T.expect(saw_type_error);
}

test "driver: runtime emission rejects recovered syntax" {
    for ([_][]const u8{ "const = ;", "const text = 'unterminated" }) |source| {
        var prepared = try prepareSource(T.allocator, source, .{});
        defer {
            prepared.deinit();
            T.allocator.destroy(prepared);
        }
        try T.expectError(error.ParseError, emitPreparedSource(prepared, .{}));
    }
}

test "driver: runtime emission preserves empty if bodies and checked grammar diagnostics" {
    const source = "let value = 0; if (false); else value = 42;";
    var prepared = try prepareSource(T.allocator, source, .{});
    defer {
        prepared.deinit();
        T.allocator.destroy(prepared);
    }
    try T.expect(!prepared.has_syntactic_parse_diagnostics);
    const js = try emitPreparedSource(prepared, .{});
    defer T.allocator.free(js);
    try T.expect(std.mem.indexOf(u8, js, "else") != null);
    var checked = try compileSource(T.allocator, source, .{ .no_emit = true });
    defer {
        checked.deinit();
        T.allocator.destroy(checked);
    }
    var saw_grammar_error = false;
    for (checked.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 1313) saw_grammar_error = true;
    }
    try T.expect(saw_grammar_error);
}

test "driver: runtime emission permits Annex B regex decimal escapes while retaining TS1533/TS1534" {
    const source = "const a = /(x)\\2/; const b = /x\\1/;";
    var prepared = try prepareSource(T.allocator, source, .{});
    defer {
        prepared.deinit();
        T.allocator.destroy(prepared);
    }
    try T.expect(!prepared.has_syntactic_parse_diagnostics);
    const js = try emitPreparedSource(prepared, .{});
    defer T.allocator.free(js);
    try T.expect(std.mem.indexOf(u8, js, "/(x)\\2/") != null);
    try T.expect(std.mem.indexOf(u8, js, "/x\\1/") != null);

    var checked = try compileSource(T.allocator, source, .{ .no_emit = true });
    defer {
        checked.deinit();
        T.allocator.destroy(checked);
    }
    var saw_1533 = false;
    var saw_1534 = false;
    for (checked.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 1533) saw_1533 = true;
        if (diagnostic.code == 1534) saw_1534 = true;
    }
    try T.expect(saw_1533);
    try T.expect(saw_1534);
}

test {
    _ = @import("directive_lines.zig");
    _ = source_owners;
}

test "driver: candidate directive lines preserve parser-specific precedence" {
    const Case = struct {
        source: []const u8,
        value: ?[]const u8,
        option: ?[]const u8,
        boolean: ?bool,
    };
    for ([_]Case{
        .{ .source = "plain\nplain", .value = null, .option = null, .boolean = null },
        .{ .source = "prefix @other: true @checkJs: true\n// @checkJs: false", .value = "false", .option = "false", .boolean = false },
        .{ .source = "// @checkJsSuffix:true\n// @CHECKJS: true", .value = "Suffix:true", .option = "true", .boolean = true },
        .{ .source = "// @checkJs: false\n// @checkJs: true", .value = "false", .option = "false", .boolean = false },
        .{ .source = "// @checkJs:\n// @checkJs: true", .value = "", .option = null, .boolean = true },
        .{ .source = "@checkJs: TrUe*/ trailing", .value = "TrUe", .option = "TrUe", .boolean = true },
        .{ .source = "text '@checkJs:true'", .value = null, .option = "true'", .boolean = true },
        .{ .source = "plain@checkJs:true\n", .value = null, .option = "true", .boolean = true },
        .{ .source = "// @checkJs: notABool\n// @checkJs: false", .value = "notABool", .option = "notABool", .boolean = false },
    }) |case| {
        const value = directiveValue(case.source, "checkJs");
        if (case.value) |expected| {
            try T.expectEqualStrings(expected, value orelse return error.MissingDirectiveValue);
        } else try T.expect(value == null);
        const option = compilerOptionDirectiveValue(case.source, "checkJs");
        if (case.option) |expected| {
            try T.expectEqualStrings(expected, option orelse return error.MissingOptionValue);
        } else try T.expect(option == null);
        try T.expectEqual(case.boolean, directiveBool(case.source, "checkJs"));
    }
    try T.expect(sourceHasJsxCompilerOptionDirective("@jsxOther: react\n@JsX: react"));
    try T.expect(!sourceHasJsxCompilerOptionDirective("@bad @jsx: react"));
    try T.expect(!sourceHasJsxCompilerOptionDirective("// @jsx react\n"));
}

test "driver: same-position diagnostics prefer shorter source span" {
    var diags = [_]Diagnostic{
        .{
            .phase = .bind,
            .pos = 10,
            .line = 0,
            .span_len = 12,
            .code = 2365,
            .message = "wide binary diagnostic",
        },
        .{
            .phase = .bind,
            .pos = 10,
            .line = 0,
            .span_len = 2,
            .code = 2454,
            .message = "identifier diagnostic",
        },
    };

    sortDiagnosticsBySourceOrder(diags[0..]);

    try T.expectEqual(@as(u32, 2454), diags[0].code);
    try T.expectEqual(@as(u32, 2365), diags[1].code);
}

test "driver: bind-only compilation exposes exports without semantic checking" {
    var compilation = try compileSource(
        T.allocator,
        "export const value: string = 1;",
        .{ .bind_only = true, .no_emit = true },
    );
    defer {
        compilation.deinit();
        T.allocator.destroy(compilation);
    }

    const value_id = compilation.interner.lookup("value") orelse return error.MissingExport;
    const symbol = compilation.module.root.values.get(value_id) orelse return error.MissingExport;
    try T.expect(symbol.flags.is_export);
    try T.expectEqual(@as(usize, 0), compilation.diagnostics.items.len);
    try T.expectEqual(@as(usize, 0), compilation.js.len);
    try T.expectError(error.UncheckedSource, compilation.sourceOwner("/bound.ts"));
}

test "driver: checked owner readiness is distinct from diagnostic success" {
    inline for (.{ "", "export const value: string = 1;" }) |source| {
        const compilation = try compileSource(T.allocator, source, .{ .strict = true, .no_emit = true });
        defer {
            compilation.deinit();
            T.allocator.destroy(compilation);
        }
        const owner = try compilation.sourceOwner("/checked.ts");
        try T.expect(owner.checked == &compilation.checked_types);
        try T.expect(owner.hir == &compilation.hir);
        try T.expectEqualStrings(source, owner.text);
        try T.expectEqual(source.len != 0, compilation.has_errors);
    }
}

test "driver: prepared source checks and emits once without replacing bound owners" {
    const source = "export const value: string = 1;";
    const options: CompileOptions = .{ .strict = true };
    const c = try prepareSource(T.allocator, source, options);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const module = c.module;
    const root = c.root;
    const tokens = c.tokens.items.ptr;
    const symbol = c.lookupTopLevel("value") orelse return error.MissingExport;
    try T.expectEqual(.bound, c.check_state);
    try T.expectEqual(@as(usize, 0), c.diagnostics.items.len);
    try T.expectEqual(@as(usize, 0), c.js.len);
    try T.expectError(error.UncheckedSource, c.sourceOwner("/prepared.ts"));

    try checkPreparedSource(c, options);
    try T.expectEqual(.checked, c.check_state);
    try T.expect(c.module == module and c.tokens.items.ptr == tokens);
    try T.expectEqual(root, c.root);
    try T.expect(c.lookupTopLevel("value").? == symbol);
    try T.expectEqual(@as(usize, 1), c.diagnostics.items.len);
    try T.expectEqual(@as(u32, 2322), c.diagnostics.items[0].code);
    try T.expect(std.mem.indexOf(u8, c.js, "export const value = 1;") != null);
    _ = try c.sourceOwner("/prepared.ts");
    const output = c.js.ptr;
    try checkPreparedSource(c, options);
    try T.expect(c.js.ptr == output);
    try T.expectEqual(@as(usize, 1), c.diagnostics.items.len);
}

test "driver: preparing many bound files allocates only demand-sized type storage" {
    var compilations: [32]*Compilation = undefined;
    var prepared: usize = 0;
    defer for (compilations[0..prepared]) |c| {
        c.deinit();
        T.allocator.destroy(c);
    };
    for (&compilations) |*slot| {
        slot.* = try prepareSource(T.allocator, "export const value: number = 1;", .{ .bind_only = true, .no_emit = true });
        prepared += 1;
        try T.expectEqual(ts_checker.Primitive.first_dynamic, slot.*.type_interner.pool.typeCount());
        try T.expect(slot.*.type_interner.pool.headers.capacity < 1024);
    }
    try checkPreparedSource(compilations[0], .{ .no_emit = true });
    try T.expect(compilations[0].check_state == .checked);
}

test "driver: prepared source retains exact markers through checking" {
    const source =
        \\// @filename: virtual.ts
        \\/// <reference path="./dependency.ts" />
        \\export const value: string = 1;
    ;
    const c = try prepareSource(T.allocator, source, .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    inline for (.{ "@filename:", "@", "<reference" }) |marker| {
        try T.expectEqual(std.mem.indexOf(u8, source, marker), c.source_markers.indexOf(marker));
    }

    try checkPreparedSource(c, .{ .no_emit = true });
    try T.expectEqual(.checked, c.check_state);
    try T.expectEqual(@as(u32, 2322), c.diagnostics.items[c.diagnostics.items.len - 1].code);
}

test "driver: prepared sources retain shared names independently of the caller" {
    var names = try StringInterner.init(T.allocator);
    const c = prepareSource(T.allocator, "export const shared: string = 1;", .{ .shared_strings = &names }) catch |err| {
        names.deinit();
        return err;
    };
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const shared_storage = c.interner.sharesStorageWith(&names);
    names.deinit();
    try T.expect(shared_storage);
    try T.expect(c.lookupTopLevel("shared") != null);
    try checkPreparedSource(c, .{ .no_emit = true });
    try T.expectEqual(@as(usize, 1), c.diagnostics.items.len);
    try T.expectEqual(@as(u32, 2322), c.diagnostics.items[0].code);

    // A preparation failure after retaining the store releases its handle.
    // The surviving compilation can still use the same keyspace.
    var failing = T.FailingAllocator.init(T.allocator, .{ .fail_index = 1 });
    try T.expectError(error.OutOfMemory, prepareSource(failing.allocator(), "", .{ .shared_strings = &c.interner }));
    try T.expectEqual(c.interner.lookup("shared").?, try c.interner.intern("shared"));
}

test "driver: prepared sources retain parser recovery after parser destruction" {
    const cases = [_]struct { source: []const u8, options: CompileOptions, jsx_recovery_count: usize = 0 }{
        .{ .source = "const x = ; let y: string = 1;", .options = .{ .no_emit = true } },
        .{ .source = "const x = <div>{1, 2}</div>;", .options = .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true } },
        .{ .source = "const x = <div /><span />;", .options = .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true }, .jsx_recovery_count = 1 },
        .{ .source = "export const value: string;", .options = .{ .importer_path = "/types.d.ts", .no_emit = true } },
        .{ .source = "const pattern = /\\w+/; const text = String.raw`\\u{}`;", .options = .{ .no_emit = true } },
    };
    for (cases) |case| {
        const direct = try compileSource(T.allocator, case.source, case.options);
        defer {
            direct.deinit();
            T.allocator.destroy(direct);
        }
        const prepared = try prepareSource(T.allocator, case.source, case.options);
        defer {
            prepared.deinit();
            T.allocator.destroy(prepared);
        }
        try T.expectEqual(case.jsx_recovery_count, prepared.jsx_comma_recovery_spans.items.len);
        try checkPreparedSource(prepared, case.options);
        try T.expectEqual(direct.has_errors, prepared.has_errors);
        try T.expectEqual(direct.is_declaration_file, prepared.is_declaration_file);
        try T.expectEqual(direct.has_syntactic_parse_diagnostics, prepared.has_syntactic_parse_diagnostics);
        try T.expectEqual(direct.diagnostics.items.len, prepared.diagnostics.items.len);
        for (direct.diagnostics.items, prepared.diagnostics.items) |expected, actual| {
            try T.expectEqual(expected.code, actual.code);
            try T.expectEqual(expected.pos, actual.pos);
            try T.expectEqualStrings(expected.message, actual.message);
        }
    }
}

test "driver: failed prepared checking remains safely deinitializable" {
    const c = try prepareSource(T.allocator, "export const value: string = 1;", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var failing = T.FailingAllocator.init(T.allocator, .{ .fail_index = 0 });
    c.gpa = failing.allocator();
    defer c.gpa = T.allocator;
    try T.expectError(error.OutOfMemory, checkPreparedSource(c, .{ .no_emit = true }));
    try T.expectEqual(.checking, c.check_state);
    try T.expectError(error.UncheckedSource, c.sourceOwner("/failed.ts"));
}

test "driver: reserved binding comma recovery keeps semantic diagnostic first" {
    var diags = [_]Diagnostic{
        .{
            .phase = .parse,
            .pos = 10,
            .line = 0,
            .code = 1005,
            .message = "'(' expected.",
        },
        .{
            .phase = .parse,
            .pos = 10,
            .line = 0,
            .code = 2695,
            .message = "Left side of comma operator is unused and has no side effects.",
        },
    };

    sortDiagnosticsBySourceOrder(diags[0..]);

    try T.expectEqual(@as(u32, 2695), diags[0].code);
    try T.expectEqual(@as(u32, 1005), diags[1].code);
}

test "driver: same-position diagnostics sort the same from any starting order" {
    const row = struct {
        fn make(code: u32, span_len: u32) Diagnostic {
            return .{ .phase = .bind, .pos = 10, .line = 0, .span_len = span_len, .code = code, .message = "" };
        }
    }.make;
    // Compared pair by pair, each of these sets used to form a circle.
    const sets = [_][3]Diagnostic{
        .{ row(2695, 0), row(1109, 0), row(2304, 0) },
        .{ row(2339, 3), row(2454, 2), row(2365, 0) },
        .{ row(2300, 12), row(2393, 2), row(2322, 4) },
    };
    const expected = [_][3]u32{ .{ 2695, 1109, 2304 }, .{ 2365, 2454, 2339 }, .{ 2300, 2393, 2322 } };
    const orders = [_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
    for (sets, expected) |set, codes| for (orders) |order| {
        var diags = [_]Diagnostic{ set[order[0]], set[order[1]], set[order[2]] };
        sortDiagnosticsBySourceOrder(diags[0..]);
        for (diags, codes) |diagnostic, code| try T.expectEqual(code, diagnostic.code);
    };
}

test "driver: duplicate identifiers sort before duplicate implementations" {
    var diags = [_]Diagnostic{
        .{
            .phase = .emit,
            .pos = 10,
            .line = 0,
            .span_len = 2,
            .code = 2393,
            .message = "Duplicate function implementation.",
        },
        .{
            .phase = .bind,
            .pos = 10,
            .line = 0,
            .span_len = 12,
            .code = 2300,
            .message = "Duplicate identifier 'foo'.",
        },
    };

    sortDiagnosticsBySourceOrder(diags[0..]);

    try T.expectEqual(@as(u32, 2300), diags[0].code);
    try T.expectEqual(@as(u32, 2393), diags[1].code);
}

test "driver: empty source produces empty JS" {
    var c = try compileSource(T.allocator, "", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expectEqualStrings("", c.js);
    try T.expect(!c.has_errors);
}

test "driver: assignment mismatch uses target span before readonly index diagnostic" {
    const source =
        \\class C {
        \\  static readonly [s: number]: 42;
        \\}
        \\C[2] = 2;
    ;
    var c = try compileSource(T.allocator, source, .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    const assignment_pos: u32 = @intCast(std.mem.indexOf(u8, source, "C[2] = 2").?);
    var colocated: [2]Diagnostic = undefined;
    var count: usize = 0;
    for (c.diagnostics.items) |diagnostic| {
        if (diagnostic.pos != assignment_pos) continue;
        if (diagnostic.code != ts_checker.check.TsCodes.type_not_assignable and
            diagnostic.code != ts_checker.check.TsCodes.readonly_index_signature) continue;
        colocated[count] = diagnostic;
        count += 1;
    }
    try T.expectEqual(@as(usize, 2), count);
    try T.expectEqual(ts_checker.check.TsCodes.type_not_assignable, colocated[0].code);
    try T.expectEqual(ts_checker.check.TsCodes.readonly_index_signature, colocated[1].code);
    try T.expectEqual(@as(u32, 4), colocated[0].span_len);
    try T.expectEqual(@as(u32, 4), colocated[1].span_len);
}

test "driver: simple let binding round-trips" {
    var c = try compileSource(T.allocator, "let x = 42;", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expectEqualStrings("let x = 42;", c.js);
    try T.expect(!c.has_errors);
    // Symbol table is populated.
    const sym = c.lookupTopLevel("x") orelse return error.NoSymbol;
    try T.expect(sym.flags.is_let);
}

test "driver: invalid escaped identifier start suppresses evolving-any cascade" {
    var c = try compileSource(T.allocator,
        \\var a\u0031;
        \\var \u0031a;
    , .{ .strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_invalid = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1127) saw_invalid = true;
        try T.expect(d.code != ts_checker.check.TsCodes.variable_implicitly_any_declaration);
    }
    try T.expect(saw_invalid);
}

test "driver: yield grammar errors do not suppress await context diagnostics" {
    var c = try compileSource(T.allocator,
        \\// @strict: false
        \\// @target: es2019
        \\async function* test(x: Promise<number>) {
        \\    enum E {
        \\        foo = await x,
        \\        baz = yield 1,
        \\    }
        \\}
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_await_context = false;
    var saw_yield_context = false;
    for (c.diagnostics.items) |d| {
        if (d.code == ts_checker.check.TsCodes.await_only_in_async) saw_await_context = true;
        if (d.code == 1163) saw_yield_context = true;
    }
    try T.expect(saw_await_context);
    try T.expect(saw_yield_context);
}

test "driver: private-brand grammar errors do not suppress await context diagnostics" {
    var c = try compileSource(T.allocator,
        \\function bad(v: object) {
        \\    #field in v;
        \\    await 1;
        \\}
    , .{ .always_strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_private_brand = false;
    var saw_await_context = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 18016) saw_private_brand = true;
        if (d.code == ts_checker.check.TsCodes.await_only_in_async) saw_await_context = true;
    }
    try T.expect(saw_private_brand);
    try T.expect(saw_await_context);
}

test "driver: implicit-any suggestions hidden by default, surfaced on opt-in" {
    // Without include_suggestions (default), no suggestion-category
    // diagnostic appears and has_errors stays false (noImplicitAny off).
    {
        var c = try compileSource(T.allocator, "function f(x) { return x; }", .{ .strict = false });
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        for (c.diagnostics.items) |d| {
            try T.expect(d.code != 7044);
            try T.expect(d.category == .error_);
        }
        try T.expect(!c.has_errors);
    }
    // With include_suggestions, TS7044 surfaces as a suggestion and does
    // NOT flip has_errors.
    {
        var c = try compileSource(T.allocator, "function f(x) { return x; }", .{ .strict = false, .include_suggestions = true });
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        var saw: usize = 0;
        for (c.diagnostics.items) |d| {
            if (d.code == 7044) {
                saw += 1;
                try T.expect(d.category == .suggestion);
                try T.expect(std.mem.indexOf(u8, d.message, "but a better type may be inferred from usage") != null);
            }
        }
        try T.expectEqual(@as(usize, 1), saw);
        try T.expect(!c.has_errors);
    }
}

test "driver: noImplicitAny ON emits TS7006 error, never the TS7044 suggestion" {
    // Even with include_suggestions, strict mode -> hard error path.
    var c = try compileSource(T.allocator, "function f(x) { return x; }", .{ .strict = true, .include_suggestions = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_err = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 7006) {
            saw_err = true;
            try T.expect(d.category == .error_);
        }
        try T.expect(d.code != 7044);
    }
    try T.expect(saw_err);
    try T.expect(c.has_errors);
}

test "driver: scanner merge conflict marker diagnostic maps to TS1185" {
    var c = try compileSource(T.allocator,
        \\<<<<<<< HEAD
        \\let x = 1;
        \\=======
        \\let x = 2;
        \\>>>>>>> branch
        \\
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var count: usize = 0;
    for (c.diagnostics.items) |d| {
        if (d.code == 1185) {
            count += 1;
            try T.expectEqualStrings("Merge conflict marker encountered.", d.message);
        }
    }
    try T.expectEqual(@as(usize, 3), count);
}

test "driver: misplaced shebang diagnostic maps to TS18026" {
    var c = try compileSource(T.allocator,
        \\const x = 1;
        \\#!nope
        \\
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 18026) {
            found = true;
            try T.expectEqualStrings("'#!' can only be used at the start of a file.", d.message);
        }
    }
    try T.expect(found);
}

test "driver: string and template invalid escape diagnostics map to TS1487 and TS1488" {
    var c = try compileSource(T.allocator, "const a = \"\\1\"; const b = `\\9`;", .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found_1487 = false;
    var found_1488 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1487) {
            found_1487 = true;
            try T.expectEqualStrings("Octal escape sequences are not allowed. Use the syntax '\\x01'.", d.message);
        }
        if (d.code == 1488) {
            found_1488 = true;
            try T.expectEqualStrings("Escape sequence '\\9' is not allowed.", d.message);
        }
    }
    try T.expect(found_1487);
    try T.expect(found_1488);
}

test "driver: tagged template suppresses invalid escape diagnostics" {
    var c = try compileSource(
        T.allocator,
        "tag`\\1${tag`\\8`}\\9`; tag`\\u{hello} ${1} \\xtraordinary ${2} \\uworld`; tag`${1}\\u{`;" ++
            "\nconst a = tag`${1}\\u0`;" ++
            "\nconst b = tag`${1}\\u000`;" ++
            "\nconst c = tag`${1}\\x0`;" ++
            "\nconst d = tag`${1}\\x00`;",
        .{ .no_emit = true },
    );
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    for (c.diagnostics.items) |d| {
        try T.expect(!scannerDiagnosticIsInvalidStringTemplateEscape(.{
            .code = d.code,
            .message = d.message,
        }));
    }
}

test "driver: untagged template retains invalid escape diagnostics" {
    var c = try compileSource(
        T.allocator,
        "tag`ok`; const first = `\\x0`; tag`still ok`; const second = `\\u000`;" ++
            "\nconst value = `\\u{hello} ${1} \\xtraordinary ${2} \\uworld`;",
        .{ .no_emit = true },
    );
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var hexadecimal_digit_diagnostics: usize = 0;
    for (c.diagnostics.items) |d| {
        if (d.code == 1125) hexadecimal_digit_diagnostics += 1;
    }
    try T.expectEqual(@as(usize, 5), hexadecimal_digit_diagnostics);
}

test "driver: replacement character diagnostic maps to TS1490" {
    var c = try compileSource(T.allocator, "const before = 1;\n\xEF\xBF\xBD\nconst after = 2;", .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found_1490 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1490) {
            found_1490 = true;
            try T.expectEqual(@as(u32, 0), d.pos);
            try T.expectEqual(@as(u32, 1), d.line);
            try T.expectEqualStrings("File appears to be binary.", d.message);
        }
    }
    try T.expect(found_1490);
}

test "driver: alwaysStrict enables strict parser early errors" {
    var c = try compileSource(T.allocator, "function f(arguments) {}", .{ .always_strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1100) found = true;
    }
    try T.expect(found);
}

test "driver: binder grammar diagnostics survive neighboring parse errors" {
    var c = try compileSource(T.allocator,
        \\export default 1;
        \\class C {
        \\  #constructor = 1;
        \\  public #field = 1;
        \\  method() {
        \\    const eval = 1;
        \\    with (eval) {}
        \\  }
        \\}
    , .{ .syntax_target_es2015 = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_private_constructor = false;
    var saw_private_modifier = false;
    var saw_class_strict = false;
    var saw_with_strict = false;
    for (c.diagnostics.items) |d| {
        switch (d.code) {
            18012 => saw_private_constructor = true,
            18010 => saw_private_modifier = true,
            1210 => saw_class_strict = true,
            1101 => saw_with_strict = true,
            else => {},
        }
    }
    try T.expect(saw_private_constructor);
    try T.expect(saw_private_modifier);
    try T.expect(saw_class_strict);
    try T.expect(saw_with_strict);
}

test "driver: jump target diagnostics survive neighboring parse errors" {
    var c = try compileSource(T.allocator,
        \\break;
        \\continue;
        \\while (false) {
        \\  break missingBreak;
        \\  continue missingContinue;
        \\}
        \\const;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_break_outside = false;
    var saw_continue_outside = false;
    var saw_missing_break_label = false;
    var saw_missing_continue_label = false;
    for (c.diagnostics.items) |d| {
        switch (d.code) {
            1105 => saw_break_outside = true,
            1104 => saw_continue_outside = true,
            1116 => saw_missing_break_label = true,
            1115 => saw_missing_continue_label = true,
            else => {},
        }
    }
    try T.expect(saw_break_outside);
    try T.expect(saw_continue_outside);
    try T.expect(saw_missing_break_label);
    try T.expect(saw_missing_continue_label);
}

test "driver: declare method grammar diagnostic survives ambient implementation error" {
    var c = try compileSource(T.allocator,
        \\class C {
        \\    declare Foo() { }
        \\}
    , .{ .syntax_target_es2015 = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var declare_modifier_errors: usize = 0;
    var ambient_implementation_errors: usize = 0;
    for (c.diagnostics.items) |d| {
        if (d.code == 1031) declare_modifier_errors += 1;
        if (d.code == 1183) ambient_implementation_errors += 1;
    }
    try T.expectEqual(@as(usize, 1), declare_modifier_errors);
    try T.expectEqual(@as(usize, 1), ambient_implementation_errors);
}

test "driver: yield binder diagnostic survives an async binding parse error" {
    var c = try compileSource(T.allocator,
        \\async function f() { const await = 1; }
        \\function g() { const yield = 2; }
    , .{ .syntax_target_es2015 = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_await = false;
    var saw_yield = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1359) saw_await = true;
        if (d.code == 1212) saw_yield = true;
    }
    try T.expect(saw_await);
    try T.expect(saw_yield);
}

test "driver: ts-ignore suppresses next-line parser diagnostics" {
    var c = try compileSource(T.allocator, "// @ts-ignore\nwith (x) {}", .{ .syntax_target_es2015 = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 1101);
        try T.expect(d.code != 2410);
    }
}

test "driver: type annotations erase in JS output" {
    var c = try compileSource(T.allocator, "let x: number = 1;", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expectEqualStrings("let x = 1;", c.js);
}

test "driver: allowJs virtual js without checkJs suppresses checker diagnostics" {
    var c = try compileSource(T.allocator,
        \\// @allowJs: true
        \\// @filename: unchecked.js
        \\var value = {};
        \\value.missing = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    try T.expect(!c.has_errors);
}

test "driver: unchecked allowJs still surfaces JS grammar diagnostics" {
    var c = try compileSource(T.allocator,
        \\// @allowJs: true
        \\// @filename: unchecked.js
        \\function foo() {
        \\  await new Promise(undefined);
        \\}
        \\class A {
        \\  #a;
        \\  m() {
        \\    this.#b;
        \\  }
        \\}
    , .{ .no_emit = true, .suppress_js_check_diagnostics = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found_await = false;
    var found_private = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1308) found_await = true;
        if (d.code == ts_checker.check.TsCodes.private_name_not_declared) found_private = true;
    }
    try T.expect(found_await);
    try T.expect(found_private);
}

test "driver: unchecked allowJs surfaces duplicate default export diagnostics" {
    var c = try compileSource(T.allocator,
        \\// @allowJs: true
        \\// @filename: unchecked.js
        \\export default 1;
        \\export default 2;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var count_2528: u32 = 0;
    for (c.diagnostics.items) |d| {
        if (d.code == ts_checker.check.TsCodes.multiple_default_exports) count_2528 += 1;
    }
    try T.expectEqual(@as(u32, 2), count_2528);
}

test "driver: unchecked allowJs still surfaces satisfies JS grammar diagnostic" {
    var c = try compileSource(T.allocator,
        \\var v = undefined satisfies 1;
    , .{ .no_emit = true, .suppress_js_check_diagnostics = true, .importer_path = "/src/a.js" });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == ts_checker.check.TsCodes.ts_only_satisfies_in_js) found = true;
    }
    try T.expect(found);
}

test "driver: unchecked allowJs omits non-null assertion diagnostics" {
    var c = try compileSource(T.allocator,
        \\0!
    , .{ .no_emit = true, .suppress_js_check_diagnostics = true, .importer_path = "/src/a.js" });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 8013);
    }
}

test "driver: unchecked allowJs still surfaces generic declaration JS grammar diagnostic" {
    var c = try compileSource(T.allocator,
        \\function F<T>() { }
    , .{ .no_emit = true, .suppress_js_check_diagnostics = true, .importer_path = "/src/a.js" });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == ts_checker.check.TsCodes.ts_only_type_parameter_in_js) found = true;
    }
    try T.expect(found);
}

test "driver: unchecked allowJs still surfaces signature declaration JS grammar diagnostic" {
    var c = try compileSource(T.allocator,
        \\function foo();
        \\class A {
        \\  constructor();
        \\  bar();
        \\}
    , .{ .no_emit = true, .suppress_js_check_diagnostics = true, .importer_path = "/src/a.js" });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var count_8017: u32 = 0;
    for (c.diagnostics.items) |d| {
        if (d.code == ts_checker.check.TsCodes.ts_only_signature_decl_in_js) count_8017 += 1;
    }
    try T.expectEqual(@as(u32, 3), count_8017);
}

test "driver: allowJs node_modules js does not suppress project ts diagnostics" {
    var c = try compileSource(T.allocator,
        \\// @allowJs: true
        \\// @filename: /node_modules/foo/index.js
        \\exports.default = { bar() { return 0; } };
        \\// @filename: /a.ts
        \\import foo from "foo";
        \\foo.bar();
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    try T.expect(c.has_errors);
}

test "driver: checkJs virtual js surfaces checker diagnostics" {
    var c = try compileSource(T.allocator,
        \\// @allowJs: true
        \\// @checkJs: true
        \\// @filename: checked.js
        \\var value = {};
        \\value.missing;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    try T.expect(c.has_errors);
}

test "driver: checkJs virtual computed prototype object literal preserves tsgo constructor diagnostics" {
    const source_lf =
        \\// @allowJs: true
        \\// @checkJs: true
        \\// @strict: true
        \\// @target: es6
        \\// @filename: lateBoundAssignmentDeclarationSupport5.js
        \\// currently unsupported
        \\const _sym = Symbol();
        \\const _str = "my-fake-sym";
        \\
        \\function F() {
        \\}
        \\F.prototype = {
        \\    [_sym]: "ok",
        \\    [_str]: "ok"
        \\}
        \\const inst =  new F();
        \\const _y = inst[_str];
        \\const _z = inst[_sym];
        \\module.exports.F = F;
        \\module.exports.S = _sym;
        \\// @filename: usage.js
        \\const x = require("./lateBoundAssignmentDeclarationSupport5.js");
        \\const inst =  new x.F();
        \\const y = inst["my-fake-sym"];
        \\const z = inst[x.S];
    ;
    try T.expect(virtualFilenameIsJs(source_lf));
    try T.expect(!sourceIsUncheckedJs(source_lf));
    var c = try compileSource(T.allocator, source_lf, .{
        .no_emit = true,
        .continue_on_error = true,
        .allow_js = true,
        .syntax_target_es2015 = true,
        .strict_flags = .{
            .no_implicit_any = true,
            .strict_function_types = true,
            .strict_null_checks = true,
            .strict_property_initialization = true,
            .use_unknown_in_catch_variables = true,
        },
        .importer_path = "lateBoundAssignmentDeclarationSupport5.js",
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var constructor_count: u32 = 0;
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != ts_checker.check.TsCodes.element_implicitly_any);
        if (d.code == ts_checker.check.TsCodes.new_expression_implicitly_any) constructor_count += 1;
    }
    try T.expectEqual(@as(u32, 2), constructor_count);
    try T.expect(c.has_errors);
}

test "driver: checkJs virtual js JSDoc array assignment in class method" {
    var c = try compileSource(T.allocator,
        \\// @allowJs: true
        \\// @checkJs: true
        \\// @filename: checked.js
        \\var A = {};
        \\A.B = class {
        \\    m() {
        \\        /** @type {string[]} */
        \\        var x = [];
        \\        /** @type {number[]} */
        \\        var y;
        \\        y = x;
        \\    }
        \\};
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
}

test "driver: function with generics" {
    var c = try compileSource(T.allocator, "function id<T>(x: T): T { return x; }", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(std.mem.indexOf(u8, c.js, "function id(x)") != null);
    try T.expect(std.mem.indexOf(u8, c.js, "return x;") != null);
    const sym = c.lookupTopLevel("id") orelse return error.NoSym;
    try T.expect(sym.flags.is_function);
}

fn testCheckedValueType(compilation: *Compilation, name: []const u8) !ts_checker.TypeId {
    const symbol = compilation.lookupTopLevel(name) orelse return error.TestExpectedEqual;
    if (symbol.decls.items.len == 0) return error.TestExpectedEqual;
    const result = compilation.hir.typeOf(symbol.decls.items[0]);
    try T.expect(result != ts_checker.Primitive.none);
    return result;
}

test "driver: checked signature metadata outlives the checker" {
    const c = try compileSource(T.allocator,
        \\interface Box<T> { value: T; }
        \\declare function project<T extends string = 'default'>(value: T): Box<T>;
        \\declare function tuple(...args: [number, string]): number;
        \\declare function fixed(n: number, s: string): number;
        \\declare function wrong(flag: boolean): number;
        \\declare function optional(this: Box<string>, first: number, second?: string): void;
        \\declare function isText(value: unknown): value is string;
        \\declare function assertText(value: unknown): asserts value is string;
        \\declare function overloaded(value: string): string;
        \\declare function overloaded(value: number): number;
    , .{ .strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(!c.has_errors);
    // This is queried only after compileSource destroyed its local Checker.
    try T.expect(c.type_engine.rest_signatures.? == &c.checked_types.rest_signatures);
    const tuple_sig = try testCheckedValueType(c, "tuple");
    const fixed_sig = try testCheckedValueType(c, "fixed");
    const wrong_sig = try testCheckedValueType(c, "wrong");
    try T.expect(c.checked_types.rest_signatures.contains(tuple_sig));
    try T.expect(try c.type_engine.isAssignableTo(tuple_sig, fixed_sig));
    try T.expect(try c.type_engine.isAssignableTo(fixed_sig, tuple_sig));
    try T.expect(!try c.type_engine.isAssignableTo(wrong_sig, tuple_sig));

    const project_sig = try testCheckedValueType(c, "project");
    const params = c.checked_types.generic_signature_params.get(project_sig).?;
    try T.expectEqual(@as(usize, 1), params.len);
    const param = c.type_interner.pool.type_parameter_payloads.items[c.type_interner.pool.payloadOf(params[0])];
    try T.expectEqual(ts_checker.Primitive.string_t, param.constraint);
    try T.expect(param.default != ts_checker.Primitive.none);
    const return_type = c.type_interner.signatureReturn(project_sig).?;
    try T.expectEqual(params[0], c.type_interner.objectMember(return_type, c.interner.lookup("value").?).?);
    const box = c.checked_types.generic_aliases.get(c.interner.lookup("Box").?).?;
    try T.expectEqual(@as(usize, 1), box.params.len);
    try T.expect(c.checked_types.type_names.contains(c.interner.lookup("Box").?));

    const optional_sig = try testCheckedValueType(c, "optional");
    try T.expectEqual(@as(usize, 1), c.checked_types.signature_min_args.get(optional_sig).?);
    try T.expect(c.checked_types.signature_this_params.contains(optional_sig));
    const names = c.checked_types.signature_param_names.get(optional_sig).?;
    try T.expectEqualStrings("first", c.interner.get(names[0]));
    const declaration = c.checked_types.signature_decl_nodes.get(optional_sig).?;
    try T.expectEqual(hir_mod.NodeKind.fn_decl, c.hir.kindOf(declaration));
    const guard = c.checked_types.signature_predicates.get(try testCheckedValueType(c, "isText")).?;
    try T.expectEqual(ts_checker.Primitive.string_t, guard.target_type);
    try T.expect(!guard.is_asserts);
    const assertion = c.checked_types.fn_predicates.get(c.interner.lookup("assertText").?).?;
    try T.expect(assertion.is_asserts);
    try T.expectEqual(@as(usize, 2), c.checked_types.overloads.get(c.interner.lookup("overloaded").?).?.items.len);
}

test "driver: checked type metadata has independent compilation ownership" {
    const first = try compileSource(T.allocator,
        \\declare function identity<T extends string>(value: T): T;
        \\declare function tuple(...args: [string, number]): void;
    , .{ .strict = true, .no_emit = true });
    defer {
        first.deinit();
        T.allocator.destroy(first);
    }
    const signature = try testCheckedValueType(first, "identity");
    const parameter = first.checked_types.generic_signature_params.get(signature).?[0];
    {
        const second = try compileSource(T.allocator,
            \\declare function identity<T extends number>(value: T): T;
            \\declare function tuple(...args: [number, string]): void;
        , .{ .strict = true, .no_emit = true });
        defer {
            second.deinit();
            T.allocator.destroy(second);
        }
        try T.expect(second.type_engine.rest_signatures.? == &second.checked_types.rest_signatures);
        try T.expect(first.type_engine.rest_signatures.? != second.type_engine.rest_signatures.?);
        const second_sig = try testCheckedValueType(second, "identity");
        const second_param = second.checked_types.generic_signature_params.get(second_sig).?[0];
        try T.expectEqual(ts_checker.Primitive.number_t, second.type_interner.pool.type_parameter_payloads.items[second.type_interner.pool.payloadOf(second_param)].constraint);
    }
    // Destroying a later checker and compilation must not invalidate the
    // earlier result even when symbol/type IDs happen to have equal numbers.
    try T.expectEqual(parameter, first.checked_types.generic_signature_params.get(signature).?[0]);
    try T.expectEqual(ts_checker.Primitive.string_t, first.type_interner.pool.type_parameter_payloads.items[first.type_interner.pool.payloadOf(parameter)].constraint);
    try T.expect(first.checked_types.rest_signatures.contains(try testCheckedValueType(first, "tuple")));
}

test "driver: checked interpretation metadata outlives the checker" {
    const c = try compileSource(T.allocator,
        \\declare function choose<T>(first: T, second: NoInfer<T>): T;
        \\type Context = ThisType<{ label: string }>;
        \\interface ReadonlyMap { readonly [entry: string]: number; }
        \\interface Attributes { [key: `data-${string}`]: string; }
        \\type Tail = [number, ...string[]];
        \\type Repeated<T extends unknown[]> = [...T, number, ...T];
        \\type List = number[];
        \\declare function stream(): Generator<string, number, boolean>;
    , .{ .strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(!c.has_errors);
    const choose = try testCheckedValueType(c, "choose");
    const params = c.type_interner.signatureParams(choose);
    try T.expectEqual(params[0], c.checked_types.no_infer_types.get(params[1]).?);
    const context = c.checked_types.type_names.get(c.interner.lookup("Context").?).?;
    const receiver = c.checked_types.this_type_markers.get(context).?;
    try T.expectEqual(ts_checker.Primitive.string_t, c.type_interner.objectMember(receiver, c.interner.lookup("label").?).?);
    const readonly = c.checked_types.type_names.get(c.interner.lookup("ReadonlyMap").?).?;
    try T.expect(c.checked_types.readonly_index_types.contains(readonly));
    const index = c.checked_types.index_param_names.get(readonly).?;
    try T.expectEqualStrings("entry", c.interner.get(index.string));
    try T.expect(index.string_decl != hir_mod.none_node_id);
    const attributes = c.checked_types.type_names.get(c.interner.lookup("Attributes").?).?;
    const patterns = c.checked_types.pattern_index_signatures.get(attributes).?;
    try T.expectEqual(@as(usize, 1), patterns.len);
    try T.expectEqual(ts_checker.Primitive.string_t, patterns[0].value_type);
    try T.expect(patterns[0].decl_node != hir_mod.none_node_id);
    try T.expect(patterns[0].key_type < c.type_interner.pool.typeCount());
    const tail = c.checked_types.type_names.get(c.interner.lookup("Tail").?).?;
    try T.expect(c.checked_types.tuple_origin_types.contains(tail));
    try T.expectEqual(ts_checker.Primitive.string_t, c.checked_types.tuple_trailing_rest_types.get(tail).?);
    const repeated = c.checked_types.generic_aliases.get(c.interner.lookup("Repeated").?).?;
    const segments = c.checked_types.symbolic_tuple_layouts.get(repeated.body).?;
    try T.expectEqual(@as(usize, 3), segments.len);
    try T.expect(segments[0].is_variadic and !segments[1].is_variadic and segments[2].is_variadic);
    try T.expectEqual(repeated.params[0], segments[0].type);
    try T.expectEqual(ts_checker.Primitive.number_t, segments[1].type);
    try T.expectEqual(repeated.params[0], segments[2].type);
    const list = c.checked_types.type_names.get(c.interner.lookup("List").?).?;
    try T.expect(c.checked_types.array_origin_types.contains(list));
    const generator = c.type_interner.signatureReturn(try testCheckedValueType(c, "stream")).?;
    const slots = c.checked_types.generator_type_info.get(generator).?;
    try T.expectEqual(ts_checker.Primitive.string_t, slots.yield_type);
    try T.expectEqual(ts_checker.Primitive.number_t, slots.return_type);
    try T.expectEqual(ts_checker.Primitive.boolean_t, slots.next_type);
}

test "driver: inferred generic ThisType receiver uses the instantiated argument" {
    var c = try compileSource(T.allocator,
        \\type Point = { x: number; y: number };
        \\type PropDesc<T> = { value?: T; get?(): T; set?(value: T): void };
        \\declare function defineProp<T, K extends string, U>(
        \\  obj: T,
        \\  name: K,
        \\  desc: PropDesc<U> & ThisType<T>,
        \\): T & Record<K, U>;
        \\declare const point: Point;
        \\defineProp(point, "bar", {
        \\  get() { return this.x; },
        \\  set(value: number) { this.x = value; },
        \\});
    , .{ .strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(!c.has_errors);
    for (c.diagnostics.items) |d| try T.expect(d.code != 2339);
}

test "driver: callback return mismatch preserves compatible nested source names" {
    var c = try compileSource(T.allocator,
        \\declare function foo2<T, U>(x: T, a: (x: T) => U, b: (x: T) => U): (x: T) => U;
        \\declare var x: (a: string) => boolean;
        \\foo2(x, (a1: (y: string) => boolean) => (n: Object) => 1, (a2: (z: string) => boolean) => 2);
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code != 2345) continue;
        try T.expectEqualStrings(
            "Argument of type '(a2: (z: string) => boolean) => number' is not assignable to parameter of type '(x: (z: string) => boolean) => (n: Object) => 1'.",
            d.message,
        );
        found = true;
    }
    try T.expect(found);
}

test "driver: checked nominal origins and nested class metadata outlive the checker" {
    const c = try compileSource(T.allocator,
        \\declare abstract class Base {
        \\  private secret: string;
        \\  protected data: number;
        \\  protected static shared: string;
        \\  abstract read(): string;
        \\  get value(): string;
        \\  set value(input: string | number);
        \\  constructor(value: string);
        \\  constructor(value: number);
        \\}
        \\declare class Derived extends Base { read(): string; }
        \\enum State { Ready = 3, Done = 5 }
        \\declare const state: State;
    , .{ .strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(!c.has_errors);
    const base_name = c.interner.lookup("Base").?;
    const derived_name = c.interner.lookup("Derived").?;
    const base = c.checked_types.class_instance_types.get(base_name).?;
    const derived = c.checked_types.class_instance_types.get(derived_name).?;
    const declaration = c.checked_types.class_decl_by_instance.get(base).?;
    try T.expectEqual(hir_mod.NodeKind.class_decl, c.hir.kindOf(declaration));
    try T.expectEqual(base_name, c.checked_types.class_name_by_instance.get(base).?);
    try T.expectEqual(base_name, c.checked_types.class_parent.get(derived_name).?);
    try T.expectEqual(base, c.checked_types.decl_single_base.get(derived).?);
    try T.expect(c.checked_types.abstract_classes.contains(base_name));
    try T.expect(c.checked_types.class_private_members.get(base_name).?.contains(c.interner.lookup("secret").?));
    try T.expect(c.checked_types.class_protected_members.get(base_name).?.contains(c.interner.lookup("data").?));
    try T.expect(c.checked_types.class_static_protected_members.get(base_name).?.contains(c.interner.lookup("shared").?));
    try T.expect(c.checked_types.class_abstract_members.get(base_name).?.contains(c.interner.lookup("read").?));
    try T.expectEqualStrings("read", c.interner.get(c.checked_types.class_abstract_members_order.get(base_name).?.items[0]));
    try T.expect(c.checked_types.class_getter_members.get(base_name).?.contains(c.interner.lookup("value").?));
    try T.expect(c.checked_types.class_accessor_setter_types.count() > 0);
    try T.expectEqual(@as(usize, 2), c.checked_types.class_constructor_overload_sigs.get(base_name).?.items.len);
    const state_name = c.interner.lookup("State").?;
    const state = try testCheckedValueType(c, "state");
    try T.expectEqual(state_name, c.checked_types.enum_nominal_names.get(state).?);
    try T.expectEqual(hir_mod.NodeKind.enum_decl, c.hir.kindOf(c.checked_types.enum_nominal_decls.get(state).?));
    try T.expectEqual(@as(f64, 3), c.checked_types.enum_member_values.get(.{ .obj_name = state_name, .prop_name = c.interner.lookup("Ready").? }).?);
}

test "driver: checked alias display and arguments own their borrowed leaves" {
    const c = blk: {
        const source = try T.allocator.dupe(u8,
            \\type Result<T> = { value: T };
            \\declare const output: Result<string>;
        );
        defer T.allocator.free(source);
        break :blk try compileSource(T.allocator, source, .{ .strict = true, .no_emit = true });
    };
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(!c.has_errors);
    // result storage must outlive both the checker arena and caller's source.
    const output = try testCheckedValueType(c, "output");
    // Object aliases retain a lazy display recipe so anonymous generic
    // arguments are not expanded merely to transfer the checked result.
    try T.expectEqualStrings("Result", c.interner.get(c.checked_types.substituted_interface_display_names.get(output).?));
    try T.expectEqualSlices(ts_checker.TypeId, &.{ts_checker.Primitive.string_t}, c.checked_types.substituted_interface_display_args.get(output).?);
    try T.expectEqualSlices(ts_checker.TypeId, &.{ts_checker.Primitive.string_t}, c.checked_types.alias_type_args.get(output).?);
    try T.expectEqual(ts_checker.Primitive.string_t, c.type_interner.objectMember(output, c.interner.lookup("value").?).?);
}

test "driver: checked alias display text owns its borrowed leaves" {
    const c = blk: {
        const source = try T.allocator.dupe(u8,
            \\type Result<T> = { value: T } | null;
            \\declare const output: Result<string>;
        );
        defer T.allocator.free(source);
        break :blk try compileSource(T.allocator, source, .{ .strict = true, .no_emit = true });
    };
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(!c.has_errors);
    const output = try testCheckedValueType(c, "output");
    try T.expectEqualStrings("Result<string>", c.checked_types.alias_display_names.get(output).?);
    try T.expectEqualSlices(ts_checker.TypeId, &.{ts_checker.Primitive.string_t}, c.checked_types.alias_type_args.get(output).?);
}

test "driver: checked transfer preserves real declarations and distinct callable identities" {
    const first = try compileSource(T.allocator,
        \\export interface Box<T> { value: T; }
        \\export declare function identity<T extends string = 'seed'>(value: T): Box<T>;
        \\export declare function tuple(...args: [number, string]): number;
        \\export declare function fixed(n: number, s: string): number;
        \\export declare function wrong(flag: boolean): number;
        \\export declare function guard(value: unknown): value is string;
        \\export declare function choose<T>(first: T, second: NoInfer<T>): T;
        \\export interface Attributes { readonly [key: `data-${string}`]: string; }
        \\export type Repeated<T extends unknown[]> = [...T, number, ...T];
        \\export declare abstract class Secret { private key: string; abstract read(): string; }
        \\export enum State { Ready = 3, Done = 5 }
        \\export declare const state: State;
    , .{ .strict = true, .no_emit = true, .importer_path = "/first.ts" });
    defer {
        first.deinit();
        T.allocator.destroy(first);
    }
    const second = try compileSource(T.allocator,
        \\export interface Box<T> { value: T; }
        \\export declare function identity<T extends number = 42>(value: T): Box<T>;
        \\export declare function guard(value: unknown): value is number;
        \\export declare abstract class Secret { private key: number; abstract read(): number; }
        \\export enum State { Ready = 3, Done = 5 }
        \\export declare const state: State;
    , .{ .strict = true, .no_emit = true, .importer_path = "/second.ts" });
    defer {
        second.deinit();
        T.allocator.destroy(second);
    }
    try T.expect(!first.has_errors and !second.has_errors);
    var destination = try ts_checker.Interner.init(T.allocator);
    defer destination.deinit();
    var strings = try string_interner.Interner.init(T.allocator);
    defer strings.deinit();
    // An identical erased shape must not absorb either imported predicate.
    const plain_signature = try destination.internSignature(&.{ts_checker.Primitive.unknown}, ts_checker.Primitive.boolean_t, false);
    var origins = source_owners.Registry.init(T.allocator);
    defer origins.deinit();
    const first_owner = try origins.register(try first.sourceOwner("/first.ts"));
    const second_owner = try origins.register(try second.sourceOwner("/second.ts"));
    var first_import = try origins.importOwner(&destination, &strings, first_owner);
    defer first_import.deinit();
    var second_import = try origins.importOwner(&destination, &strings, second_owner);
    defer second_import.deinit();
    const first_ids = first_import.types.ids;
    const second_ids = second_import.types.ids;
    const first_checked = &first_import.types.checked;
    const second_checked = &second_import.types.checked;

    const first_guard = try first_ids.typeId(try testCheckedValueType(first, "guard"));
    const second_guard = try second_ids.typeId(try testCheckedValueType(second, "guard"));
    try T.expect(plain_signature != first_guard and plain_signature != second_guard and first_guard != second_guard);
    try T.expectEqual(ts_checker.Primitive.string_t, first_checked.signature_predicates.get(first_guard).?.target_type);
    try T.expectEqual(ts_checker.Primitive.number_t, second_checked.signature_predicates.get(second_guard).?.target_type);
    const first_handle = first_checked.signature_decl_nodes.get(first_guard).?;
    const first_origin = try origins.declaration(first_handle);
    const second_origin = try origins.declaration(second_checked.signature_decl_nodes.get(second_guard).?);
    try T.expect(first_origin.owner == first_owner and second_origin.owner == second_owner);
    try T.expectEqualStrings("/first.ts", first_origin.source.path);
    try T.expectEqualStrings("/second.ts", second_origin.source.path);
    for ([_]source_owners.Declaration{ first_origin, second_origin }) |origin| {
        try T.expectEqual(hir_mod.NodeKind.fn_decl, origin.source.hir.kindOf(origin.node));
        try T.expect(std.mem.indexOf(u8, origin.text(), "function guard") != null);
    }

    const first_identity = try first_ids.typeId(try testCheckedValueType(first, "identity"));
    const second_identity = try second_ids.typeId(try testCheckedValueType(second, "identity"));
    const first_param = first_checked.generic_signature_params.get(first_identity).?[0];
    const second_param = second_checked.generic_signature_params.get(second_identity).?[0];
    try T.expect(first_param != second_param);
    try T.expectEqual(ts_checker.Primitive.string_t, destination.pool.type_parameter_payloads.items[destination.pool.payloadOf(first_param)].constraint);
    try T.expectEqual(ts_checker.Primitive.number_t, destination.pool.type_parameter_payloads.items[destination.pool.payloadOf(second_param)].constraint);
    try T.expectEqual(first_param, destination.objectMember(destination.signatureReturn(first_identity).?, strings.lookup("value").?).?);
    try T.expectEqual(second_param, destination.objectMember(destination.signatureReturn(second_identity).?, strings.lookup("value").?).?);
    const secret = strings.lookup("Secret").?;
    const first_class = first_checked.class_instance_types.get(secret).?;
    const second_class = second_checked.class_instance_types.get(secret).?;
    try T.expect(first_class != second_class);
    try T.expect(first_checked.class_private_members.get(secret).?.contains(strings.lookup("key").?));
    try T.expect(second_checked.class_private_members.get(secret).?.contains(strings.lookup("key").?));
    try T.expectEqual(first_owner, (try origins.declaration(first_checked.class_decl_by_instance.get(first_class).?)).owner);
    try T.expectEqual(second_owner, (try origins.declaration(second_checked.class_decl_by_instance.get(second_class).?)).owner);
    const first_state = try first_ids.typeId(try testCheckedValueType(first, "state"));
    const second_state = try second_ids.typeId(try testCheckedValueType(second, "state"));
    try T.expect(first_state != second_state);
    try T.expectEqual(first_owner, (try origins.declaration(first_checked.enum_nominal_decls.get(first_state).?)).owner);
    try T.expectEqual(second_owner, (try origins.declaration(second_checked.enum_nominal_decls.get(second_state).?)).owner);

    const choose = try first_ids.typeId(try testCheckedValueType(first, "choose"));
    const choose_params = destination.signatureParams(choose);
    try T.expectEqual(choose_params[0], first_checked.no_infer_types.get(choose_params[1]).?);
    const attributes = first_checked.type_names.get(strings.lookup("Attributes").?).?;
    try T.expect(first_checked.readonly_index_types.contains(attributes));
    const pattern_index = first_checked.pattern_index_signatures.get(attributes).?[0];
    try T.expectEqual(ts_checker.Primitive.string_t, pattern_index.value_type);
    try T.expectEqual(first_owner, (try origins.declaration(pattern_index.decl_node)).owner);
    const repeated = first_checked.generic_aliases.get(strings.lookup("Repeated").?).?;
    const segments = first_checked.symbolic_tuple_layouts.get(repeated.body).?;
    try T.expectEqual(@as(usize, 3), segments.len);
    try T.expectEqual(repeated.params[0], segments[0].type);
    try T.expectEqual(repeated.params[0], segments[2].type);
    try T.expectEqual(ts_checker.Primitive.number_t, segments[1].type);
    try T.expect(segments[0].is_variadic and !segments[1].is_variadic and segments[2].is_variadic);

    const tuple = try first_ids.typeId(try testCheckedValueType(first, "tuple"));
    const fixed = try first_ids.typeId(try testCheckedValueType(first, "fixed"));
    const wrong = try first_ids.typeId(try testCheckedValueType(first, "wrong"));
    // Invalidate source ownership before mutating its storage. Structural
    // relations can still use the independent payload/metadata copies, but
    // source-dependent semantic lookup must now reject the stale handles.
    try origins.unregister(first_owner);
    try origins.unregister(second_owner);
    try T.expectError(error.InvalidOwner, origins.declaration(first_handle));
    first.checked_types.deinit(T.allocator);
    second.checked_types.deinit(T.allocator);
    var engine = try ts_checker.Engine.init(T.allocator, &destination);
    defer engine.deinit();
    engine.setStringInterner(&strings);
    engine.setRestSignatures(&first_checked.rest_signatures);
    try T.expect(try engine.isAssignableTo(tuple, fixed));
    try T.expect(try engine.isAssignableTo(fixed, tuple));
    try T.expect(!try engine.isAssignableTo(wrong, tuple));
    try T.expect(!try engine.isAssignableTo(tuple, wrong));
    try T.expectEqualStrings("value", strings.get(first_checked.signature_param_names.get(first_identity).?[0]));
    try T.expectEqual(ts_checker.Primitive.string_t, first_checked.signature_predicates.get(first_guard).?.target_type);
    try T.expectEqual(ts_checker.Primitive.number_t, second_checked.signature_predicates.get(second_guard).?.target_type);
    try T.expect(!first_checked.signature_predicates.contains(plain_signature));
    try T.expect(!second_checked.signature_predicates.contains(plain_signature));
}

test "driver: arrow function" {
    var c = try compileSource(T.allocator, "let inc = (n: number) => n + 1;", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(std.mem.indexOf(u8, c.js, "let inc = (n) => n + 1;") != null);
}

test "driver: interfaces erase, classes don't" {
    var c = try compileSource(T.allocator,
        \\interface Greet { hi(): void; }
        \\class Hello { greet() { return "hi"; } }
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(std.mem.indexOf(u8, c.js, "Greet") == null);
    try T.expect(std.mem.indexOf(u8, c.js, "class Hello") != null);
    const cls = c.lookupTopLevel("Hello") orelse return error.NoCls;
    try T.expect(cls.flags.is_class);
}

test "driver: imports survive type-erasure" {
    var c = try compileSource(T.allocator, "import { useState, type FC } from \"react\";", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // Outer import is *not* type-only, so it emits.
    try T.expect(std.mem.indexOf(u8, c.js, "import {") != null);
    try T.expect(std.mem.indexOf(u8, c.js, "react") != null);
}

test "driver: type-only import erases entirely" {
    var c = try compileSource(T.allocator, "import type { FC } from \"react\";", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expectEqualStrings("", c.js);
}

test "driver: checker related-info propagates across the boundary (TS1380 carries TS1376)" {
    // `import Bar = Foo;` where Foo is a type-only import → TS1380 with a
    // TS1376 "'Foo' was imported here." related anchor. The driver must
    // carry that related-info through to its own Diagnostic (it used to
    // drop it), with the anchor resolved to a byte position.
    var c = try compileSource(
        T.allocator,
        "import type { Foo } from \"./mod\";\nimport Bar = Foo;\n",
        .{ .no_emit = true },
    );
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_1380 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1380) {
            saw_1380 = true;
            try T.expect(d.related.len >= 1);
            try T.expectEqual(@as(u32, 1376), d.related[0].code);
            try T.expectEqualStrings("'Foo' was imported here.", d.related[0].message);
            // The anchor was resolved to a real source position (the
            // `import type` line), not left at 0.
            try T.expect(d.related[0].pos > 0);
        }
    }
    try T.expect(saw_1380);
}

test "driver: parser related-info propagates across the boundary (TS1005 carries TS1007 matched-pair anchor)" {
    // `if (x { ...` — parser hits an unexpected `{` while looking for
    // the close paren; tsc emits TS1005 `')' expected.` with a TS1007
    // `The parser expected to find a ')' to match the '(' token here.`
    // related anchor pointing at the opening paren. The driver must
    // carry that related-info through (parser previously had no related
    // channel at all).
    var c = try compileSource(
        T.allocator,
        "if (x { console.log(); }\n",
        .{ .no_emit = true },
    );
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_1005_with_1007 = false;
    for (c.diagnostics.items) |d| {
        if (d.code != 1005) continue;
        if (!std.mem.eql(u8, d.message, "')' expected.")) continue;
        for (d.related) |r| {
            if (r.code == 1007 and
                std.mem.indexOf(u8, r.message, "to match the '(' token here") != null)
            {
                saw_1005_with_1007 = true;
                // anchor resolved at the opening paren — column 4 in
                // `if (x {` (0-indexed 3).
                try T.expect(r.pos > 0);
            }
        }
    }
    try T.expect(saw_1005_with_1007);
}

test "driver: control flow round-trips" {
    var c = try compileSource(T.allocator,
        \\function abs(n: number): number {
        \\  if (n < 0) return -n;
        \\  return n;
        \\}
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(std.mem.indexOf(u8, c.js, "function abs") != null);
    try T.expect(std.mem.indexOf(u8, c.js, "if (") != null);
    try T.expect(std.mem.indexOf(u8, c.js, "return") != null);
}

test "driver: type-check assigns TypeIds to expressions" {
    var c = try compileSource(T.allocator, "let x: number = 42;", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const decl = stmts[0];
    const init_node = hir_mod.varDeclOf(&c.hir, decl).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.number_t), c.hir.typeOf(init_node));
}

test "driver: call expression returns its function's return type" {
    var c = try compileSource(T.allocator,
        \\function id(x: number): string { return ""; }
        \\let r = id(1);
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const r_decl = stmts[1];
    const init_node = hir_mod.varDeclOf(&c.hir, r_decl).init;
    try T.expectEqual(hir_mod.NodeKind.call_expr, c.hir.kindOf(init_node));
    // r should be string (the return type of id).
    try T.expectEqual(@as(u32, ts_checker.Primitive.string_t), c.hir.typeOf(init_node));
}

test "driver: inferred tuple keys instantiate mapped generic returns" {
    var c = try compileSource(T.allocator,
        \\interface Entity<N extends number> {
        \\  readonly id: N;
        \\  readonly label: `entity-${N}`;
        \\  readonly active: boolean;
        \\}
        \\type PickFields<T, K extends keyof T> = { readonly [P in K]: T[P] };
        \\declare function project<T, K extends readonly (keyof T)[]>(value: T, keys: K): PickFields<T, K[number]>;
        \\declare function field<T, K extends keyof T>(value: T, key: K): T[K];
        \\const entity: Entity<1> = { id: 1, label: "entity-1", active: true };
        \\const selected = project(entity, ["id", "label"] as const);
        \\const label: "entity-1" = field(selected, "label");
    , .{ .strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2322);
        try T.expect(d.code != 2345);
    }
}

test "driver: emitWithCache hits on repeat compile" {
    var cache = try ts_cache.Cache.init(T.allocator, null);
    defer cache.deinit();

    const src = "let x: number = 42;";
    var r1 = try emitWithCache(T.allocator, src, &cache, "", .{});
    defer r1.deinit(T.allocator);
    try T.expect(!r1.from_cache);
    try T.expectEqualStrings("let x = 42;", r1.js);

    var r2 = try emitWithCache(T.allocator, src, &cache, "", .{});
    defer r2.deinit(T.allocator);
    try T.expect(r2.from_cache);
    try T.expectEqualStrings("let x = 42;", r2.js);
}

test "driver: emitWithCache distinct sources produce distinct entries" {
    var cache = try ts_cache.Cache.init(T.allocator, null);
    defer cache.deinit();

    var ra = try emitWithCache(T.allocator, "let a = 1;", &cache, "", .{});
    defer ra.deinit(T.allocator);
    var rb = try emitWithCache(T.allocator, "let b = 2;", &cache, "", .{});
    defer rb.deinit(T.allocator);

    try T.expect(!std.mem.eql(u8, ra.js, rb.js));
    try T.expectEqual(@as(u32, 2), cache.count());
}

test "driver: emitWithCache keeps source and config boundaries distinct" {
    var cache = try ts_cache.Cache.init(T.allocator, null);
    defer cache.deinit();

    // The old source + "|" + config scheme mapped both requests to "1|2;".
    var first = try emitWithCache(T.allocator, "1", &cache, "2;", .{});
    defer first.deinit(T.allocator);
    var second = try emitWithCache(T.allocator, "1|2;", &cache, "", .{});
    defer second.deinit(T.allocator);

    try T.expect(!first.from_cache);
    try T.expect(!second.from_cache);
    try T.expectEqual(@as(u32, 2), cache.count());
    try T.expect(!std.mem.eql(u8, first.js, second.js));
}

test "driver: emitWithCache keys on the file extension and JSX runtime" {
    var cache = try ts_cache.Cache.init(T.allocator, null);
    defer cache.deinit();

    const src = "let x = 1;";
    const variants = [_]CompileOptions{
        .{},
        .{ .importer_path = "/a.mts" },
        .{ .importer_path = "/a.cts" },
        .{ .emit = .{ .jsx_runtime = .automatic } },
    };
    for (variants) |options| {
        var result = try emitWithCache(T.allocator, src, &cache, "", options);
        defer result.deinit(T.allocator);
        try T.expect(!result.from_cache);
    }
    try T.expectEqual(@as(u32, variants.len), cache.count());
}

test "driver: TS2554 argument count mismatch" {
    var c = try compileSource(T.allocator,
        \\function f(a: number): number { return a; }
        \\f(1, 2);
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_2554 = false;
    for (c.diagnostics.items) |d| {
        if (std.mem.indexOf(u8, d.message, "Expected 1 arguments, but got 2") != null) {
            saw_2554 = true;
            break;
        }
    }
    try T.expect(saw_2554);
    try T.expect(c.has_errors);
}

test "driver: too-few argument diagnostics carry missing-parameter related info" {
    var c = try compileSource(T.allocator,
        \\function named(a: number): void {}
        \\function binding({ x }: { x: number }): void {}
        \\function rest(...items: [number]): void {}
        \\named();
        \\binding();
        \\rest();
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_6210 = false;
    var saw_6211 = false;
    var saw_6236 = false;
    for (c.diagnostics.items) |d| {
        if (d.code != 2554 and d.code != 2555) continue;
        for (d.related) |r| {
            switch (r.code) {
                6210 => {
                    saw_6210 = true;
                    try T.expectEqualStrings("An argument for 'a' was not provided.", r.message);
                },
                6211 => {
                    saw_6211 = true;
                    try T.expectEqualStrings("An argument matching this binding pattern was not provided.", r.message);
                },
                6236 => {
                    saw_6236 = true;
                    try T.expectEqualStrings("Arguments for the rest parameter 'items' were not provided.", r.message);
                },
                else => {},
            }
        }
    }
    try T.expect(saw_6210);
    try T.expect(saw_6211);
    try T.expect(saw_6236);
}

test "driver: TS2345 argument type mismatch" {
    var c = try compileSource(T.allocator,
        \\function f(a: number): number { return a; }
        \\f("hi");
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // The checker now emits the upstream-shaped envelope
    //   `Argument of type '…' is not assignable to parameter of type '…'.`
    // when both arg and param render through `simpleDiagnosticTypeName`,
    // so test for the stable `is not assignable to parameter` substring
    // shared by both the rich and fallback forms.
    var saw_2345 = false;
    for (c.diagnostics.items) |d| {
        if (std.mem.indexOf(u8, d.message, "is not assignable to parameter") != null) {
            saw_2345 = true;
            break;
        }
    }
    try T.expect(saw_2345);
}

test "driver: strict enables property initialization checking" {
    var c = try compileSource(T.allocator,
        \\class C { x: string; }
    , .{ .strict = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_2564 = false;
    for (c.diagnostics.items) |d| {
        if (std.mem.indexOf(u8, d.message, "has no initializer") != null) {
            saw_2564 = true;
            break;
        }
    }
    try T.expect(saw_2564);
}

test "driver: TS2345 silent for assignable arg" {
    var c = try compileSource(T.allocator,
        \\function f(a: number): number { return a; }
        \\f(42);
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(std.mem.indexOf(u8, d.message, "Argument is not assignable") == null);
    }
}

test "driver: array literal builds Array<T> shape with number indexer" {
    var c = try compileSource(T.allocator, "let xs = [1, 2, 3];", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const init_node = hir_mod.varDeclOf(&c.hir, stmts[0]).init;
    const t = c.hir.typeOf(init_node);
    // [1, 2, 3] → object type with `[i: number]: number` and `length: number`.
    try T.expect(c.type_interner.pool.flagsOf(t).is_object_type);
    try T.expectEqual(@as(u32, ts_checker.Primitive.number_t), c.type_interner.objectNumberIndex(t));
}

test "driver: heterogeneous array literal builds Array<T|U>" {
    var c = try compileSource(T.allocator, "let xs = [1, \"hi\"];", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const init_node = hir_mod.varDeclOf(&c.hir, stmts[0]).init;
    const t = c.hir.typeOf(init_node);
    try T.expect(c.type_interner.pool.flagsOf(t).is_object_type);
    const elem_t = c.type_interner.objectNumberIndex(t);
    try T.expect(c.type_interner.pool.flagsOf(elem_t).is_union);
}

test "driver: object literal infers shape; member access types correctly" {
    var c = try compileSource(T.allocator,
        \\let p = { x: 1, y: "hi" };
        \\let nx = p.x;
        \\let sy = p.y;
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const nx_init = hir_mod.varDeclOf(&c.hir, stmts[1]).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.number_t), c.hir.typeOf(nx_init));
    const sy_init = hir_mod.varDeclOf(&c.hir, stmts[2]).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.string_t), c.hir.typeOf(sy_init));
}

test "driver: arrow function with explicit signature gets a signature TypeId" {
    var c = try compileSource(T.allocator,
        \\let f = (x: number): string => "hi";
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const f_decl = stmts[0];
    const init_node = hir_mod.varDeclOf(&c.hir, f_decl).init;
    const sig_t = c.hir.typeOf(init_node);
    try T.expect(c.type_interner.pool.flagsOf(sig_t).is_signature);
    const ret = c.type_interner.signatureReturn(sig_t).?;
    try T.expectEqual(@as(u32, ts_checker.Primitive.string_t), ret);
}

test "driver: arrow assigned to function-type annotation type-checks" {
    var c = try compileSource(T.allocator,
        \\let f: (n: number) => string = (n) => "x";
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // Should not produce a "not assignable" diagnostic.
    for (c.diagnostics.items) |d| {
        try T.expect(std.mem.indexOf(u8, d.message, "not assignable") == null);
    }
}

test "driver: parser diagnostics preserve span length for exact ordering" {
    var c = try compileSource(T.allocator,
        \\enum E {
        \\    [e] = id++
        \\    [e2] = 1
        \\}
    , .{ .syntax_target_es2015 = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_span_1357 = false;
    var saw_span_1164 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1357) {
            saw_span_1357 = d.span_len == 1;
        } else if (d.code == 1164 and d.line == 3) {
            saw_span_1164 = d.span_len == 4;
        }
    }
    try T.expect(saw_span_1357);
    try T.expect(saw_span_1164);
}

test "driver: missing template parameter orders implicit any before identifier expected" {
    var c = try compileSource(T.allocator,
        \\function f(`hello`);
        \\function f(x: string);
        \\function f(x: string) { return x; }
    , .{
        .no_emit = true,
        .syntax_target_es2015 = true,
        .strict_flags = .{ .no_implicit_any = true },
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var same_position_codes: [2]u32 = undefined;
    var count: usize = 0;
    for (c.diagnostics.items) |diagnostic| {
        if (diagnostic.pos == 11 and (diagnostic.code == 7006 or diagnostic.code == 1003)) {
            same_position_codes[count] = diagnostic.code;
            count += 1;
        }
    }
    try T.expectEqual(@as(usize, 2), count);
    try T.expectEqualSlices(u32, &.{ 7006, 1003 }, &same_position_codes);
}

test "driver: missing comma operand keeps tsgo diagnostic order" {
    var c = try compileSource(T.allocator,
        \\declare var ANY: any;
        \\(, ANY);
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var codes: [2]u32 = undefined;
    var count: usize = 0;
    for (c.diagnostics.items) |diagnostic| {
        try T.expect(diagnostic.code != 2304);
        if (diagnostic.code == 2695 or diagnostic.code == 1109) {
            codes[count] = diagnostic.code;
            count += 1;
        }
    }
    try T.expectEqual(@as(usize, 2), count);
    try T.expectEqualSlices(u32, &.{ 2695, 1109 }, &codes);
}

test "driver: statement import type in JavaScript anchors TS8006 at import" {
    const source = "import type A from './a';";
    var c = try compileSource(T.allocator, source, .{
        .allow_js = true,
        .importer_path = "/a.js",
        .no_emit = true,
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    const import_pos: u32 = @intCast(std.mem.indexOf(u8, source, "import type").?);
    var found = false;
    for (c.diagnostics.items) |diagnostic| {
        if (diagnostic.code != 8006) continue;
        found = true;
        try T.expectEqual(import_pos, diagnostic.pos);
        try T.expectEqualStrings("'import type' declarations can only be used in TypeScript files.", diagnostic.message);
    }
    try T.expect(found);
}

test "driver: let-array parse recovery suppresses grammar diagnostics" {
    var c = try compileSource(T.allocator,
        \\var let: any;
        \\let[0] = 100;
    , .{
        .no_emit = true,
        .always_strict = true,
        .syntax_target_es2015 = true,
        .strict_flags = .{ .no_implicit_any = true },
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_1181 = false;
    var saw_1005 = false;
    var saw_1128 = false;
    for (c.diagnostics.items) |diagnostic| {
        switch (diagnostic.code) {
            1181 => saw_1181 = true,
            1005 => saw_1005 = true,
            1128 => saw_1128 = true,
            1182, 1212 => return error.TestUnexpectedResult,
            else => {},
        }
    }
    try T.expect(saw_1181 and saw_1005 and saw_1128);
}

test "driver: importHelpers diagnoses missing Stage 3 decorator helpers" {
    const source =
        \\// @target: es2022
        \\// @importHelpers: true
        \\// @module: commonjs
        \\// @moduleResolution: classic
        \\// @filename: main.ts
        \\export {};
        \\declare var dec: any;
        \\@dec class C { @dec static #method() {} }
        \\// @filename: tslib.d.ts
        \\export {}
    ;
    var c = try compileSource(T.allocator, source, .{
        .no_emit = true,
        .emit = .{ .import_helpers = true, .es_target = .es2022 },
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var helper_count: usize = 0;
    for (c.diagnostics.items) |d| {
        if (d.code == 2343) helper_count += 1;
        try T.expect(d.code != 2354);
    }
    try T.expectEqual(@as(usize, 3), helper_count);
}

test "driver: importHelpers detects lowered resource declarations" {
    try T.expect(!sourceTargetNeedsResourceLowering("// @target: es5, esnext"));
    const source =
        \\export {};
        \\using value = null;
    ;
    var c = try compileSource(T.allocator, source, .{
        .no_emit = true,
        .emit = .{ .import_helpers = true, .es_target = .es2022 },
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    const using_pos = std.mem.indexOf(u8, source, "using").?;
    var saw_2354 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2354 and d.pos == using_pos) saw_2354 = true;
    }
    try T.expect(saw_2354);

    var native = try compileSource(T.allocator, source, .{
        .no_emit = true,
        .emit = .{ .import_helpers = true, .es_target = .esnext },
    });
    defer {
        native.deinit();
        T.allocator.destroy(native);
    }
    for (native.diagnostics.items) |d| try T.expect(d.code != 2354);
}

test "driver: importHelpers reports missing tslib for commonjs namespace re-export helper" {
    const source =
        \\// @importHelpers: true
        \\export * as ns from "./a";
    ;
    var c = try compileSource(T.allocator, source, .{
        .no_emit = true,
        .module_kind = "commonjs",
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_2354 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2354 and d.pos == 24 and
            std.mem.indexOf(u8, d.message, "module 'tslib' cannot be found") != null)
        {
            saw_2354 = true;
        }
    }
    try T.expect(saw_2354);
}

test "driver: importHelpers reports missing tslib for interop default re-export" {
    const source =
        \\// @importHelpers: true
        \\// @esModuleInterop: true
        \\export { default as value } from "./a";
    ;
    var c = try compileSource(T.allocator, source, .{
        .no_emit = true,
        .module_kind = "commonjs",
        .emit = .{ .es_module_interop = true },
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    const expected: u32 = @intCast(std.mem.indexOf(u8, source, "default") orelse return error.TestUnexpectedResult);
    var saw_2354 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2354 and d.pos == expected and
            std.mem.indexOf(u8, d.message, "module 'tslib' cannot be found") != null)
        {
            saw_2354 = true;
        }
    }
    try T.expect(saw_2354);
}

test "driver: importHelpers reports incompatible private field helper arity" {
    const source =
        \\// @target: es2015
        \\// @importHelpers: true
        \\// @filename: main.ts
        \\export {};
        \\class C {
        \\    #x = 1;
        \\    get() { return this.#x; }
        \\}
        \\
        \\// @filename: tslib.d.ts
        \\export declare function __classPrivateFieldGet(receiver: any, state: any, kind: any): any;
        \\export declare function __classPrivateFieldSet(receiver: any, state: any, value: any, kind: any): any;
    ;
    var c = try compileSource(T.allocator, source, .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_get = false;
    var saw_set = false;
    for (c.diagnostics.items) |d| {
        if (d.code != 2807) continue;
        if (std.mem.indexOf(u8, d.message, "'__classPrivateFieldGet' with 4 parameters") != null) saw_get = true;
        if (std.mem.indexOf(u8, d.message, "'__classPrivateFieldSet' with 5 parameters") != null) saw_set = true;
    }
    try T.expect(saw_get);
    try T.expect(saw_set);
}

test "driver: importHelpers reports incompatible array spread helper arity at ES5" {
    const source =
        \\// @importHelpers: true
        \\// @filename: main.ts
        \\export {};
        \\const values = [1, , 2];
        \\const result = [0, ...values, 3];
        \\// @filename: tslib.d.ts
        \\declare module "tslib" {
        \\    function __spreadArray(to: any[], from: any[]): any[];
        \\}
    ;
    var c = try compileSource(T.allocator, source, .{
        .no_emit = true,
        .emit = .{ .import_helpers = true, .es_target = .es5 },
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    const spread_pos: u32 = @intCast(std.mem.indexOf(u8, source, "...values").?);
    var saw_2807 = false;
    for (c.diagnostics.items) |d| {
        if (d.code != 2807 or std.mem.indexOf(u8, d.message, "'__spreadArray' with 3 parameters") == null) continue;
        try T.expectEqual(spread_pos, d.pos);
        try T.expectEqual(@as(u32, "...values".len), d.span_len);
        saw_2807 = true;
    }
    try T.expect(saw_2807);
}

test "driver: importHelpers resolves private helpers from tslib package index" {
    const source =
        \\// @target: es2015
        \\// @importHelpers: true
        \\// @filename: main.ts
        \\export class C {
        \\    #x = 1;
        \\    set(v: number) { this.#x = v; }
        \\    get() { return this.#x; }
        \\}
        \\
        \\// @filename: node_modules/tslib/index.d.ts
        \\export declare function __classPrivateFieldGet(receiver: any, state: any): any;
        \\export declare function __classPrivateFieldSet(receiver: any, state: any, value: any): any;
    ;
    var c = try compileSource(T.allocator, source, .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    const set_pos: u32 = @intCast(std.mem.indexOf(u8, source, "this.#x =").?);
    const get_pos: u32 = @intCast(std.mem.indexOf(u8, source, "this.#x;").?);
    var saw_get = false;
    var saw_set = false;
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2354);
        if (d.code != 2807) continue;
        if (std.mem.indexOf(u8, d.message, "'__classPrivateFieldGet'") != null) {
            try T.expectEqual(get_pos, d.pos);
            saw_get = true;
        }
        if (std.mem.indexOf(u8, d.message, "'__classPrivateFieldSet'") != null) {
            try T.expectEqual(set_pos, d.pos);
            saw_set = true;
        }
    }
    try T.expect(saw_get);
    try T.expect(saw_set);
}

test "driver: discriminated union narrowing — string discriminant" {
    var c = try compileSource(T.allocator,
        \\type Shape = { kind: "circle"; r: number } | { kind: "square"; w: number };
        \\function area(s: Shape) {
        \\  if (s.kind === "circle") {
        \\    let rr = s.r;
        \\  }
        \\}
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // No "Property does not exist" diagnostic for s.r (since s
    // narrowed to the circle variant inside the if-then).
    for (c.diagnostics.items) |d| {
        try T.expect(std.mem.indexOf(u8, d.message, "does not exist") == null);
    }
}

test "driver: explicit type-args on a generic call parse + compile" {
    var c = try compileSource(T.allocator,
        \\function id<T>(x: T): T { return x; }
        \\let r = id<number>(42);
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // Should not produce a parse error.
    for (c.diagnostics.items) |d| {
        try T.expect(d.phase != .parse);
    }
    // Output JS strips the type args.
    try T.expect(std.mem.indexOf(u8, c.js, "id(42)") != null);
}

test "driver: explicit generic callbacks use concrete dependent defaults" {
    const source =
        \\interface Trait { state: { def: any; [key: string]: any } }
        \\interface Creator<T extends Trait, D = T["state"]["def"]> { new (def: D): T }
        \\declare function create<T extends Trait, D = T["state"]["def"]>(
        \\  name: string, initializer: (instance: T, def: D) => void
        \\): Creator<T, D>;
        \\class Collection<T> {
        \\  add(value: T): this { void value; return this; }
        \\  has(value: T): boolean { return value !== undefined; }
        \\}
        \\interface ModelDef { kind: "model" }
        \\interface Model extends Trait {
        \\  state: { def: ModelDef; output: string; traits: Collection<string> };
        \\}
        \\const oneGood = create<Model>("oneGood", (instance, def) => {
        \\  const kind: "model" = def.kind;
        \\  const output: string = instance.state.output;
        \\  void kind; void output;
        \\});
        \\const twoGood = create<Model, ModelDef>("twoGood", (instance, def) => {
        \\  const kind: "model" = def.kind;
        \\  const output: string = instance.state.output;
        \\  void kind; void output;
        \\});
        \\const oneBad = create<Model>("oneBad", (instance, def) => {
        \\  const wrongDefOne: "other" = def.kind;
        \\  def.oneMissing;
        \\  const wrongOutputOne: number = instance.state.output;
        \\  instance.state.oneMissing;
        \\});
        \\const twoBad = create<Model, ModelDef>("twoBad", (instance, def) => {
        \\  const wrongDefTwo: "other" = def.kind;
        \\  def.twoMissing;
        \\  const wrongOutputTwo: number = instance.state.output;
        \\  instance.state.twoMissing;
        \\});
    ;
    var c = try compileSource(T.allocator, source, .{ .strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    try T.expectEqual(@as(usize, 8), c.diagnostics.items.len);
    for ([_]struct { marker: []const u8, code: u32 }{
        .{ .marker = "wrongDefOne", .code = 2322 },
        .{ .marker = "def.oneMissing", .code = 2339 },
        .{ .marker = "wrongOutputOne", .code = 2322 },
        .{ .marker = "state.oneMissing", .code = 2339 },
        .{ .marker = "wrongDefTwo", .code = 2322 },
        .{ .marker = "def.twoMissing", .code = 2339 },
        .{ .marker = "wrongOutputTwo", .code = 2322 },
        .{ .marker = "state.twoMissing", .code = 2339 },
    }) |expected| {
        const start: u32 = @intCast(std.mem.indexOf(u8, source, expected.marker).?);
        var found = false;
        for (c.diagnostics.items) |diagnostic| {
            if (diagnostic.code != expected.code) continue;
            if (diagnostic.pos >= start and diagnostic.pos <= start + expected.marker.len + 24) found = true;
        }
        try T.expect(found);
    }
}

test "driver: comparison still parses as binop (no false-positive type args)" {
    var c = try compileSource(T.allocator,
        \\let a = 1;
        \\let b = 2;
        \\let c2 = a < b;
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.phase != .parse);
    }
    try T.expect(std.mem.indexOf(u8, c.js, "a < b") != null);
}

test "driver: object annotation accepts a shape-compatible literal" {
    var c = try compileSource(T.allocator,
        \\let p: { x: number; y: string } = { x: 1, y: "hi" };
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // No "not assignable" diagnostic.
    for (c.diagnostics.items) |d| {
        try T.expect(std.mem.indexOf(u8, d.message, "not assignable") == null);
    }
}

test "driver: object annotation rejects shape with missing required prop" {
    var c = try compileSource(T.allocator,
        \\let p: { x: number; y: string } = { x: 1 };
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_mismatch = false;
    for (c.diagnostics.items) |d| {
        // Either the generic TS2322 ("not assignable") or the more
        // specific TS2741 ("Property 'y' is missing in type ...")
        // satisfies the rejection contract.
        if (std.mem.indexOf(u8, d.message, "not assignable") != null or
            std.mem.indexOf(u8, d.message, "is missing in type") != null)
        {
            saw_mismatch = true;
            break;
        }
    }
    try T.expect(saw_mismatch);
}

test "driver: optional prop on annotation tolerates missing source key" {
    var c = try compileSource(T.allocator,
        \\let p: { x: number; y?: string } = { x: 1 };
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(std.mem.indexOf(u8, d.message, "not assignable") == null);
    }
}

test "driver: object annotation accepts extra source props" {
    var c = try compileSource(T.allocator,
        \\let p: { x: number } = { x: 1, y: "extra" };
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(std.mem.indexOf(u8, d.message, "not assignable") == null);
    }
}

test "driver: generic identity function infers T from argument" {
    var c = try compileSource(T.allocator,
        \\function id<T>(x: T): T { return x; }
        \\let n = id(42);
        \\let s = id("hi");
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const n_init = hir_mod.varDeclOf(&c.hir, stmts[1]).init;
    const s_init = hir_mod.varDeclOf(&c.hir, stmts[2]).init;
    // Without instantiation we'd see the unsubstituted type
    // parameter. With it, n is number and s is string.
    try T.expectEqual(@as(u32, ts_checker.Primitive.number_t), c.hir.typeOf(n_init));
    try T.expectEqual(@as(u32, ts_checker.Primitive.string_t), c.hir.typeOf(s_init));
}

test "driver: typeof narrowing in else branch flips" {
    var c = try compileSource(T.allocator,
        \\function f(x: any) {
        \\  if (typeof x === "string") {
        \\    let s = x;
        \\  } else {
        \\    let n = x;
        \\  }
        \\}
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // Within the else branch, x narrows by subtracting `string`
    // from x's current type. For `any`, subtraction is a no-op
    // (matches tsc — `any minus T = any`), so the else branch
    // keeps `any`. The narrowing is still observable in the then
    // branch where x narrows to `string`.
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const fn_node = stmts[0];
    const f = hir_mod.fnDeclOf(&c.hir, fn_node);
    const body_stmts = hir_mod.blockStmts(&c.hir, f.body);
    const if_stmt = body_stmts[0];
    const ifp = hir_mod.ifOf(&c.hir, if_stmt);
    const then_stmts = hir_mod.blockStmts(&c.hir, ifp.then_branch);
    const s_decl = then_stmts[0];
    const s_init = hir_mod.varDeclOf(&c.hir, s_decl).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.string_t), c.hir.typeOf(s_init));
    const else_stmts = hir_mod.blockStmts(&c.hir, ifp.else_branch);
    const n_decl = else_stmts[0];
    const n_init = hir_mod.varDeclOf(&c.hir, n_decl).init;
    // any minus string = any (tsc-compatible behavior).
    try T.expectEqual(@as(u32, ts_checker.Primitive.any), c.hir.typeOf(n_init));
}

test "driver: typeof narrowing on union subtracts in else branch" {
    var c = try compileSource(T.allocator,
        \\function f(x: string | number) {
        \\  if (typeof x === "string") {
        \\    let s = x;
        \\  } else {
        \\    let n = x;
        \\  }
        \\}
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const fn_node = stmts[0];
    const f = hir_mod.fnDeclOf(&c.hir, fn_node);
    const body_stmts = hir_mod.blockStmts(&c.hir, f.body);
    const if_stmt = body_stmts[0];
    const ifp = hir_mod.ifOf(&c.hir, if_stmt);
    const then_stmts = hir_mod.blockStmts(&c.hir, ifp.then_branch);
    const s_init = hir_mod.varDeclOf(&c.hir, then_stmts[0]).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.string_t), c.hir.typeOf(s_init));
    const else_stmts = hir_mod.blockStmts(&c.hir, ifp.else_branch);
    const n_init = hir_mod.varDeclOf(&c.hir, else_stmts[0]).init;
    // (string | number) minus string = number.
    try T.expectEqual(@as(u32, ts_checker.Primitive.number_t), c.hir.typeOf(n_init));
}

test "driver: null guard narrows in then branch" {
    var c = try compileSource(T.allocator,
        \\function f(x: any) {
        \\  if (x === null) {
        \\    let n = x;
        \\  }
        \\}
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const fn_node = stmts[0];
    const f = hir_mod.fnDeclOf(&c.hir, fn_node);
    const body_stmts = hir_mod.blockStmts(&c.hir, f.body);
    const if_stmt = body_stmts[0];
    const ifp = hir_mod.ifOf(&c.hir, if_stmt);
    const then_stmts = hir_mod.blockStmts(&c.hir, ifp.then_branch);
    const n_decl = then_stmts[0];
    const n_init = hir_mod.varDeclOf(&c.hir, n_decl).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.null_t), c.hir.typeOf(n_init));
}

test "driver: typeof narrowing inside if narrows identifier type" {
    var c = try compileSource(T.allocator,
        \\function f(x: any) {
        \\  if (typeof x === "string") {
        \\    let s = x;
        \\  }
        \\}
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // Find the inner `let s = x;` and check x's resolved type
    // is string_t (narrowed from any inside the if-then branch).
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const fn_node = stmts[0];
    const f = hir_mod.fnDeclOf(&c.hir, fn_node);
    const body_stmts = hir_mod.blockStmts(&c.hir, f.body);
    const if_stmt = body_stmts[0];
    const ifp = hir_mod.ifOf(&c.hir, if_stmt);
    const then_stmts = hir_mod.blockStmts(&c.hir, ifp.then_branch);
    const s_decl = then_stmts[0];
    const s_init = hir_mod.varDeclOf(&c.hir, s_decl).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.string_t), c.hir.typeOf(s_init));
}

test "driver: member access on object-typed variable returns property type" {
    var c = try compileSource(T.allocator,
        \\let p: { x: number; y: string } = null;
        \\let nx = p.x;
        \\let sy = p.y;
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const nx_init = hir_mod.varDeclOf(&c.hir, stmts[1]).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.number_t), c.hir.typeOf(nx_init));
    const sy_init = hir_mod.varDeclOf(&c.hir, stmts[2]).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.string_t), c.hir.typeOf(sy_init));
}

test "driver: missing property falls back to any + TS2339 diagnostic" {
    var c = try compileSource(T.allocator,
        \\let p: { x: number } = null;
        \\let z = p.missing;
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const z_init = hir_mod.varDeclOf(&c.hir, stmts[1]).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.any), c.hir.typeOf(z_init));
    var saw_2339 = false;
    for (c.diagnostics.items) |d| {
        if (std.mem.indexOf(u8, d.message, "missing") != null) {
            saw_2339 = true;
            break;
        }
    }
    try T.expect(saw_2339);
    try T.expect(c.has_errors);
}

test "driver: function parameter resolves to its annotation type in body" {
    var c = try compileSource(T.allocator,
        \\function id(x: number): number { let y = x; return y; }
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // Walk to `let y = x` inside the body, check y's init `x` is number_t.
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const fn_node = stmts[0];
    const f = hir_mod.fnDeclOf(&c.hir, fn_node);
    const body_stmts = hir_mod.blockStmts(&c.hir, f.body);
    const y_decl = body_stmts[0];
    const y_init = hir_mod.varDeclOf(&c.hir, y_decl).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.number_t), c.hir.typeOf(y_init));
}

test "driver: nested call inside function body resolves" {
    var c = try compileSource(T.allocator,
        \\function id(x: number): string { return ""; }
        \\function caller(): string { return id(1); }
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    const caller_fn = stmts[1];
    const f = hir_mod.fnDeclOf(&c.hir, caller_fn);
    const body_stmts = hir_mod.blockStmts(&c.hir, f.body);
    const ret = body_stmts[0];
    const ret_p = hir_mod.returnOf(&c.hir, ret);
    // The call `id(1)` returns string.
    try T.expectEqual(@as(u32, ts_checker.Primitive.string_t), c.hir.typeOf(ret_p.value));
}

test "driver: identifier reference resolves via binder symbol table" {
    var c = try compileSource(T.allocator, "let x: number = 1; let y = x;", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const stmts = hir_mod.blockStmts(&c.hir, c.root);
    // First decl: `let x: number = 1` — type number_t
    const x_decl = stmts[0];
    try T.expectEqual(@as(u32, ts_checker.Primitive.number_t), c.hir.typeOf(x_decl));
    // Second decl: `let y = x` — y inherits x's type via the
    // identifier resolution path.
    const y_decl = stmts[1];
    const y_init = hir_mod.varDeclOf(&c.hir, y_decl).init;
    try T.expectEqual(@as(u32, ts_checker.Primitive.number_t), c.hir.typeOf(y_init));
}

test "driver: invalid export modifier preserves recovered throw diagnostic" {
    var c = try compileSource(T.allocator,
        \\throw;
        \\
        \\export throw null;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var expression_expected: u32 = 0;
    var statement_expected: u32 = 0;
    for (c.diagnostics.items) |d| {
        if (d.code == 1109) expression_expected += 1;
        if (d.code == 1128) statement_expected += 1;
    }
    try T.expectEqual(@as(u32, 1), expression_expected);
    try T.expectEqual(@as(u32, 1), statement_expected);
}

test "driver: type-check reports diagnostic on mismatched assignment" {
    var c = try compileSource(T.allocator, "let x: number = \"hi\";", .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(c.has_errors);
    var found = false;
    for (c.diagnostics.items) |d| {
        if (std.mem.indexOf(u8, d.message, "not assignable") != null) {
            found = true;
            break;
        }
    }
    try T.expect(found);
}

test "driver: union signature mismatches retain argument and arity diagnostics" {
    var c = try compileSource(T.allocator,
        \\declare let f: ((a: string, ...b: number[]) => string) | ((a: string) => number);
        \\f("ok", "bad");
        \\f();
        \\declare let C: { new (a: string, ...b: number[]): string } | { new (a: string): number };
        \\new C("ok", "bad");
        \\new C();
    , .{ .strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var argument_mismatches: usize = 0;
    var arity_mismatches: usize = 0;
    var overload_mismatches: usize = 0;
    for (c.diagnostics.items) |diagnostic| {
        switch (diagnostic.code) {
            2345 => argument_mismatches += 1,
            2555 => arity_mismatches += 1,
            2769 => overload_mismatches += 1,
            else => {},
        }
    }
    try T.expectEqual(@as(usize, 2), argument_mismatches);
    try T.expectEqual(@as(usize, 2), arity_mismatches);
    try T.expectEqual(@as(usize, 0), overload_mismatches);
}

test "driver: recovered mixed mapped type emits only TS7061" {
    var c = try compileSource(T.allocator,
        \\type PlaceType = "openSky" | "roofed" | "garage";
        \\type Before = {
        \\  model: "hour" | "day";
        \\  [placeType in PlaceType]: void;
        \\};
    , .{ .strict = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    try T.expectEqual(@as(usize, 1), c.diagnostics.items.len);
    try T.expectEqual(@as(u32, 7061), c.diagnostics.items[0].code);
}

test "driver: tsx self-closing emits createElement" {
    var c = try compileSource(T.allocator, "let v = <Foo bar=\"baz\" />;", .{ .is_tsx = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(std.mem.indexOf(u8, c.js, "React.createElement(Foo") != null);
    try T.expect(std.mem.indexOf(u8, c.js, "bar: \"baz\"") != null);
}

test "driver: tsx lowercase tag emits string" {
    var c = try compileSource(T.allocator, "let v = <div className=\"x\" />;", .{ .is_tsx = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(std.mem.indexOf(u8, c.js, "React.createElement(\"div\"") != null);
}

test "driver: tsx fragment" {
    var c = try compileSource(T.allocator, "let v = <>{a}{b}</>;", .{ .is_tsx = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(std.mem.indexOf(u8, c.js, "React.Fragment") != null);
}

test "driver: tsx JSX without jsx option reports TS17004" {
    var c = try compileSource(T.allocator, "let v = <div />;", .{ .is_tsx = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == ts_checker.check.TsCodes.jsx_without_jsx_flag and
            std.mem.eql(u8, d.message, "Cannot use JSX unless the '--jsx' flag is provided."))
        {
            found = true;
        }
    }
    try T.expect(found);
}

test "driver: tsconfig jsx option suppresses TS17004" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "jsx": "react" } }
        ,
    );
    var opts = optionsFromConfig(&cfg);
    opts.no_emit = true;
    var c = try compileSource(T.allocator, "declare var React: any; let v = <div />;", opts);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    for (c.diagnostics.items) |d| {
        try T.expect(d.code != ts_checker.check.TsCodes.jsx_without_jsx_flag);
    }
}

test "driver: React lib reference satisfies classic JSX React scope" {
    var c = try compileSource(T.allocator,
        \\// @jsx: react
        \\/// <reference path="/.lib/react18/react18.d.ts" />
        \\/// <reference path="/.lib/react18/global.d.ts" />
        \\const a = <main />;
    , .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2874);
    }
}

test "driver: reactNamespace satisfies classic JSX scope" {
    var c = try compileSource(T.allocator,
        \\// @jsx: react
        \\// @reactNamespace: Element
        \\import Element = require("react");
        \\export const FooComponent = <div></div>;
    , .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2874);
    }
}

test "driver: resolved reactNamespace survives stripped runner directives" {
    var c = try compileSource(T.allocator,
        \\import Element = require("react");
        \\export const FooComponent = <div></div>;
    , .{
        .is_tsx = true,
        .jsx_option_present = true,
        .react_namespace = "Element",
        .no_emit = true,
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2874);
    }
}

test "driver: missing reactNamespace classic JSX scope reports TS2874" {
    var c = try compileSource(T.allocator,
        \\// @jsx: react
        \\// @reactNamespace: Element
        \\export const FooComponent = <div></div>;
    , .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2874 and
            std.mem.eql(u8, d.message, "This JSX tag requires 'Element' to be in scope, but it could not be found."))
        {
            found = true;
        }
    }
    try T.expect(found);
}

test "driver: classic JSX fragment missing factory scope reports TS2879" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "jsx": "react" } }
        ,
    );
    var opts = optionsFromConfig(&cfg);
    opts.no_emit = true;
    var c = try compileSource(T.allocator,
        \\let v = <></>;
    , opts);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2879 and
            std.mem.eql(u8, d.message, "Using JSX fragments requires fragment factory 'React' to be in scope, but it could not be found."))
        {
            found = true;
        }
    }
    try T.expect(found);
}

test "driver: automatic-runtime JSX fragment does not require factory scope (no TS2879)" {
    // `@jsx: react-jsx` auto-imports the fragment from the JSX runtime, so a
    // bare `<></>` must NOT trigger TS2879 (the fragment factory in-scope
    // requirement is classic-only). Mirrors conformance
    // `intraExpressionInferencesJsx`.
    inline for (.{ "react-jsx", "react-jsxdev" }) |mode| {
        var c = try compileSource(
            T.allocator,
            "// @jsx: " ++ mode ++ "\nlet v = <></>;",
            .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true },
        );
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        for (c.diagnostics.items) |d| {
            try T.expect(d.code != 2879);
        }
    }
}

test "driver: classic JSX fragment via @jsx directive still reports TS2879" {
    var c = try compileSource(
        T.allocator,
        "// @jsx: react\nlet v = <></>;",
        .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true },
    );
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2879) found = true;
    }
    try T.expect(found);
}

test "driver: classic JSX fragment factory scope can be declared" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "jsx": "react" } }
        ,
    );
    var opts = optionsFromConfig(&cfg);
    opts.no_emit = true;
    var c = try compileSource(T.allocator,
        \\declare var React: any;
        \\let v = <></>;
    , opts);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2879);
    }
}

test "driver: React lib reference satisfies classic JSX fragment factory scope" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "jsx": "react" } }
        ,
    );
    var opts = optionsFromConfig(&cfg);
    opts.no_emit = true;
    var c = try compileSource(T.allocator,
        \\/// <reference path="/.lib/react16.d.ts" />
        \\let v = <></>;
    , opts);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2879);
    }
}

test "driver: React lib synthetic intrinsic props accept className and key" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "jsx": "react" } }
        ,
    );
    var opts = optionsFromConfig(&cfg);
    opts.no_emit = true;
    var c = try compileSource(T.allocator,
        \\/// <reference path="/.lib/react16.d.ts" />
        \\const v = <div className="" key="">ok</div>;
    , opts);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    for (c.diagnostics.items) |d| {
        try T.expect(d.code != ts_checker.check.TsCodes.type_not_assignable);
    }
}

test "driver: automatic JSX fragment does not require classic fragment factory scope" {
    var c = try compileSource(T.allocator,
        \\// @jsx: react-jsx
        \\let v = <></>;
    , .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2879);
    }
}

test "driver: React lib reference satisfies automatic JSX runtime" {
    var c = try compileSource(T.allocator,
        \\// @jsx: react-jsx
        \\/// <reference path="/.lib/react16.d.ts" />
        \\const v = <div>ok</div>;
    , .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |diagnostic| {
        try T.expect(diagnostic.code != 2875);
    }
}

test "driver: declaration importer path permits export as namespace" {
    var c = try compileSource(T.allocator,
        \\export = React;
        \\export as namespace React;
        \\declare namespace React {}
    , .{ .importer_path = "node_modules/@types/react/index.d.ts", .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 1315);
    }
}

test "driver: classic JSX without React scope still reports TS2874" {
    var c = try compileSource(T.allocator,
        \\// @jsx: react
        \\const a = <main />;
    , .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2874) found = true;
    }
    try T.expect(found);
}

test "driver: tsx jsx text entities do not surface lex diagnostics" {
    var c = try compileSource(T.allocator,
        \\declare namespace JSX { interface Element {} interface IntrinsicElements { [name: string]: any; } }
        \\declare var React: any;
        \\let v = <div>&#123;&notAnEntity;\n</div>;
    , .{ .is_tsx = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.phase != .lex);
    }
}

test "driver: TSX child text does not retain numeric identifier diagnostics" {
    var c = try compileSource(T.allocator,
        \\declare namespace JSX { interface Element {} interface IntrinsicElements { div: any; } }
        \\const value = <div>7x invalid-js-identifier</div>;
    , .{ .is_tsx = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 1351);
    }
}

test "driver: TSX parse errors suppress const grammar diagnostics" {
    var c = try compileSource(T.allocator,
        \\declare const React: any;
        \\declare namespace JSX { interface IntrinsicElements { [name: string]: any; } }
        \\const X: any
        \\const a: any
        \\<X a={...a} />
    , .{ .is_tsx = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var count_1109: usize = 0;
    var count_1003: usize = 0;
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 1155);
        if (d.code == 1109) count_1109 += 1;
        if (d.code == 1003) count_1003 += 1;
    }
    try T.expectEqual(@as(usize, 1), count_1109);
    try T.expectEqual(@as(usize, 1), count_1003);
}

test "driver: tsx multiline string attribute parses before JSX intrinsic diagnostics" {
    var c = try compileSource(T.allocator,
        \\declare var React: any;
        \\const a = <input value="
        \\foo: 23
        \\"></input>;
    , .{
        .is_tsx = true,
        .jsx_option_present = true,
        .no_emit = true,
        .strict_flags = .{ .no_implicit_any = true },
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_jsx_intrinsic = false;
    for (c.diagnostics.items) |d| {
        try T.expect(d.phase != .lex);
        try T.expect(d.code != 1002);
        if (d.code == ts_checker.check.TsCodes.jsx_element_implicit_any_no_intrinsic) {
            saw_jsx_intrinsic = true;
        }
    }
    try T.expect(saw_jsx_intrinsic);
}

test "driver: automatic jsx import source reports missing runtime module" {
    const source =
        \\// @jsx: react-jsx,react-jsxdev
        \\// @jsxImportSource: preact
        \\/// <reference path="/.lib/react16.d.ts" />
        \\let v = <div />;
    ;
    var c = try compileSource(T.allocator, source, .{ .is_tsx = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2875) {
            found = true;
            try T.expect(std.mem.indexOf(u8, d.message, "preact/jsx-runtime") != null);
            try T.expectEqual(@as(u32, @intCast(std.mem.indexOf(u8, source, "<div") orelse unreachable)), d.pos);
        }
    }
    try T.expect(found);
}

test "driver: automatic jsx runtime defaults to react" {
    var c = try compileSource(T.allocator,
        \\let v = <div />;
    , .{ .is_tsx = true, .jsx_option_present = true, .emit = .{ .jsx_runtime = .automatic } });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2875) {
            found = true;
            try T.expect(std.mem.indexOf(u8, d.message, "react/jsx-runtime") != null);
        }
    }
    try T.expect(found);
}

test "driver: jsx pragma with fragment requires jsxFrag pragma" {
    var c = try compileSource(T.allocator,
        \\/** @jsx dom */
        \\import { dom } from "./renderer";
        \\let v = <></>;
    , .{ .is_tsx = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 17017) found = true;
    }
    try T.expect(found);
}

test "driver: jsx compiler option matrix does not require an inline jsxFrag pragma" {
    var c = try compileSource(T.allocator,
        \\// @jsx: preserve, react
        \\let v = <></>;
    , .{ .is_tsx = true, .jsx_option_present = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |diagnostic| {
        try T.expect(diagnostic.code != 17017);
    }
}

test "driver: jsxFactory compiler option with fragment reports TS17016" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "jsx": "react", "jsxFactory": "h" } }
        ,
    );
    var opts = optionsFromConfig(&cfg);
    opts.no_emit = true;
    var c = try compileSource(T.allocator,
        \\declare var h: any;
        \\let v = <></>;
    , opts);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 17016 and
            std.mem.eql(u8, d.message, "The 'jsxFragmentFactory' compiler option must be provided to use JSX fragments with the 'jsxFactory' compiler option."))
        {
            found = true;
        }
    }
    try T.expect(found);
}

test "driver: jsxFrag pragma suppresses TS17016 for jsxFactory compiler option" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "jsx": "react", "jsxFactory": "h" } }
        ,
    );
    var opts = optionsFromConfig(&cfg);
    opts.no_emit = true;
    var c = try compileSource(T.allocator,
        \\/** @jsxFrag Fragment */
        \\declare var h: any;
        \\declare var Fragment: any;
        \\let v = <></>;
    , opts);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 17016);
    }
}

test "driver: invalid jsxFragmentFactory pragma reports TS18035" {
    var c = try compileSource(T.allocator,
        \\//@jsx: react
        \\//@jsxFactory: h
        \\//@jsxFragmentFactory: 234
        \\declare var h: any;
        \\let v = <></>;
    , .{ .is_tsx = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 18035 and d.is_global and
            std.mem.eql(u8, d.message, "Invalid value for 'jsxFragmentFactory'. '234' is not a valid identifier or qualified-name."))
        {
            found = true;
        }
    }
    try T.expect(found);
}

test "driver: invalid jsxFactory pragma with whitespace reports TS5067" {
    var c = try compileSource(T.allocator,
        \\//@jsx: react
        \\//@jsxFactory: id1 id2
        \\let v = <div />;
    , .{ .is_tsx = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 5067 and d.is_global and
            std.mem.eql(u8, d.message, "Invalid value for 'jsxFactory'. 'id1 id2' is not a valid identifier or qualified-name."))
        {
            found = true;
        }
    }
    try T.expect(found);
}

test "driver: invalid jsxFragmentFactory from tsconfig reports TS18035" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "jsx": "react", "jsxFactory": "h", "jsxFragmentFactory": "234" } }
        ,
    );
    var opts = optionsFromConfig(&cfg);
    opts.no_emit = true;
    var c = try compileSource(T.allocator, "declare var h: any; let v = <></>;", opts);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 18035 and d.is_global) found = true;
    }
    try T.expect(found);
}

test "driver: optionsFromConfig enables tsx for jsx=react-jsx" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "jsx": "react-jsx" } }
        ,
    );
    const opts = optionsFromConfig(&cfg);
    try T.expect(opts.is_tsx);
    try T.expect(opts.jsx_option_present);
}

test "driver: optionsFromConfig wires useDefineForClassFields=false" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "useDefineForClassFields": false } }
        ,
    );
    const opts = optionsFromConfig(&cfg);
    try T.expect(!opts.emit.use_define_for_class_fields);
}

test "driver: optionsFromConfig wires experimentalDecorators=false → Stage 3" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "experimentalDecorators": false } }
        ,
    );
    const opts = optionsFromConfig(&cfg);
    try T.expect(!opts.emit.experimental_decorators);

    // End-to-end: the emitter should pick the Stage 3 path.
    var c = try compileSource(T.allocator, "@logged class Foo {}", opts);
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    // Stage 3 emit wraps decorators in a `__esDecorate` / context
    // helper rather than the legacy `__decorate([logged], Foo)` call.
    try T.expect(std.mem.indexOf(u8, c.js, "__esDecorate(") != null);
    try T.expect(std.mem.indexOf(u8, c.js, "= __decorate(") == null);
}

test "driver: optionsFromConfig with no jsx leaves is_tsx false" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "target": "es2022" } }
        ,
    );
    const opts = optionsFromConfig(&cfg);
    try T.expect(!opts.is_tsx);
}

test "driver: optionsFromConfig checkJs implies allowJs and honors noEmit" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "checkJs": true, "noEmit": true, "maxNodeModuleJsDepth": 2 } }
        ,
    );
    const opts = optionsFromConfig(&cfg);
    try T.expect(opts.allow_js);
    try T.expect(opts.check_js);
    try T.expect(opts.no_emit);
    try T.expectEqual(@as(f64, 2), opts.max_node_module_js_depth);

    var c = try compileSource(
        T.allocator,
        \\/** @type {number} */
        \\const value = "wrong";
    ,
        blk: {
            var checked_js_opts = opts;
            checked_js_opts.importer_path = "/src/checked.js";
            break :blk checked_js_opts;
        },
    );
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var found = false;
    for (c.diagnostics.items) |diagnostic| {
        if (diagnostic.code == ts_checker.check.TsCodes.type_not_assignable) found = true;
    }
    try T.expect(found);
}

test "driver: optionsFromConfig keeps skipDefaultLibCheck distinct" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "skipLibCheck": false, "skipDefaultLibCheck": true } }
        ,
    );
    const opts = optionsFromConfig(&cfg);
    try T.expect(!opts.skip_lib_check);
    try T.expect(opts.skip_default_lib_check);
}

test "driver: optionsFromConfig carries Home-only options" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(),
        \\{ "home": { "sound": true, "listUnmodeledAny": false } }
    );

    const opts = optionsFromConfig(&cfg);
    try T.expectEqual(@as(?bool, true), opts.home_options.sound);
    try T.expectEqual(@as(?bool, false), opts.home_options.list_unmodeled_any);
}

test "driver: Home sound diagnostics keep HM code and error status" {
    const source = "const value: any = 1;";

    var parity = try compileSource(T.allocator, source, .{});
    defer {
        parity.deinit();
        T.allocator.destroy(parity);
    }
    try T.expect(!parity.has_errors);
    for (parity.diagnostics.items) |diagnostic| {
        try T.expect(diagnostic.code_prefix != .HM);
    }

    var sound = try compileSource(T.allocator, source, .{
        .home_options = .{ .sound = true },
    });
    defer {
        sound.deinit();
        T.allocator.destroy(sound);
    }
    try T.expect(sound.has_errors);

    var found = false;
    for (sound.diagnostics.items) |diagnostic| {
        if (diagnostic.code_prefix != .HM or diagnostic.code != 9001) continue;
        found = true;
        try T.expectEqual(Diagnostic.Category.error_, diagnostic.category);
        try T.expectEqualStrings("Explicit 'any' is not permitted in Home sound mode.", diagnostic.message);
    }
    try T.expect(found);
}

test "driver: rejected conditional assignment preserves impossible typeof narrowing" {
    const source =
        \\class Narrow { narrowed!: boolean }
        \\declare var a: object;
        \\if (a instanceof Narrow) {
        \\  a = 123;
        \\}
        \\if (typeof a === 'number') {
        \\  a.toFixed();
        \\}
    ;
    var c = try compileSource(T.allocator, source, .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_assignment = false;
    var saw_never_member = false;
    for (c.diagnostics.items) |diagnostic| {
        if (diagnostic.code == ts_checker.check.TsCodes.type_not_assignable) saw_assignment = true;
        if (diagnostic.code == ts_checker.check.TsCodes.property_does_not_exist and
            std.mem.eql(u8, diagnostic.message, "Property 'toFixed' does not exist on type 'never'."))
        {
            saw_never_member = true;
        }
    }
    try T.expect(saw_assignment);
    try T.expect(saw_never_member);
}

test "driver: generic this predicate removes undefined from overlapping property" {
    const source =
        \\interface DatafulFoo<T> { data: T; }
        \\class Foo<T extends string> {
        \\  data: T | undefined;
        \\  bar() {
        \\    if (this.hasData()) this.data.toLocaleLowerCase();
        \\  }
        \\  hasData(): this is DatafulFoo<T> { return true; }
        \\}
    ;
    var c = try compileSource(T.allocator, source, .{
        .no_emit = true,
        .strict_flags = .{ .strict_null_checks = true },
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    for (c.diagnostics.items) |diagnostic| {
        try T.expect(diagnostic.code != ts_checker.check.TsCodes.object_possibly_undefined_18048);
    }
}

test "driver: noEmit suppresses downlevel private-name WeakMap collisions" {
    var c = try compileSource(
        T.allocator,
        "let WeakMap;\nclass C { #x = 1; }\n",
        .{ .no_emit = true, .syntax_target_es2015 = true, .emit = .{ .es_target = .es2015 } },
    );
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != ts_checker.check.TsCodes.weakmap_weakset_private_identifier_downlevel_collision);
    }
}

test "driver: scanner-error compilation deinitializes cleanly" {
    var c = try compileSource(T.allocator, "1\\u005F01234", .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(c.has_errors);
    try T.expect(c.diagnostics.items.len > 0);
}

test "driver: unterminated string literal is normalized to TS1002" {
    // Scanner emits lowercase "unterminated string literal"; tsc reports
    // it as TS1002 with sentence-case wording. Verify the normalizer
    // bridges both shapes so exact-baseline fixtures like
    // `scannerStringLiterals` match the upstream `.errors.txt`.
    var c = try compileSource(T.allocator, "var s = \"oops\nvar t = 1;\n", .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_ts1002 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1002 and std.mem.eql(u8, d.message, "Unterminated string literal.")) {
            saw_ts1002 = true;
        }
        // Should NOT see the raw lowercase scanner message.
        try T.expect(!std.mem.eql(u8, d.message, "unterminated string literal"));
    }
    try T.expect(saw_ts1002);
}

test "driver: invalid bigint suffix diagnostics normalize to TS1352 and TS1353" {
    var c = try compileSource(
        T.allocator,
        "const scientific = 1e2n;\nconst decimal = 4.1n;\nconst leadingDecimal = .1n;\nconst ok = 1n;\n",
        .{ .no_emit = true, .syntax_target_es2015 = true, .emit = .{ .es_target = .es2020 } },
    );
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var saw_1352 = false;
    var count_1353: usize = 0;
    for (c.diagnostics.items) |d| {
        if (d.code == 1352 and std.mem.eql(u8, d.message, "A bigint literal cannot use exponential notation.")) {
            saw_1352 = true;
        }
        if (d.code == 1353 and std.mem.eql(u8, d.message, "A bigint literal must be an integer.")) {
            count_1353 += 1;
        }
        try T.expect(d.code != 1351);
    }
    try T.expect(saw_1352);
    try T.expectEqual(@as(usize, 2), count_1353);
}

test "driver: unterminated block comment still checks preceding expression" {
    var c = try compileSource(T.allocator, "a.public /*", .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var saw_name = false;
    var saw_comment = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2304 and std.mem.indexOf(u8, d.message, "Cannot find name 'a'.") != null) saw_name = true;
        if (d.code == 1010 and std.mem.eql(u8, d.message, "'*/' expected.")) saw_comment = true;
    }
    try T.expect(saw_name);
    try T.expect(saw_comment);
}

test "driver: missing triple-slash path reference reports TS6053" {
    var c = try compileSource(T.allocator, "///<reference path='definitely-missing.ts' />\nlet x = 1;", .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 6053) {
            found = true;
            try T.expectEqual(@as(u32, 20), d.pos);
        }
    }
    try T.expect(found);
}

test "driver: extensionless missing triple-slash path reference reports TS6231" {
    var c = try compileSource(T.allocator, "///<reference path='definitely-missing' />\nlet x = 1;", .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 6053);
        if (d.code == 6231) {
            found = true;
            try T.expectEqual(@as(u32, 20), d.pos);
            try T.expectEqualStrings(
                "Could not resolve the path 'definitely-missing' with the extensions: '.ts', '.tsx', '.d.ts', '.cts', '.d.cts', '.mts', '.d.mts'.",
                d.message,
            );
        }
    }
    try T.expect(found);
}

test "driver: invalid triple-slash reference syntax reports TS1084" {
    var c = try compileSource(T.allocator,
        \\/// <reference path="missingquote.ts />
        \\class C {}
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 6053);
        if (d.code == 1084) {
            found = true;
            try T.expectEqual(@as(u32, 0), d.pos);
            try T.expectEqualStrings("Invalid 'reference' directive syntax.", d.message);
        }
    }
    try T.expect(found);
}

test "driver: valid triple-slash reference directives do not report TS1084" {
    var c = try compileSource(T.allocator,
        \\/// <reference types="node" />
        \\/// <reference lib='es2015'/>
        \\/// <reference path="/.lib/react16.d.ts" />
        \\let x = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 1084);
    }
}

test "driver: missing triple-slash types reference reports TS2688" {
    const source = "/// <reference types=\"definitely-missing\" />\nlet x = 1;";
    var c = try compileSource(T.allocator, source, .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    const expected_pos: u32 = @intCast(std.mem.indexOf(u8, source, "definitely-missing") orelse return error.MissingFixtureText);
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 2688) {
            found = true;
            try T.expectEqual(expected_pos, d.pos);
            try T.expectEqualStrings("Cannot find type definition file for 'definitely-missing'.", d.message);
        }
    }
    try T.expect(found);
}

test "driver: missing compiler type library under custom typeRoots reports global TS2688" {
    const source =
        \\// @typeRoots: t
        \\let x = 1;
    ;
    const configured = [_][]const u8{"n"};
    var c = try compileSource(T.allocator, source, .{
        .no_emit = true,
        .compiler_type_reference_names = &configured,
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code != 2688) continue;
        try T.expect(d.is_global);
        try T.expectEqualStrings("Cannot find type definition file for 'n'.", d.message);
        found = true;
    }
    try T.expect(found);
}

test "driver: wildcard compiler types do not report a literal missing package" {
    const configured = [_][]const u8{"*"};
    var c = try compileSource(T.allocator, "let x = 1;", .{
        .no_emit = true,
        .compiler_type_reference_names = &configured,
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2688);
    }
}

test "driver: triple-slash type diagnostics honor suppression" {
    const sources = [_]struct {
        source: []const u8,
        options: CompileOptions,
    }{
        .{
            .source = "// @ts-ignore\n/// <reference types=\"definitely-missing\" />\nexport {};",
            .options = .{ .no_emit = true, .is_declaration_file = true },
        },
        .{
            .source = "/// <reference types=\"definitely-missing\" />\nexport {};",
            .options = .{ .no_emit = true, .is_declaration_file = true, .skip_lib_check = true },
        },
    };
    for (sources) |fixture| {
        var c = try compileSource(T.allocator, fixture.source, fixture.options);
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        for (c.diagnostics.items) |diagnostic| try T.expect(diagnostic.code != 2688);
    }
}

test "driver: skipLibCheck retains inherited interface shapes and application validation" {
    const source =
        \\interface Parent { value: string }
        \\interface Box extends Parent { own: number }
        \\interface Invalid extends string { stillTyped: string }
    ;
    var declaration = try compileSource(T.allocator, source, .{ .no_emit = true, .is_declaration_file = true, .skip_lib_check = true });
    defer {
        declaration.deinit();
        T.allocator.destroy(declaration);
    }
    const box = declaration.checked_types.type_names.get(declaration.interner.lookup("Box").?).?;
    try T.expectEqual(ts_checker.types.Primitive.string_t, declaration.type_interner.objectMember(box, declaration.interner.lookup("value").?).?);
    try T.expectEqual(ts_checker.types.Primitive.number_t, declaration.type_interner.objectMember(box, declaration.interner.lookup("own").?).?);
    for (declaration.diagnostics.items) |diagnostic| try T.expect(diagnostic.code != 2840);
    var application = try compileSource(T.allocator, source, .{ .no_emit = true, .skip_lib_check = true });
    defer {
        application.deinit();
        T.allocator.destroy(application);
    }
    var found = false;
    for (application.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 2840) found = true;
    }
    try T.expect(found);
}

test "driver: skipLibCheck suppresses ambient generator grammar without suppressing parse errors" {
    const source = "export declare function *stream(): number;";
    var checked = try compileSource(T.allocator, source, .{ .no_emit = true, .is_declaration_file = true });
    defer {
        checked.deinit();
        T.allocator.destroy(checked);
    }
    var found = false;
    for (checked.diagnostics.items) |diagnostic| if (diagnostic.code == 1221) {
        found = true;
    };
    try T.expect(found);
    var skipped = try compileSource(T.allocator, source, .{ .no_emit = true, .is_declaration_file = true, .skip_lib_check = true });
    defer {
        skipped.deinit();
        T.allocator.destroy(skipped);
    }
    try T.expectEqual(@as(usize, 0), skipped.diagnostics.items.len);
    try T.expect(skipped.checked_types_ready);
    var broken = try compileSource(T.allocator, "export interface Broken { value: number", .{ .no_emit = true, .is_declaration_file = true, .skip_lib_check = true });
    defer {
        broken.deinit();
        T.allocator.destroy(broken);
    }
    var syntax_found = false;
    for (broken.diagnostics.items) |diagnostic| if (diagnostic.code == 1005) {
        syntax_found = true;
    };
    try T.expect(syntax_found);
}

test "driver: skipLibCheck suppresses declaration semantics but retains syntax diagnostics" {
    const declaration_source =
        \\interface Box { value: string }
        \\declare const broken: MissingType;
    ;
    var checked = try compileSource(T.allocator, declaration_source, .{
        .no_emit = true,
        .is_declaration_file = true,
    });
    defer {
        checked.deinit();
        T.allocator.destroy(checked);
    }
    var saw_missing_type = false;
    for (checked.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 2304) saw_missing_type = true;
    }
    try T.expect(saw_missing_type);

    var skipped = try compileSource(T.allocator, declaration_source, .{
        .no_emit = true,
        .is_declaration_file = true,
        .skip_lib_check = true,
    });
    defer {
        skipped.deinit();
        T.allocator.destroy(skipped);
    }
    for (skipped.diagnostics.items) |diagnostic| try T.expect(diagnostic.code != 2304);
    try T.expect(skipped.checked_types_ready);
    const box_name = skipped.interner.lookup("Box") orelse return error.TestExpectedEqual;
    try T.expect(skipped.checked_types.type_names.contains(box_name));

    var malformed = try compileSource(T.allocator, "declare const broken = ;", .{
        .no_emit = true,
        .is_declaration_file = true,
        .skip_lib_check = true,
    });
    defer {
        malformed.deinit();
        T.allocator.destroy(malformed);
    }
    var saw_syntax_diagnostic = false;
    for (malformed.diagnostics.items) |diagnostic| {
        if (diagnostic.phase == .lex or diagnostic.phase == .parse) saw_syntax_diagnostic = true;
    }
    try T.expect(saw_syntax_diagnostic);
}

test "driver: virtual triple-slash types reference resolves through node_modules @types" {
    var c = try compileSource(T.allocator,
        \\// @filename: /node_modules/@types/node/index.d.ts
        \\declare const process: unknown;
        \\// @filename: /app.ts
        \\/// <reference types="node" />
        \\process;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2688);
    }
}

test "driver: virtual triple-slash types reference respects custom typeRoots" {
    var c = try compileSource(T.allocator,
        \\// @typeRoots: /a/types,/a/node_modules/@types
        \\// @filename: /a/types/@scoped/typescache/index.d.ts
        \\declare const typesCache: unknown;
        \\// @filename: /a/node_modules/@types/mangled__attypescache/index.d.ts
        \\declare const atTypesCache: unknown;
        \\// @filename: /a.ts
        \\/// <reference types="@scoped/typescache" />
        \\/// <reference types="@mangled/attypescache" />
        \\typesCache;
        \\atTypesCache;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2688);
    }
}

test "driver: triple-slash reference invalid resolution-mode reports TS1453" {
    var c = try compileSource(T.allocator,
        \\/// <reference types="node" resolution-mode="esm" />
        \\let x = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1453) {
            found = true;
            try T.expectEqualStrings("`resolution-mode` should be either `require` or `import`.", d.message);
        }
    }
    try T.expect(found);
}

test "driver: triple-slash reference valid resolution-mode stays clean" {
    var c = try compileSource(T.allocator,
        \\/// <reference types="node" resolution-mode="import" />
        \\/// <reference types="node" resolution-mode='require' />
        \\let x = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 1453);
    }
}

test "driver: triple-slash reference to the containing file reports TS1006" {
    // Mirrors upstream `processReferencedFiles`: a `<reference path>`
    // whose resolved name equals the containing file's own name is a
    // self-reference. Here the directive sits inside the `a.ts`
    // virtual section and points back at `a.ts`.
    var c = try compileSource(T.allocator,
        \\// @filename: a.ts
        \\/// <reference path="a.ts" />
        \\let x = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1006) {
            found = true;
            try T.expectEqualStrings("A file cannot have a reference to itself.", d.message);
        }
        // A self-reference is satisfied by the file's own existence, so
        // it must not also surface a missing-file TS6053.
        try T.expect(d.code != 6053);
    }
    try T.expect(found);
}

test "driver: self-reference via importer_path reports TS1006" {
    // Single-section source whose own path is supplied via
    // `importer_path`. A directive pointing back at that basename is a
    // self-reference even without a `@filename:` section.
    var c = try compileSource(T.allocator,
        \\/// <reference path="./self.ts" />
        \\let x = 1;
    , .{ .no_emit = true, .importer_path = "/project/self.ts" });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 1006) found = true;
    }
    try T.expect(found);
}

test "driver: reference to a different file does not report TS1006" {
    var c = try compileSource(T.allocator,
        \\// @filename: a.ts
        \\/// <reference path="b.ts" />
        \\let x = 1;
        \\// @filename: b.ts
        \\declare const y: number;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 1006);
    }
}

test "driver: classic for initializer binding pattern is visible in condition update and body" {
    var c = try compileSource(T.allocator,
        \\for (let [x = 'a' in {}] = []; !x; x = !x) console.log(x)
        \\for (let {y = 'a' in {}} = {}; !y; y = !y) console.log(y)
    , .{ .no_emit = true, .syntax_target_es2015 = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 2304);
    }
}

test "driver: harness lib triple-slash path reference is provided externally" {
    var c = try compileSource(T.allocator, "/// <reference path=\"/.lib/react16.d.ts\" />\nlet x = 1;", .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 6053);
    }
}

test "driver: virtual triple-slash path reference is satisfied by filename section" {
    var c = try compileSource(T.allocator,
        \\// @filename: main.ts
        \\/// <reference path="./commonjs.d.ts" />
        \\let x = 1;
        \\// @filename: commonjs.d.ts
        \\declare const y: number;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 6053);
    }
}

test "driver: declaration file allows exported const without initializer" {
    var c = try compileSource(T.allocator, "export const blogPost: Element;", .{
        .no_emit = true,
        .is_declaration_file = true,
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 1155);
    }
}

test "driver: classes with constructors and methods" {
    var c = try compileSource(T.allocator,
        \\class Counter {
        \\  count: number = 0;
        \\  inc(): number { this.count = this.count + 1; return this.count; }
        \\}
    , .{});
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expect(std.mem.indexOf(u8, c.js, "class Counter") != null);
    try T.expect(std.mem.indexOf(u8, c.js, "inc(") != null);
}

test "driver: typeof Array<typeof x> nested typeof in type arguments — no bogus TS2304" {
    var c = try compileSource(T.allocator,
        \\var x = 1;
        \\var xs4: typeof Array<typeof x>;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        if (d.code == 2304) return error.UnexpectedTS2304;
    }
}

test "driver: recursive generic call with explicit type args — no bogus TS2347 from generic_fns lookup" {
    var c = try compileSource(T.allocator,
        \\function foo<T, U>(x: T, y: U) {
        \\    foo<U, U>(y, y);
        \\    return new C<U,T>();
        \\}
        \\class C<T, U> {
        \\    x: T;
        \\}
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        if (d.code == 2347) return error.UnexpectedTS2347;
    }
}

test "driver: emitDecoratorMetadata requires experimentalDecorators" {
    var invalid = try compileSource(T.allocator,
        \\// @emitDecoratorMetadata: true
        \\class C {}
    , .{ .no_emit = true });
    defer {
        invalid.deinit();
        T.allocator.destroy(invalid);
    }
    var found_5052 = false;
    for (invalid.diagnostics.items) |d| {
        if (d.code == 5052 and d.is_global and
            std.mem.eql(u8, d.message, "Option 'emitDecoratorMetadata' cannot be specified without specifying option 'experimentalDecorators'."))
        {
            found_5052 = true;
        }
    }
    try T.expect(found_5052);

    var valid = try compileSource(T.allocator,
        \\// @emitDecoratorMetadata: true
        \\// @experimentalDecorators: true
        \\class C {}
    , .{ .no_emit = true });
    defer {
        valid.deinit();
        T.allocator.destroy(valid);
    }
    for (valid.diagnostics.items) |d| try T.expect(d.code != 5052);
}

test "driver: @outFile directive emits TS5101 option-deprecation diagnostic" {
    // Mirrors upstream's behavior: every fixture with `// @outFile:`
    // gets a TS5101 deprecation diagnostic from the option-validation
    // layer. The conformance harness uses this to drop the
    // `hasHarnessModeledExpectedError` shim that was previously
    // pattern-matching the directive directly.
    var c = try compileSource(T.allocator,
        \\// @outFile: bundle.js
        \\const x = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found_5101 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 5101 and
            std.mem.indexOf(u8, d.message, "Option 'outFile'") != null and
            std.mem.indexOf(u8, d.message, "deprecated") != null and
            d.is_global)
        {
            found_5101 = true;
        }
    }
    try T.expect(found_5101);
    try T.expect(c.has_errors);
}

test "driver: @outFile absence does not emit TS5101" {
    var c = try compileSource(T.allocator, "const x = 1;", .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 5101);
    }
}

test "driver: ignoreDeprecations 6.0 suppresses TypeScript 6 option deprecations" {
    var suppressed = try compileSource(T.allocator,
        \\// @ignoreDeprecations: 6.0
        \\// @outFile: bundle.js
        \\// @module: amd
        \\// @verbatimModuleSyntax: true
        \\export const x = 1;
    , .{ .no_emit = true, .report_deprecated_target_es5 = true });
    defer {
        suppressed.deinit();
        T.allocator.destroy(suppressed);
    }
    var found_verbatim_compat = false;
    for (suppressed.diagnostics.items) |d| {
        try T.expect(d.code != 5101);
        if (d.code == 5107) try T.expect(std.mem.indexOf(u8, d.message, "deprecated") == null);
        if (d.code == 5105) found_verbatim_compat = true;
    }
    try T.expect(found_verbatim_compat);

    var older_boundary = try compileSource(T.allocator,
        \\// @ignoreDeprecations: 5.0
        \\const x = 1;
    , .{ .no_emit = true, .report_deprecated_target_es5 = true });
    defer {
        older_boundary.deinit();
        T.allocator.destroy(older_boundary);
    }
    var found_target_deprecation = false;
    for (older_boundary.diagnostics.items) |d| {
        if (d.code == 5107 and std.mem.indexOf(u8, d.message, "target=ES5") != null) {
            found_target_deprecation = true;
        }
    }
    try T.expect(found_target_deprecation);
}

test "driver: @module: amd emits TS5107 module=AMD deprecation" {
    var c = try compileSource(T.allocator,
        \\// @module: amd
        \\export const x = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 5107 and
            std.mem.indexOf(u8, d.message, "module=AMD") != null and
            std.mem.indexOf(u8, d.message, "deprecated") != null and
            d.is_global)
        {
            found = true;
        }
    }
    try T.expect(found);
}

test "driver: @module: system emits TS5107 module=System deprecation" {
    var c = try compileSource(T.allocator,
        \\// @module: System
        \\export const x = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 5107 and
            std.mem.indexOf(u8, d.message, "module=System") != null) found = true;
    }
    try T.expect(found);
}

test "driver: bundler moduleResolution implies resolveJsonModule TS5071 under system module" {
    var c = try compileSource(T.allocator,
        \\// @module: system
        \\// @moduleResolution: bundler
        \\export {};
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found_5071 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 5071 and
            d.is_global and
            std.mem.indexOf(u8, d.message, "--resolveJsonModule") != null)
        {
            found_5071 = true;
        }
    }
    try T.expect(found_5071);
}

test "driver: resolveJsonModule reports TS5070 under classic module resolution" {
    var c = try compileSource(T.allocator,
        \\// @module: amd
        \\// @resolveJsonModule: true
        \\export {};
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found_5070 = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 5070 and
            d.is_global and
            std.mem.eql(u8, d.message, "Option '--resolveJsonModule' cannot be specified when 'moduleResolution' is set to 'classic'."))
        {
            found_5070 = true;
        }
        try T.expect(d.code != 5071);
    }
    try T.expect(found_5070);
}

test "driver: node moduleResolution keeps resolveJsonModule module restriction TS5071" {
    var c = try compileSource(T.allocator,
        \\// @module: system
        \\// @moduleResolution: node
        \\// @resolveJsonModule: true
        \\export {};
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found_5071 = false;
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 5070);
        if (d.code == 5071 and d.is_global) found_5071 = true;
    }
    try T.expect(found_5071);
}

test "driver: explicit resolveJsonModule false suppresses bundler TS5071" {
    var c = try compileSource(T.allocator,
        \\// @module: system
        \\// @moduleResolution: bundler
        \\// @resolveJsonModule: false
        \\export {};
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 5071);
    }
}

test "driver: json module validation reports TS1327 for non-double-quoted strings" {
    var c = try compileSource(T.allocator,
        \\{
        \\  [name]: "value",
        \\  "single": 'value'
        \\}
    , .{ .no_emit = true, .importer_path = "data.json" });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    var count_1327: usize = 0;
    for (c.diagnostics.items) |d| {
        if (d.code == 1327) {
            count_1327 += 1;
            try T.expectEqualStrings("String literal with double quotes expected.", d.message);
        }
    }
    try T.expectEqual(@as(usize, 2), count_1327);
    try T.expect(c.has_errors);
}

test "driver: @module: umd emits TS5107 module=UMD deprecation" {
    var c = try compileSource(T.allocator,
        \\// @module: umd
        \\export const x = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    var found = false;
    for (c.diagnostics.items) |d| {
        if (d.code == 5107 and
            std.mem.indexOf(u8, d.message, "module=UMD") != null) found = true;
    }
    try T.expect(found);
}

test "driver: @module: esnext does not emit TS5107" {
    // Only AMD/System/UMD are deprecated. Modern module modes pass
    // through cleanly.
    var c = try compileSource(T.allocator,
        \\// @module: esnext
        \\export const x = 1;
    , .{ .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 5107);
    }
}

test "driver: config exactOptionalPropertyTypes preserves indexed read and write semantics" {
    for ([_]bool{ false, true }) |enabled| {
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        const json = try std.fmt.allocPrint(
            T.allocator,
            "{{\"compilerOptions\":{{\"strict\":true,\"exactOptionalPropertyTypes\":{s}}}}}",
            .{if (enabled) "true" else "false"},
        );
        defer T.allocator.free(json);
        const cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), json);
        var options = optionsFromConfig(&cfg);
        options.no_emit = true;
        const compilation = try compileSource(T.allocator,
            \\interface Options { value?: number }
            \\declare let options: Options;
            \\type Value = Options["value"];
            \\declare let value: Value;
            \\declare function accept(value: Value): void;
            \\accept(undefined);
            \\options["value"] = undefined;
            \\options["value"] = value;
        , options);
        defer {
            compilation.deinit();
            T.allocator.destroy(compilation);
        }
        try T.expectEqual(@as(usize, if (enabled) 2 else 0), compilation.diagnostics.items.len);
        for (compilation.diagnostics.items) |diagnostic| {
            try T.expectEqual(@as(u32, 2322), diagnostic.code);
        }
    }
}

test "driver: config verbatimModuleSyntax reaches checker binding diagnostics" {
    for ([_]bool{ false, true }) |enabled| {
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        const json = try std.fmt.allocPrint(
            T.allocator,
            "{{\"compilerOptions\":{{\"module\":\"esnext\",\"verbatimModuleSyntax\":{s}}}}}",
            .{if (enabled) "true" else "false"},
        );
        defer T.allocator.free(json);
        const cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), json);
        var options = optionsFromConfig(&cfg);
        options.no_emit = true;
        const compilation = try compileSource(T.allocator,
            \\// @filename: /leaf.d.ts
            \\export declare const enum Code { A }
            \\// @filename: /chain.ts
            \\export { Code } from './leaf';
            \\// @filename: /index.ts
            \\import { Code } from './chain';
            \\export const result = 1;
        , options);
        defer {
            compilation.deinit();
            T.allocator.destroy(compilation);
        }
        var count: usize = 0;
        for (compilation.diagnostics.items) |diagnostic| {
            if (diagnostic.code == 2748) count += 1;
        }
        try T.expectEqual(@as(usize, if (enabled) 2 else 0), count);
    }
}

test "driver: explicit isolatedModules overrides config and defaults" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(),
        \\{"compilerOptions":{"isolatedModules":true}}
    );
    const source =
        \\// @filename: /ambient.d.ts
        \\declare module "pkg" { export const enum Mode { One = 1 } }
        \\// @filename: /main.ts
        \\import pkg = require("pkg");
        \\pkg.Mode.One;
    ;
    for ([_]bool{ false, true }) |configured| {
        for ([_]bool{ false, true }) |enabled| {
            var options: CompileOptions = if (configured) optionsFromConfig(&cfg) else .{};
            options.no_emit = true;
            options.isolated_modules = enabled;
            const compilation = try compileSource(T.allocator, source, options);
            defer {
                compilation.deinit();
                T.allocator.destroy(compilation);
            }
            var count: usize = 0;
            for (compilation.diagnostics.items) |diagnostic| {
                if (diagnostic.code == 2748) count += 1;
            }
            try T.expectEqual(@as(usize, if (enabled) 1 else 0), count);
        }
    }
}

test "driver: explicit verbatimModuleSyntax overrides config in Node CommonJS files" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(),
        \\{"compilerOptions":{"module":"node16","verbatimModuleSyntax":true}}
    );
    const source = "export const result = 42;";
    for ([_]bool{ false, true }) |enabled| {
        var options = optionsFromConfig(&cfg);
        options.no_emit = true;
        options.importer_path = "/proj/main.ts";
        options.verbatim_module_syntax = enabled;
        var compilation = try compileSource(T.allocator, source, options);
        defer {
            compilation.deinit();
            T.allocator.destroy(compilation);
        }
        var count: usize = 0;
        for (compilation.diagnostics.items) |diagnostic| {
            if (diagnostic.code == 1287) count += 1;
        }
        try T.expectEqual(@as(usize, if (enabled) 1 else 0), count);
    }
}

test "driver: verbatimModuleSyntax rejects AMD UMD and System" {
    for ([_][]const u8{ "amd", "umd", "system" }) |module| {
        const source = try std.fmt.allocPrint(
            T.allocator,
            "// @verbatimModuleSyntax: true\n// @module: {s}\nexport {{}};",
            .{module},
        );
        defer T.allocator.free(source);
        var c = try compileSource(T.allocator, source, .{ .no_emit = true });
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        var found = false;
        for (c.diagnostics.items) |d| {
            if (d.code == 5105 and d.is_global and std.mem.eql(
                u8,
                d.message,
                "Option 'verbatimModuleSyntax' cannot be used when 'module' is set to 'UMD', 'AMD', or 'System'.",
            )) found = true;
        }
        try T.expect(found);
    }

    for ([_][]const u8{ "commonjs", "es2015", "esnext", "preserve" }) |module| {
        const source = try std.fmt.allocPrint(
            T.allocator,
            "// @verbatimModuleSyntax: true\n// @module: {s}\nexport {{}};",
            .{module},
        );
        defer T.allocator.free(source);
        var c = try compileSource(T.allocator, source, .{ .no_emit = true });
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        for (c.diagnostics.items) |d| try T.expect(d.code != 5105);
    }
}

test "driver: unchecked JavaScript retains tsgo plain grammar diagnostics" {
    var c = try compileSource(T.allocator,
        \\// @allowJs: true
        \\// @target: esnext
        \\// @module: esnext
        \\// @filename: grammar.js
        \\class C {
        \\    #m() { this.#m = () => {} }
        \\    static {
        \\        for await (const x of [1]) {}
        \\        return null
        \\    }
        \\    "constructor" = 1
        \\}
        \\new C().#m
        \\const obj = { [left, right]: 1 }
        \\try {} catch (error) { const error = 1 }
    , .{
        .allow_js = true,
        .no_emit = true,
        .suppress_js_check_diagnostics = true,
    });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }

    const expected = [_]u32{ 1171, 2492, 2803, 18006, 18013, 18038, 18041 };
    for (expected) |code| {
        var found = false;
        for (c.diagnostics.items) |d| {
            if (d.code == code) {
                found = true;
                break;
            }
        }
        try T.expectEqual(code, if (found) code else 0);
    }
}

test "driver: skipLibCheck suppresses unresolved computed declaration keys" {
    const source = "export interface Brand { [missingBrand]: number; }";
    for ([_]bool{ false, true }) |skip| {
        var c = try compileSource(T.allocator, source, .{
            .no_emit = true,
            .is_declaration_file = true,
            .skip_lib_check = skip,
        });
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        if (skip) {
            try T.expectEqual(@as(usize, 0), c.diagnostics.items.len);
        } else {
            var found = false;
            for (c.diagnostics.items) |d| if (d.code == 2304) {
                found = true;
            };
            try T.expect(found);
        }
    }
}

test "driver: skipLibCheck suppresses computed key grammar and keeps index metadata" {
    inline for (.{
        "export interface Bad { [\"\" + \"\"](): void; }",
        "export type Bad = { [\"\" + \"\"](): void; };",
    }) |source| {
        const checked = try compileSource(T.allocator, source, .{ .no_emit = true, .is_declaration_file = true });
        defer {
            checked.deinit();
            T.allocator.destroy(checked);
        }
        var found = false;
        for (checked.diagnostics.items) |diagnostic| {
            if (diagnostic.code == 1169 or diagnostic.code == 1170) found = true;
        }
        try T.expect(found);
        const skipped = try compileSource(T.allocator, source, .{ .no_emit = true, .is_declaration_file = true, .skip_lib_check = true });
        defer {
            skipped.deinit();
            T.allocator.destroy(skipped);
        }
        try T.expectEqual(@as(usize, 0), skipped.diagnostics.items.len);
        try T.expect(skipped.checked_types_ready);
    }
    const indexed = try compileSource(T.allocator, "export interface Definitions { [symbol: string]: number; }", .{ .no_emit = true, .is_declaration_file = true, .skip_lib_check = true });
    defer {
        indexed.deinit();
        T.allocator.destroy(indexed);
    }
    try T.expectEqual(@as(usize, 0), indexed.diagnostics.items.len);
    const name = indexed.interner.lookup("Definitions").?;
    const object = indexed.checked_types.type_names.get(name).?;
    try T.expectEqual(ts_checker.types.Primitive.number_t, indexed.type_interner.objectStringIndex(object));
}

test "driver: declaration modifiers retain semantic grammar provenance" {
    for ([_][]const u8{
        "var value:number;",
        "function call():void;",
        "enum Choice{Only}",
        "namespace Local{interface Value{}}",
        "module \"owner\"{global{interface Payload{value:string}}}",
    }) |source| {
        const checked = try prepareSource(T.allocator, source, .{ .importer_path = "/global.d.ts", .no_emit = true });
        defer {
            checked.deinit();
            T.allocator.destroy(checked);
        }
        try T.expectEqual(@as(usize, 1), checked.diagnostics.items.len);
        try T.expectEqual(@as(u32, 1046), checked.diagnostics.items[0].code);
        try T.expect(!checked.diagnostics.items[0].isSyntactic());
        try T.expect(!checked.has_syntactic_parse_diagnostics);

        const skipped = try compileSource(T.allocator, source, .{ .importer_path = "/global.d.ts", .skip_lib_check = true, .no_emit = true });
        defer {
            skipped.deinit();
            T.allocator.destroy(skipped);
        }
        try T.expectEqual(@as(usize, 0), skipped.diagnostics.items.len);
        try T.expect(skipped.checked_types_ready);
    }
    const broken = try prepareSource(T.allocator, "module \"owner\"{", .{ .importer_path = "/global.d.ts", .skip_lib_check = true, .no_emit = true });
    defer {
        broken.deinit();
        T.allocator.destroy(broken);
    }
    try T.expect(broken.has_syntactic_parse_diagnostics);
    var syntax_found = false;
    for (broken.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 1005 and diagnostic.isSyntactic()) syntax_found = true;
        try T.expect(diagnostic.code != 1046);
    }
    try T.expect(syntax_found);
}

test "driver: prepared diagnostics retain syntactic versus semantic grammar provenance" {
    const cases = [_]struct { source: []const u8, path: []const u8 = "/main.ts", is_js: bool = false, code: u32, syntactic: bool }{
        .{ .source = "export const missing;", .code = 1155, .syntactic = false },
        .{ .source = "export function call(first?:string, second:string){}", .code = 1016, .syntactic = false },
        .{ .source = "export const broken = ;", .code = 1109, .syntactic = true },
        .{ .source = "export const value: number = 1;", .path = "/main.js", .is_js = true, .code = 8010, .syntactic = true },
        .{ .source = "// @ts-ignore\nexport const value:number=1;", .path = "/main.js", .is_js = true, .code = 8010, .syntactic = true },
        .{ .source = "export class C {constructor(public value){}}", .path = "/main.js", .is_js = true, .code = 8012, .syntactic = true },
        .{ .source = "export class C {public value=1;}", .path = "/main.js", .is_js = true, .code = 8009, .syntactic = true },
    };
    for (cases) |case| {
        var compilation = try prepareSource(T.allocator, case.source, .{ .importer_path = case.path, .allow_js = case.is_js, .no_emit = true });
        defer {
            compilation.deinit();
            T.allocator.destroy(compilation);
        }
        var found = false;
        for (compilation.diagnostics.items) |diagnostic| {
            if (diagnostic.code != case.code) continue;
            found = true;
            try T.expectEqual(case.syntactic, diagnostic.isSyntactic());
        }
        try T.expect(found);
        if (case.code == 8010) {
            try checkPreparedSource(compilation, .{ .importer_path = case.path, .allow_js = case.is_js, .check_js = true, .no_emit = true });
            var count: usize = 0;
            for (compilation.diagnostics.items) |diagnostic| {
                if (diagnostic.code == 8010) count += 1;
            }
            try T.expectEqual(@as(usize, 1), count);
        }
    }
}

test "driver: physical metadata JSON uses the JSON source parser in discovery and checking" {
    for ([_][]const u8{ "/proj/package.json", "/proj/nested/tsconfig.json", "/proj/data.json" }) |path| {
        for ([_]bool{ true, false }) |bind_only| {
            const compilation = try compileSource(T.allocator, "{\"name\":\"fixture\",\"items\":[1,true,null],\"nested\":{\"version\":2}}", .{ .importer_path = path, .bind_only = bind_only, .no_emit = true });
            defer {
                compilation.deinit();
                T.allocator.destroy(compilation);
            }
            try T.expectEqual(@as(usize, 0), compilation.diagnostics.items.len);
            const expressions = hir_mod.blockStmts(&compilation.hir, compilation.root);
            try T.expectEqual(@as(usize, 1), expressions.len);
            try T.expect(compilation.hir.kindOf(expressions[0]) == .object_literal);
        }
    }
}

test "driver: JSON defaults are shared by config and direct compile options" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    var cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
    for ([_]tsconfig_mod.ModuleResolution{ .bundler, .nodenext, .node16 }) |mode| {
        cfg.compiler_options.module_resolution = mode;
        cfg.compiler_options.resolve_json_module = null;
        const configured = optionsFromConfig(&cfg);
        var direct: CompileOptions = .{};
        applyModuleResolutionOption(&direct, mode);
        try T.expectEqual(mode != .node16, effectiveResolveJsonModule(configured));
        try T.expectEqual(effectiveResolveJsonModule(configured), effectiveResolveJsonModule(direct));
        direct.resolve_json_module = false;
        try T.expect(!effectiveResolveJsonModule(direct));
        direct.resolve_json_module = true;
        try T.expect(effectiveResolveJsonModule(direct));
    }
}

test "driver: modern module defaults do not invent classic JSON option errors" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    for ([_]tsconfig_mod.Module{ .commonjs, .es2015, .es2020, .es2022, .esnext, .preserve }) |module| {
        var cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
        cfg.compiler_options.module = module;
        const configured = optionsFromConfig(&cfg);
        const direct: CompileOptions = .{ .module_kind = @tagName(module), .no_emit = true };
        for ([_]CompileOptions{ configured, direct }) |options| {
            const compilation = try compileSource(T.allocator, "export const value: number = 1;", options);
            defer {
                compilation.deinit();
                T.allocator.destroy(compilation);
            }
            for (compilation.diagnostics.items) |diagnostic| {
                try T.expect(diagnostic.code != 5070 and diagnostic.code != 5071);
            }
        }
    }
}

test "driver: identical diagnostics collapse while distinct ones at a position survive" {
    const gpa = T.allocator;
    var diags: std.ArrayListUnmanaged(Diagnostic) = .empty;
    defer {
        for (diags.items) |d| {
            gpa.free(d.message);
            freeDiagnosticChain(gpa, d.chain);
            freeDiagnosticRelated(gpa, d.related);
        }
        diags.deinit(gpa);
    }
    const Row = struct { pos: u32, code: u32, message: []const u8 };
    // A tuple-typed target behind an object-literal property reports the same
    // mismatch once per traversal, and the paths double with each nesting
    // level. The second position carries two genuinely different messages.
    for ([_]Row{
        .{ .pos = 41, .code = 2322, .message = "Type 'number' is not assignable to type 'string'." },
        .{ .pos = 41, .code = 2322, .message = "Type 'number' is not assignable to type 'string'." },
        .{ .pos = 41, .code = 2322, .message = "Type 'number' is not assignable to type 'string'." },
        .{ .pos = 41, .code = 2322, .message = "Type 'number' is not assignable to type 'string'." },
        .{ .pos = 70, .code = 2322, .message = "Type 'string' is not assignable to type 'number'." },
        .{ .pos = 70, .code = 2322, .message = "Type 'number' is not assignable to type 'string'." },
        .{ .pos = 70, .code = 2345, .message = "Type 'string' is not assignable to type 'number'." },
    }) |row| {
        try diags.append(gpa, .{
            .phase = .bind,
            .pos = row.pos,
            .line = 1,
            .code = row.code,
            .message = try gpa.dupe(u8, row.message),
        });
    }
    sortDiagnosticsBySourceOrder(diags.items);
    deduplicateSortedDiagnostics(gpa, &diags);
    try T.expectEqual(@as(usize, 4), diags.items.len);
    try T.expectEqual(@as(u32, 41), diags.items[0].pos);
    var at_second: usize = 0;
    for (diags.items) |d| {
        if (d.pos == 70) at_second += 1;
    }
    try T.expectEqual(@as(usize, 3), at_second);
}

test "driver: deduplication keeps diagnostics whose elaboration chains differ" {
    const gpa = T.allocator;
    var diags: std.ArrayListUnmanaged(Diagnostic) = .empty;
    defer {
        for (diags.items) |d| {
            gpa.free(d.message);
            freeDiagnosticChain(gpa, d.chain);
            freeDiagnosticRelated(gpa, d.related);
        }
        diags.deinit(gpa);
    }
    const header = "Type 'number[]' is not assignable to type '[string, number]'.";
    for ([_][]const u8{
        "Types of property 'length' are incompatible.",
        "Types of property 'length' are incompatible.",
        "Type at position 0 in source is not compatible with type at position 0 in target.",
    }) |nested| {
        const chain = try gpa.alloc(DiagnosticChainEntry, 1);
        chain[0] = .{ .message = try gpa.dupe(u8, nested) };
        try diags.append(gpa, .{
            .phase = .bind,
            .pos = 7,
            .line = 1,
            .code = 2322,
            .message = try gpa.dupe(u8, header),
            .chain = chain,
        });
    }
    sortDiagnosticsBySourceOrder(diags.items);
    deduplicateSortedDiagnostics(gpa, &diags);
    try T.expectEqual(@as(usize, 2), diags.items.len);
}

test "driver: runtime JSDoc comments preserve compiler diagnostics and real syntax rejection" {
    const source = "/**\n * @returns {number} first\n * @returns {number} second\n */\nfunction answer() { return 42; }";
    var checked = try compileSource(T.allocator, source, .{ .no_emit = true, .importer_path = "/source.cjs" });
    defer {
        checked.deinit();
        T.allocator.destroy(checked);
    }
    var saw_jsdoc_error = false;
    for (checked.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 1223) saw_jsdoc_error = true;
    }
    try T.expect(saw_jsdoc_error);
    var runtime = try prepareSource(T.allocator, source, .{ .report_jsdoc_diagnostics = false, .bind_only = true, .importer_path = "/source.cjs" });
    defer {
        runtime.deinit();
        T.allocator.destroy(runtime);
    }
    const js = try emitPreparedSource(runtime, .{});
    defer T.allocator.free(js);
    try T.expect(std.mem.indexOf(u8, js, "return 42") != null);
    for ([_][]const u8{ "const = ;", "const value = 'unterminated", "/* unterminated", "export const = 1;" }) |broken| {
        var prepared = try prepareSource(T.allocator, broken, .{ .report_jsdoc_diagnostics = false, .bind_only = true });
        defer {
            prepared.deinit();
            T.allocator.destroy(prepared);
        }
        try T.expectError(error.ParseError, emitPreparedSource(prepared, .{}));
    }
}

test "driver: runtime setter defaults retain checked TS1052 and executable output" {
    const source = "const target={set value(input=42){this.actual=input;}}; target.value=undefined;";
    var prepared = try prepareSource(T.allocator, source, .{});
    defer {
        prepared.deinit();
        T.allocator.destroy(prepared);
    }
    try T.expect(!prepared.has_syntactic_parse_diagnostics);
    const js = try emitPreparedSource(prepared, .{});
    defer T.allocator.free(js);
    try T.expect(std.mem.indexOf(u8, js, "= 42") != null);
    var checked = try compileSource(T.allocator, source, .{ .no_emit = true });
    defer {
        checked.deinit();
        T.allocator.destroy(checked);
    }
    var saw_initializer_diagnostic = false;
    for (checked.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 1052) saw_initializer_diagnostic = true;
    }
    try T.expect(saw_initializer_diagnostic);
}

test "driver: runtime defaults preserve assignment expression boundaries" {
    const source = "function values(input=(1,2),{value=(3,4)}={},[item=(5,6)]=[]){return [input,value,item];}";
    var prepared = try prepareSource(T.allocator, source, .{});
    defer {
        prepared.deinit();
        T.allocator.destroy(prepared);
    }
    const js = try emitPreparedSource(prepared, .{});
    defer T.allocator.free(js);
    for ([_][]const u8{ "input = (1, 2)", "value = (3, 4)", "item = (5, 6)" }) |boundary| {
        try T.expect(std.mem.indexOf(u8, js, boundary) != null);
    }
}

test "driver: runtime Unicode property literals retain string keys" {
    const source = "const values={\"€\":42,\"😀\":17,\"Ω\":23}; class Value { \"€\"=42; }";
    var prepared = try prepareSource(T.allocator, source, .{});
    defer {
        prepared.deinit();
        T.allocator.destroy(prepared);
    }
    const js = try emitPreparedSource(prepared, .{});
    defer T.allocator.free(js);
    try T.expect(std.mem.indexOf(u8, js, "\"€\": 42") != null);
    try T.expect(std.mem.indexOf(u8, js, "\"😀\": 17") != null);
    try T.expect(std.mem.indexOf(u8, js, "Ω: 23") != null);
    try T.expect(std.mem.indexOf(u8, js, "\"€\" = 42") != null);
}

test "driver: module and moduleResolution compatibility mirrors tsgo" {
    const Case = struct { source: []const u8, code: u32, message: []const u8 };
    const cases = [_]Case{
        .{
            .source = "// @moduleResolution: node16\nexport {};\n",
            .code = 5110,
            .message = "Option 'module' must be set to 'Node16' when option 'moduleResolution' is set to 'Node16'.",
        },
        .{
            .source = "// @module: esnext\n// @moduleResolution: nodenext\nexport {};\n",
            .code = 5110,
            .message = "Option 'module' must be set to 'NodeNext' when option 'moduleResolution' is set to 'NodeNext'.",
        },
        .{
            .source = "// @module: node20\n// @moduleResolution: bundler\nexport {};\n",
            .code = 5109,
            .message = "Option 'moduleResolution' must be set to 'Node16' (or left unspecified) when option 'module' is set to 'Node20'.",
        },
    };
    for (cases) |case| {
        var c = try compileSource(T.allocator, case.source, .{ .no_emit = true });
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        var found = false;
        for (c.diagnostics.items) |d| {
            if (d.code == case.code and d.is_global and std.mem.eql(u8, d.message, case.message)) found = true;
        }
        try T.expect(found);
    }

    // Matching pairs, an unset resolution that follows the module, and
    // legacy module kinds stay quiet.
    const quiet = [_][]const u8{
        "// @module: node16\n// @moduleResolution: node16\nexport {};\n",
        "// @module: nodenext\nexport {};\n",
        "// @module: esnext\n// @moduleResolution: bundler\nexport {};\n",
        "// @module: commonjs\n// @moduleResolution: bundler\nexport {};\n",
        "// @module: amd\n// @moduleResolution: node16\nexport {};\n",
    };
    for (quiet) |source| {
        var c = try compileSource(T.allocator, source, .{ .no_emit = true });
        defer {
            c.deinit();
            T.allocator.destroy(c);
        }
        for (c.diagnostics.items) |d| {
            try T.expect(d.code != 5095 and d.code != 5109 and d.code != 5110);
        }
    }
}

test "driver: noCheck JavaScript emit bypasses semantic metadata and grammar errors" {
    inline for (.{ "export const x: number = \"bad\";", "export const x: number;", "const x = 1; const x = 2;", "// @ts-expect-error\nexport const x = 1;" }) |source| {
        const compilation = try compileSource(T.allocator, source, .{ .no_check = true });
        defer {
            compilation.deinit();
            T.allocator.destroy(compilation);
        }
        try T.expectEqual(.unchecked, compilation.check_state);
        try T.expect(!compilation.checked_types_ready);
        try T.expect(!compilation.has_errors);
        try T.expectEqual(@as(usize, 0), compilation.diagnostics.items.len);
        try T.expect(compilation.js.len > 0);
    }
}

test "driver: noCheck retains syntax errors and does not claim checked success" {
    const compilation = try compileSource(T.allocator, "export const x: number = ;", .{ .no_check = true });
    defer {
        compilation.deinit();
        T.allocator.destroy(compilation);
    }
    try T.expect(compilation.has_errors);
    try T.expectEqual(.unchecked, compilation.check_state);
    try T.expect(!compilation.checked_types_ready);
    for (compilation.diagnostics.items) |diagnostic| try T.expect(diagnostic.isSyntactic());
}

test "driver: noCheck declaration inference retains metadata and critical emit diagnostics" {
    const inferred = try compileSource(T.allocator, "export function value() { return 1; }", .{ .no_check = true, .declaration_emit = true });
    defer {
        inferred.deinit();
        T.allocator.destroy(inferred);
    }
    try T.expect(inferred.checked_types_ready);
    try T.expectEqual(.unchecked, inferred.check_state);
    try T.expect(!inferred.has_errors);
    const isolated = try compileSource(T.allocator, "export const x = 1 + 2;", .{ .no_check = true, .declaration_emit = true, .strict_flags = .{ .declaration = true, .isolated_declarations = true } });
    defer {
        isolated.deinit();
        T.allocator.destroy(isolated);
    }
    try T.expect(isolated.has_errors);
    try T.expectEqual(.unchecked, isolated.check_state);
    for (isolated.diagnostics.items) |diagnostic| try T.expect(diagnostic.phase == .emit);
}

test "driver: declaration emit classification excludes nearby semantic diagnostic codes" {
    try T.expect(isDeclarationEmitDiagnostic(4025));
    try T.expect(isDeclarationEmitDiagnostic(4106));
    try T.expect(isDeclarationEmitDiagnostic(9010));
    try T.expect(!isDeclarationEmitDiagnostic(4104));
    try T.expect(!isDeclarationEmitDiagnostic(4105));
    try T.expect(!isDeclarationEmitDiagnostic(2322));
}

test "driver: resolveFileEmitOptions selects per-file ESM/CJS under NodeNext and Node16" {
    const base_opts: CompileOptions = .{ .module_kind = "nodenext" };
    const mts_in_cjs = resolveFileEmitOptions(base_opts.emit, base_opts, "src/a.mts", false);
    try T.expectEqual(.esm, mts_in_cjs.module_kind);
    try T.expect(mts_in_cjs.preserve_dynamic_import);
    try T.expect(mts_in_cjs.force_module_emit);

    const cts_in_esm = resolveFileEmitOptions(base_opts.emit, base_opts, "src/b.cts", true);
    try T.expectEqual(.commonjs, cts_in_esm.module_kind);
    try T.expect(cts_in_esm.preserve_dynamic_import);
    try T.expect(cts_in_esm.es_module_interop);
    try T.expect(cts_in_esm.force_module_emit);

    const ts_in_esm = resolveFileEmitOptions(base_opts.emit, base_opts, "src/c.ts", true);
    try T.expectEqual(.esm, ts_in_esm.module_kind);

    const ts_in_cjs = resolveFileEmitOptions(base_opts.emit, base_opts, "src/c.ts", false);
    try T.expectEqual(.commonjs, ts_in_cjs.module_kind);

    const cjs_js = resolveFileEmitOptions(base_opts.emit, base_opts, "src/d.cjs", true);
    try T.expectEqual(.commonjs, cjs_js.module_kind);
    try T.expect(!cjs_js.force_module_emit);
}

test "driver: noUncheckedSideEffectImports false suppresses TS2882 for unresolved side-effect imports" {
    const src = "// @filename: a.ts\nimport './missing.css';\nimport 'missing-pkg';\nexport const ok = 1;\n";
    const enabled = try compileSource(T.allocator, src, .{ .strict_overrides = .{ .no_unchecked_side_effect_imports = true } });
    defer {
        enabled.deinit();
        T.allocator.destroy(enabled);
    }
    var ts2882_enabled: usize = 0;
    for (enabled.diagnostics.items) |d| {
        if (d.code == 2882) ts2882_enabled += 1;
    }
    try T.expectEqual(@as(usize, 2), ts2882_enabled);

    const disabled = try compileSource(T.allocator, src, .{ .strict_overrides = .{ .no_unchecked_side_effect_imports = false } });
    defer {
        disabled.deinit();
        T.allocator.destroy(disabled);
    }
    try T.expectEqual(@as(usize, 0), disabled.diagnostics.items.len);
}

test "driver: resolveFileEmitOptions honors module:preserve and moduleDetection:force" {
    const base_emit: ts_emit.Options = .{ .emit_empty_module_marker = true };
    const force_es = resolveFileEmitOptions(base_emit, .{ .module_kind = "esnext", .module_detection = "force" }, "src/a.ts", false);
    try T.expect(force_es.force_module_emit);
    try T.expect(force_es.emit_empty_module_marker);

    const preserve_force = resolveFileEmitOptions(base_emit, .{ .module_kind = "preserve", .module_detection = "force" }, "src/a.ts", false);
    try T.expect(preserve_force.force_module_emit);
    try T.expect(!preserve_force.emit_empty_module_marker);
    try T.expect(preserve_force.preserve_dynamic_import);
}

test "driver: optionsFromConfig propagates forceConsistentCasingInFileNames with default true" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();

    var default_cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
    try T.expect(optionsFromConfig(&default_cfg).force_consistent_casing_in_file_names);

    var disabled_cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        "{\"compilerOptions\":{\"forceConsistentCasingInFileNames\":false}}",
    );
    try T.expect(!optionsFromConfig(&disabled_cfg).force_consistent_casing_in_file_names);

    var enabled_cfg = try tsconfig_mod.parseString(
        T.allocator,
        arena.allocator(),
        "{\"compilerOptions\":{\"forceConsistentCasingInFileNames\":true}}",
    );
    try T.expect(optionsFromConfig(&enabled_cfg).force_consistent_casing_in_file_names);
}

test "driver: noResolve skips TS6053 path diagnostics and no-default-lib is not parsed as lib" {
    const src =
        \\/// <reference no-default-lib="true"/>
        \\/// <reference path="./missing.d.ts" />
        \\export const x: number = 1;
    ;
    const c = try compileSource(T.allocator, src, .{ .no_resolve = true, .no_emit = true });
    defer {
        c.deinit();
        T.allocator.destroy(c);
    }
    try T.expectEqual(@as(usize, 1), c.references.items.len);
    try T.expectEqual(ReferenceDirective.Kind.path, c.references.items[0].kind);
    for (c.diagnostics.items) |d| {
        try T.expect(d.code != 6053);
        try T.expect(d.code != 2726);
    }
}

test "driver: TSX sanitizer preserves template backslashes after braces, generics, and self-closing tags" {
    const source =
        \\function useBox<T>(v: T) { return v; }
        \\const id = <T,>(x: T) => `a\\b`;
        \\export function DetailsView({ code }: { code: string }) {
        \\  const s = useBox<string>("hello\\n");
        \\  const re = /<[^>]+>\\}/g;
        \\  const icon = <Icon name="foo\" alt='bar\' />;
        \\  const md = `\`\`\`sh\n${code}\n\`\`\``;
        \\  return <div>{icon}{s}{String(re)}{id(md)} \ tail</div>;
        \\}
    ;
    var prepared = try prepareSource(T.allocator, source, .{ .is_tsx = true });
    defer {
        prepared.deinit();
        T.allocator.destroy(prepared);
    }
    try T.expect(!prepared.has_syntactic_parse_diagnostics);
    const js = try emitPreparedSource(prepared, .{});
    defer T.allocator.free(js);
    try T.expect(std.mem.indexOf(u8, js, "\\`\\`\\`sh\\n${code}\\n\\`\\`\\`") != null);
    try T.expect(std.mem.indexOf(u8, js, "tail") != null);
}
