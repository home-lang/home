const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const ast = @import("ast");
const ComptimeValueStore = @import("comptime").integration.ComptimeValueStore;
const arm64 = @import("arm64.zig");
const macho = @import("macho.zig");
const elf = @import("elf.zig");
const dwarf = @import("dwarf.zig");
const native_target = @import("native_target.zig");
const NativeTarget = native_target.NativeTarget;

/// AArch64 native codegen — Path B-lite of issue #5.
///
/// Mirrors the structure of `native_codegen.NativeCodegen` but emits arm64
/// machine code via `arm64.Assembler`. Currently supports the M9 subset:
///   - `FnDecl` (top-level functions, including non-`main`) with up to 8
///     i64 parameters delivered via x0..x7 per AAPCS64
///   - `StructDecl` (registered into a layout table; emits no code)
///   - `LetDecl` (mutable or immutable; `is_static` not supported — note
///     mutability isn't enforced, just respected when the source asks for it).
///     Both scalar and struct-typed initializers are supported; struct
///     locals occupy N consecutive 8-byte slots.
///   - `IfStmt` with optional else
///   - `WhileStmt`
///   - `ReturnStmt`
///   - integer + boolean literals, identifier reads, assignment to
///     identifiers and struct field assignments
///   - binary expressions: `+ - * /`, `== != < <= > >=`
///   - call expressions: positional args only, callee must be a bare
///     identifier referencing a function in this program, or a qualified
///     module call such as `math_helpers.square(4)`
///   - built-in `print(s)`, `println(s)`, and `panic(s)` for string-literal
///     arguments, lowered to native write/exit syscalls
///   - struct field reads (`p.x`) and writes (`p.x = ...`)
///   - fixed-size i64 arrays via `[a, b, c]` literals, indexed read/write
///     (`arr[i]`, `arr[i] = v`)
///   - `match` expressions with integer-literal, boolean-literal, and
///     identifier (wildcard / unbound) arm patterns. Guards, struct/enum/
///     tuple destructuring, and identifier *binding* are M-later.
///
/// Other AST nodes (pointers, methods, struct args/returns, nested
/// structs, slices, dynamic-length arrays, ...) return
/// `error.NotImplemented`. The plan is to expand this milestone-by-milestone
/// per the B-lite roadmap rather than refactoring NativeCodegen itself.
pub const CodegenError = error{
    NotImplemented,
    UnsupportedPlatform,
    IntegerLiteralOutOfRange,
    UndefinedIdentifier,
    UndefinedFunction,
    UndefinedStruct,
    UndefinedField,
    NotAStructLocal,
    NotAnArrayLocal,
    TooManyArguments,
    InvalidCallTarget,
    FrameTooLarge,
    InvalidOffset,
    OffsetOutOfRange,
    BranchOutOfRange,
    FileSystemAccessDenied,
    ModuleNotFound,
    ModuleParseFailed,
    UndefinedHasNoRuntimeValue,
} || std.mem.Allocator.Error;

const PendingCall = struct {
    /// Byte offset in the assembler buffer where the BL instruction lives.
    pos: usize,
    /// Owned name of the callee. Imported ASTs have independent lifetimes,
    /// so fixups must not borrow their identifier slices.
    callee: []u8,
};

/// A string literal ready to be appended to the code buffer once function
/// emission is complete. `bytes` is owned by this codegen instance.
const StringLit = struct {
    bytes: []u8,
    /// Offset within the code buffer once appended (filled in just before
    /// patching).
    offset: usize = 0,
};

const StringFixup = struct {
    adr_pos: usize,
    string_index: usize,
};

const SpawnThunk = struct {
    callee: []u8,
    arg_count: u32,
    code_offset: usize = 0,
};

const ThunkAdrFixup = struct {
    adr_pos: usize,
    thunk_index: usize,
};

const ExternStubFixup = struct {
    adrp_pos: usize,
};

const OwnedHeapLocal = struct {
    name: []const u8,
    /// Dedicated stack slot holding the owned pointer to free at scope exit,
    /// or NULL (0) once freed/moved/escaped at runtime (`free(NULL)` is a no-op).
    drop_slot: u32,
};

const LIBSYSTEM_IMPORTS = [_][]const u8{
    "_malloc",
    "_free",
    "_pthread_create",
    "_pthread_join",
    "_sched_yield",
    "_write",
    "_exit",
    "_socket",
    "_setsockopt",
    "_bind",
    "_listen",
    "_accept",
    "_read",
    "_close",
};

const LIBSYSTEM_STUB_NAMES = [_][]const u8{
    "__ext__malloc",
    "__ext__free",
    "__ext__pthread_create",
    "__ext__pthread_join",
    "__ext__sched_yield",
    "__ext__write",
    "__ext__exit",
    "__ext__socket",
    "__ext__setsockopt",
    "__ext__bind",
    "__ext__listen",
    "__ext__accept",
    "__ext__read",
    "__ext__close",
};

fn externSymbolFromStub(stub_name: []const u8, macos_prefix: bool) ?[]const u8 {
    if (!std.mem.startsWith(u8, stub_name, "__ext__")) return null;
    // Note: "__ext__write" has two underscores after "ext"; slice from "__ext_" so
    // macOS C symbols keep their leading '_' ("_write") while Linux gets "write".
    if (macos_prefix) return stub_name["__ext_".len..];
    return stub_name["__ext__".len..];
}

pub const Aarch64NativeCodegen = struct {
    allocator: std.mem.Allocator,
    program: *const ast.Program,
    assembler: arm64.Assembler,
    functions: std.StringHashMap(usize),
    current_function_name: ?[]const u8 = null,
    io: ?Io = null,
    comptime_store: ?*ComptimeValueStore = null,
    source_root: ?[]const u8 = null,
    current_module_prefix: ?[]const u8 = null,
    imported_modules: std.StringHashMap(void),
    module_aliases: std.StringHashMap([]const u8),
    module_sources: std.ArrayList([]const u8),
    module_arenas: std.ArrayList(*std.heap.ArenaAllocator),

    /// Locals → byte offset from SP at prologue end. All locals are 8 bytes
    /// for scalars; struct locals occupy multiple consecutive slots and the
    /// map stores the offset of slot 0. Cleared between functions. Includes
    /// function parameters (which occupy the lowest slots) followed by `let`
    /// bindings.
    locals: std.StringHashMap(u32),
    /// Local name → struct type name, for locals whose value is a struct.
    /// Used by member expressions to look up field offsets. Cleared between
    /// functions.
    local_struct_types: std.StringHashMap([]const u8),
    /// Local name → array length (in elements). Locals listed here occupy
    /// `length * 8` consecutive bytes starting at their `locals` offset.
    /// Cleared between functions.
    local_array_lens: std.StringHashMap(u32),
    /// Local name → enum type name. Locals listed here are enum-typed.
    /// Bare-tag enums occupy 1 slot (8 bytes — just the tag); enums with
    /// any payload-bearing variant occupy 2 slots (tag at +0, payload at
    /// +8). Cleared between functions.
    local_enum_types: std.StringHashMap([]const u8),
    /// Pre-planned callee-saved register assignment (`x19..x28`) for scalar
    /// params/locals in the current function. Populated before prologue so we
    /// know exactly which callee-saved registers to save/restore.
    reg_plan: std.StringHashMap(arm64.Assembler.Register),
    /// Active promoted scalar locals (populated as params / `let` decls emit
    /// so use-before-declaration still errors). Cleared between functions.
    local_regs: std.StringHashMap(arm64.Assembler.Register),
    /// Number of callee-saved registers (`x19..`) used by the current function.
    saved_callee_count: u8 = 0,
    /// Next free slot offset (bytes from SP) for the local being allocated.
    /// Reset in generateFnDecl.
    next_slot: u32 = 0,
    /// Bytes pushed beyond the stable frame during expression evaluation.
    /// Used to fix up SP-relative local addresses while a binary expression
    /// has spilled an intermediate result. Always returns to 0 at statement
    /// boundaries.
    stack_delta: u32 = 0,
    /// Current function's local frame size (bytes, 16-aligned). 0 outside a
    /// function.
    frame_size: u32 = 0,
    /// BL call sites awaiting backpatch once the callee's address is known.
    /// Resolved after every top-level FnDecl has been emitted.
    pending_calls: std.ArrayList(PendingCall),
    /// Interned string literals, appended to the code buffer just before
    /// finalising the binary (still inside the __TEXT segment).
    strings: std.ArrayList(StringLit),
    /// ADR instructions that need to be patched once string offsets are known.
    string_fixups: std.ArrayList(StringFixup),
    /// Struct name → AST node. Populated by a pre-pass over the program's
    /// top-level statements before any function body is emitted, so frame
    /// sizing and member expressions can look up sizes and field offsets.
    struct_layouts: std.StringHashMap(*const ast.StructDecl),
    /// Enum name → AST node. Populated by the same pre-pass. M10a only
    /// supports bare-tag variants (no payload); the codegen lowers an enum
    /// value to a single i64 holding the variant's index.
    enum_layouts: std.StringHashMap(*const ast.EnumDecl),
    /// Function name → AST node. Populated in pass 0. Lets call sites
    /// introspect parameter types (M10c needs this to know which args
    /// take a register pair) and return types (so let-decl can spill
    /// returned 16-byte enums correctly).
    fn_decls: std.StringHashMap(*const ast.FnDecl),
    /// Explicit target OS/ABI for cross-compilation (#795). Defaults to host OS on aarch64.
    target: NativeTarget = .{
        .arch = .aarch64,
        .os = if (builtin.os.tag == .macos) .macos else .linux,
        .abi = if (builtin.os.tag == .macos) .none else .gnu,
    },
    /// Set when the program calls any libSystem symbol (`_write`, `_exit`,
    /// `_malloc`, `_free`, `_pthread_create`, `_pthread_join`, `_sched_yield`),
    /// triggering emission of PIE GOT stubs bound to `/usr/lib/libSystem.B.dylib`.
    uses_threading: bool = false,
    /// When true (`--emit=obj`), emits C-callable functions (including `main`
    /// returning via `ret`) and external branch relocations instead of GOT stubs.
    emit_object: bool = false,
    source_file: ?[]u8 = null,
    func_symbols: std.ArrayList(dwarf.FuncSymbol),
    line_entries: std.ArrayList(dwarf.LineEntry),
    object_relocs: std.ArrayList(macho.MachOWriter.ObjectReloc),
    spawn_thunks: std.ArrayList(SpawnThunk),
    thunk_adr_fixups: std.ArrayList(ThunkAdrFixup),
    extern_stub_adrp_fixups: std.ArrayList(ExternStubFixup),
    /// Stack of heap-allocated locals owned by the current function/block scope
    /// that must be automatically freed at ownership drop points (unless moved/returned).
    owned_heap_locals: std.ArrayList(OwnedHeapLocal),

    pub fn init(allocator: std.mem.Allocator, program: *const ast.Program) Aarch64NativeCodegen {
        return .{
            .allocator = allocator,
            .program = program,
            .assembler = arm64.Assembler.init(allocator),
            .functions = std.StringHashMap(usize).init(allocator),
            .locals = std.StringHashMap(u32).init(allocator),
            .local_struct_types = std.StringHashMap([]const u8).init(allocator),
            .local_array_lens = std.StringHashMap(u32).init(allocator),
            .local_enum_types = std.StringHashMap([]const u8).init(allocator),
            .reg_plan = std.StringHashMap(arm64.Assembler.Register).init(allocator),
            .local_regs = std.StringHashMap(arm64.Assembler.Register).init(allocator),
            .saved_callee_count = 0,
            .pending_calls = std.ArrayList(PendingCall).empty,
            .strings = std.ArrayList(StringLit).empty,
            .string_fixups = std.ArrayList(StringFixup).empty,
            .struct_layouts = std.StringHashMap(*const ast.StructDecl).init(allocator),
            .enum_layouts = std.StringHashMap(*const ast.EnumDecl).init(allocator),
            .fn_decls = std.StringHashMap(*const ast.FnDecl).init(allocator),
            .imported_modules = std.StringHashMap(void).init(allocator),
            .module_aliases = std.StringHashMap([]const u8).init(allocator),
            .module_sources = std.ArrayList([]const u8).empty,
            .module_arenas = std.ArrayList(*std.heap.ArenaAllocator).empty,
            .uses_threading = false,
            .emit_object = false,
            .source_file = null,
            .func_symbols = std.ArrayList(dwarf.FuncSymbol).empty,
            .line_entries = std.ArrayList(dwarf.LineEntry).empty,
            .object_relocs = std.ArrayList(macho.MachOWriter.ObjectReloc).empty,
            .spawn_thunks = std.ArrayList(SpawnThunk).empty,
            .thunk_adr_fixups = std.ArrayList(ThunkAdrFixup).empty,
            .extern_stub_adrp_fixups = std.ArrayList(ExternStubFixup).empty,
            .owned_heap_locals = std.ArrayList(OwnedHeapLocal).empty,
        };
    }

    pub fn setSourceRoot(self: *Aarch64NativeCodegen, source_file: []const u8) !void {
        const next_root = if (std.mem.indexOf(u8, source_file, "/src/")) |src_pos|
            try self.allocator.dupe(u8, source_file[0..src_pos])
        else if (std.mem.startsWith(u8, source_file, "src/"))
            try self.allocator.dupe(u8, ".")
        else if (std.mem.lastIndexOf(u8, source_file, "/")) |last_slash|
            try self.allocator.dupe(u8, source_file[0..last_slash])
        else
            try self.allocator.dupe(u8, ".");
        if (self.source_root) |root| self.allocator.free(root);
        self.source_root = next_root;
        const owned_src = try self.allocator.dupe(u8, source_file);
        if (self.source_file) |old| self.allocator.free(old);
        self.source_file = owned_src;
    }

    pub fn deinit(self: *Aarch64NativeCodegen) void {
        self.assembler.deinit();
        if (self.source_root) |root| self.allocator.free(root);
        if (self.source_file) |sf| self.allocator.free(sf);
        for (self.func_symbols.items) |sym| self.allocator.free(sym.name);
        self.func_symbols.deinit(self.allocator);
        self.line_entries.deinit(self.allocator);
        for (self.object_relocs.items) |rel| self.allocator.free(rel.symbol);
        self.object_relocs.deinit(self.allocator);
        var function_keys = self.functions.keyIterator();
        while (function_keys.next()) |key| self.allocator.free(key.*);
        self.functions.deinit();
        self.locals.deinit();
        self.local_struct_types.deinit();
        self.local_array_lens.deinit();
        self.local_enum_types.deinit();
        self.reg_plan.deinit();
        self.local_regs.deinit();
        for (self.pending_calls.items) |call| self.allocator.free(call.callee);
        self.pending_calls.deinit(self.allocator);
        for (self.strings.items) |str| self.allocator.free(str.bytes);
        self.strings.deinit(self.allocator);
        self.string_fixups.deinit(self.allocator);
        self.struct_layouts.deinit();
        self.enum_layouts.deinit();
        var fn_decl_keys = self.fn_decls.keyIterator();
        while (fn_decl_keys.next()) |key| self.allocator.free(key.*);
        self.fn_decls.deinit();
        var imported_keys = self.imported_modules.keyIterator();
        while (imported_keys.next()) |key| self.allocator.free(key.*);
        self.imported_modules.deinit();
        var alias_iter = self.module_aliases.iterator();
        while (alias_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.module_aliases.deinit();
        for (self.module_arenas.items) |arena| {
            arena.deinit();
            self.allocator.destroy(arena);
        }
        self.module_arenas.deinit(self.allocator);
        for (self.module_sources.items) |source| self.allocator.free(source);
        self.module_sources.deinit(self.allocator);
        for (self.spawn_thunks.items) |thunk| self.allocator.free(thunk.callee);
        self.spawn_thunks.deinit(self.allocator);
        self.thunk_adr_fixups.deinit(self.allocator);
        self.extern_stub_adrp_fixups.deinit(self.allocator);
        self.owned_heap_locals.deinit(self.allocator);
    }

    fn qualify(self: *Aarch64NativeCodegen, prefix: []const u8, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ prefix, name });
    }

    fn scopedAliasKey(self: *Aarch64NativeCodegen, alias: []const u8) ![]u8 {
        if (self.current_module_prefix) |prefix| return self.qualify(prefix, alias);
        return self.allocator.dupe(u8, alias);
    }

    fn putFunctionDecl(self: *Aarch64NativeCodegen, name: []const u8, decl: *const ast.FnDecl) !void {
        if (self.fn_decls.contains(name)) {
            try self.fn_decls.put(name, decl);
            return;
        }
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.fn_decls.put(owned, decl);
    }

    fn registerModuleAlias(self: *Aarch64NativeCodegen, alias: []const u8, module_key: []const u8) !void {
        const scoped = try self.scopedAliasKey(alias);
        errdefer self.allocator.free(scoped);
        if (self.module_aliases.getPtr(scoped)) |existing| {
            const target = try self.allocator.dupe(u8, module_key);
            self.allocator.free(existing.*);
            existing.* = target;
            self.allocator.free(scoped);
            return;
        }
        const target = try self.allocator.dupe(u8, module_key);
        errdefer self.allocator.free(target);
        try self.module_aliases.put(scoped, target);
    }

    fn handleImport(self: *Aarch64NativeCodegen, decl: *ast.ImportDecl) CodegenError!void {
        var key = std.ArrayList(u8).empty;
        defer key.deinit(self.allocator);
        for (decl.path, 0..) |part, index| {
            if (index != 0) try key.append(self.allocator, '/');
            try key.appendSlice(self.allocator, part);
        }
        const module_key = key.items;
        const alias = decl.alias orelse if (decl.path.len > 0) decl.path[decl.path.len - 1] else return error.ModuleNotFound;
        try self.registerModuleAlias(alias, module_key);
        if (self.imported_modules.contains(module_key)) return;

        const owned_key = try self.allocator.dupe(u8, module_key);
        var key_registered = false;
        errdefer if (!key_registered) self.allocator.free(owned_key);
        try self.imported_modules.put(owned_key, {});
        key_registered = true;

        const root = self.source_root orelse ".";
        const suffix = if (std.mem.endsWith(u8, module_key, ".home") or std.mem.endsWith(u8, module_key, ".hm")) "" else ".home";
        const relative = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ module_key, suffix });
        defer self.allocator.free(relative);
        const src_path = try std.fs.path.join(self.allocator, &.{ root, "src", relative });
        defer self.allocator.free(src_path);
        const direct_path = try std.fs.path.join(self.allocator, &.{ root, relative });
        defer self.allocator.free(direct_path);

        const io = self.io orelse return error.FileSystemAccessDenied;
        const cwd = Io.Dir.cwd();
        // Resolve local imports (`src/<key>.home`, `<key>.home`) and stdlib imports
        // (`import std/http` -> `packages/stdlib/src/http.home`, #799).
        const source = blk: {
            if (cwd.readFileAlloc(io, src_path, self.allocator, std.Io.Limit.limited(10 * 1024 * 1024))) |s| break :blk s else |_| {}
            if (cwd.readFileAlloc(io, direct_path, self.allocator, std.Io.Limit.limited(10 * 1024 * 1024))) |s| break :blk s else |_| {}
            if (std.mem.startsWith(u8, relative, "std/") or std.mem.startsWith(u8, relative, "stdlib/")) {
                const sub = if (std.mem.startsWith(u8, relative, "std/")) relative["std/".len..] else relative["stdlib/".len..];
                const std_cwd = try std.fs.path.join(self.allocator, &.{ "packages", "stdlib", "src", sub });
                defer self.allocator.free(std_cwd);
                if (cwd.readFileAlloc(io, std_cwd, self.allocator, std.Io.Limit.limited(10 * 1024 * 1024))) |s| break :blk s else |_| {}
                const std_root = try std.fs.path.join(self.allocator, &.{ root, "packages", "stdlib", "src", sub });
                defer self.allocator.free(std_root);
                if (cwd.readFileAlloc(io, std_root, self.allocator, std.Io.Limit.limited(10 * 1024 * 1024))) |s| break :blk s else |_| {}
                const std_parent = try std.fs.path.join(self.allocator, &.{ root, "..", "packages", "stdlib", "src", sub });
                defer self.allocator.free(std_parent);
                if (cwd.readFileAlloc(io, std_parent, self.allocator, std.Io.Limit.limited(10 * 1024 * 1024))) |s| break :blk s else |_| {}
            }
            return error.ModuleNotFound;
        };
        var source_registered = false;
        errdefer if (!source_registered) self.allocator.free(source);

        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        var arena_registered = false;
        errdefer if (!arena_registered) self.allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer if (!arena_registered) arena.deinit();
        const module_allocator = arena.allocator();
        const Lexer = @import("lexer").Lexer;
        const Parser = @import("parser").Parser;
        var lexer = Lexer.init(module_allocator, source);
        const tokens = lexer.tokenize() catch return error.ModuleParseFailed;
        var parser = Parser.init(module_allocator, tokens.items) catch return error.ModuleParseFailed;
        defer parser.deinit();
        parser.module_resolver.setSourceRootDirect(root) catch return error.ModuleParseFailed;
        const module = parser.parse() catch return error.ModuleParseFailed;
        if (parser.errors.items.len != 0) return error.ModuleParseFailed;
        try self.module_sources.append(self.allocator, source);
        source_registered = true;
        try self.module_arenas.append(self.allocator, arena);
        arena_registered = true;

        const previous_prefix = self.current_module_prefix;
        self.current_module_prefix = owned_key;
        defer self.current_module_prefix = previous_prefix;

        for (module.statements) |stmt| {
            switch (stmt) {
                .FnDecl => |fn_decl| {
                    const qualified = try self.qualify(owned_key, fn_decl.name);
                    defer self.allocator.free(qualified);
                    if (!fn_decl.is_forward_decl or !self.fn_decls.contains(qualified)) {
                        try self.putFunctionDecl(qualified, fn_decl);
                    }
                },
                else => {},
            }
        }
        // Resolve every nested import before emitting any local function.
        // Home permits declarations before imports, and those declarations
        // must still be able to call a namespace introduced later in the file.
        for (module.statements) |stmt| switch (stmt) {
            .ImportDecl => |import_decl| try self.handleImport(import_decl),
            else => {},
        };
        for (module.statements) |stmt| switch (stmt) {
            .ImportDecl => {},
            else => try self.generateStmt(stmt),
        };
    }

    fn recordLine(self: *Aarch64NativeCodegen, line: usize) !void {
        if (line == 0) return;
        const pos: u64 = self.assembler.getPosition();
        const line_u32: u32 = @intCast(line);
        if (self.line_entries.items.len > 0) {
            const last = self.line_entries.items[self.line_entries.items.len - 1];
            if (last.address_offset == pos) {
                self.line_entries.items[self.line_entries.items.len - 1].line = line_u32;
                return;
            }
            if (last.line == line_u32) return;
        }
        try self.line_entries.append(self.allocator, .{
            .address_offset = pos,
            .line = line_u32,
        });
    }

    fn exprLine(expr: *const ast.Expr) usize {
        return switch (expr.*) {
            .CallExpr => |n| n.node.loc.line,
            .AssignmentExpr => |n| n.node.loc.line,
            .BinaryExpr => |n| n.node.loc.line,
            .UnaryExpr => |n| n.node.loc.line,
            .Identifier => |n| n.node.loc.line,
            .IntegerLiteral => |n| n.node.loc.line,
            .BooleanLiteral => |n| n.node.loc.line,
            .StringLiteral => |n| n.node.loc.line,
            .MemberExpr => |n| n.node.loc.line,
            .IndexExpr => |n| n.node.loc.line,
            .MatchExpr => |n| n.node.loc.line,
            .SpawnExpr => |n| n.node.loc.line,
            else => 0,
        };
    }

    fn emitOsExit(self: *Aarch64NativeCodegen) CodegenError!void {
        switch (self.target.os) {
            .macos => {
                // Call libSystem `_exit(x0)` via GOT stub (or external relocation in --emit=obj)
                // instead of raw `svc #0x80` (#796).
                self.uses_threading = true;
                try self.emitPendingBl("__ext__exit");
            },
            .linux => {
                if (self.emit_object) {
                    self.uses_threading = true;
                    try self.emitPendingBl("__ext__exit");
                } else {
                    try self.assembler.movRegImm64(.x8, 93);
                    try self.assembler.svc(0);
                }
            },
        }
    }

    fn emitOsWrite(self: *Aarch64NativeCodegen) CodegenError!void {
        switch (self.target.os) {
            .macos => {
                // Call libSystem `_write(x0, x1, x2)` via GOT stub (or external relocation in --emit=obj)
                // instead of raw `svc #0x80` (#796).
                self.uses_threading = true;
                try self.emitPendingBl("__ext__write");
            },
            .linux => {
                if (self.emit_object) {
                    self.uses_threading = true;
                    try self.emitPendingBl("__ext__write");
                } else {
                    try self.assembler.movRegImm64(.x8, 64);
                    try self.assembler.svc(0);
                }
            },
        }
    }

    fn emitProgram(self: *Aarch64NativeCodegen) !void {
        // Pass 0: register every StructDecl so frame sizing and member
        // accesses inside function bodies can look layouts up.
        for (self.program.statements) |stmt| {
            switch (stmt) {
                .StructDecl => |decl| try self.struct_layouts.put(decl.name, decl),
                .EnumDecl => |decl| try self.enum_layouts.put(decl.name, decl),
                .FnDecl => |decl| {
                    // A forward declaration (issue #17) must not clobber a
                    // real definition already registered under the name.
                    if (!decl.is_forward_decl or !self.fn_decls.contains(decl.name)) {
                        try self.putFunctionDecl(decl.name, decl);
                    }
                },
                else => {},
            }
        }

        // Load imports before emitting any root function. Import declarations
        // are not required to precede functions in source order, so delaying
        // this until generateStmt would make an earlier function unable to
        // resolve a later module alias.
        for (self.program.statements) |stmt| switch (stmt) {
            .ImportDecl => |import_decl| try self.handleImport(import_decl),
            else => {},
        };

        // Two-pass emission to dodge forward-reference pain: first emit every
        // non-main function (so any `bl foo` from main lands on a known
        // address), then emit main last. Calls between non-main functions or
        // recursive calls still need backpatching, handled below.
        for (self.program.statements) |stmt| {
            switch (stmt) {
                .FnDecl => |func| {
                    if (!std.mem.eql(u8, func.name, "main")) {
                        try self.generateStmt(stmt);
                    }
                },
                .ImportDecl => {},
                else => try self.generateStmt(stmt),
            }
        }
        for (self.program.statements) |stmt| {
            switch (stmt) {
                .FnDecl => |func| {
                    if (std.mem.eql(u8, func.name, "main")) {
                        try self.generateStmt(stmt);
                    }
                },
                else => {},
            }
        }

        // Emit pthread trampolines and (in executable mode) libSystem GOT stubs.
        if (self.uses_threading or self.spawn_thunks.items.len > 0) {
            try self.emitSpawnThunksAndExternStubs(!self.emit_object);
        }

        // Resolve any forward / recursive BL calls now that all addresses
        // are known (including calls into `__ext__*` stubs and spawn thunks).
        for (self.pending_calls.items) |pc| {
            if (self.emit_object) {
                if (externSymbolFromStub(pc.callee, self.target.os == .macos)) |ext_sym| {
                    const owned_sym = try self.allocator.dupe(u8, ext_sym);
                    errdefer self.allocator.free(owned_sym);
                    try self.object_relocs.append(self.allocator, .{
                        .code_offset = @intCast(pc.pos),
                        .symbol = owned_sym,
                    });
                    continue;
                }
            }
            const target = self.functions.get(pc.callee) orelse return error.UndefinedFunction;
            try self.assembler.patchBl(pc.pos, target);
        }

        // Patch ADR fixups targeting spawn thunks.
        for (self.thunk_adr_fixups.items) |tf| {
            const target = self.spawn_thunks.items[tf.thunk_index].code_offset;
            try self.assembler.patchAdr(tf.adr_pos, .x2, target);
        }

        // Append string literals to the code buffer (still inside the
        // __TEXT segment) and patch each ADR fixup with the now-known
        // offset. ADR has a ±1 MiB range — easy reach for the modest
        // programs we currently compile.
        try self.appendStringsAndPatch();

        // Patch ADRP instructions in extern GOT stubs once final code size is known.
        if (!self.emit_object and self.uses_threading and self.extern_stub_adrp_fixups.items.len > 0) {
            const page_size: u64 = 0x4000;
            const code_size_aligned = std.mem.alignForward(u64, self.assembler.code.items.len, page_size);
            const data_vaddr: u64 = 0x100000000 + page_size + code_size_aligned;
            for (self.extern_stub_adrp_fixups.items) |ef| {
                const stub_vaddr: u64 = 0x100000000 + page_size + ef.adrp_pos;
                const page_delta: i32 = @intCast(@as(i64, @intCast(data_vaddr >> 12)) - @as(i64, @intCast(stub_vaddr >> 12)));
                try self.assembler.patchAdrp(ef.adrp_pos, .x16, page_delta);
            }
        }
    }

    pub fn writeExecutable(self: *Aarch64NativeCodegen, path: []const u8) !void {
        self.emit_object = false;
        try self.emitProgram();

        const code = self.assembler.code.items;
        const data: []const u8 = &.{};
        const main_offset = self.functions.get("main") orelse 0;
        const src_name = if (self.source_file) |sf| std.fs.path.basename(sf) else "main.home";
        const comp_dir = self.source_root orelse ".";

        switch (self.target.os) {
            .macos => {
                var writer = macho.MachOWriter.initArm64(self.allocator, code, data);
                writer.io = self.io;
                writer.symbols = self.func_symbols.items;
                writer.line_entries = self.line_entries.items;
                writer.source_file = src_name;
                writer.comp_dir = comp_dir;
                if (self.uses_threading) {
                    writer.imports = &LIBSYSTEM_IMPORTS;
                }
                try writer.writeWithEntryPoint(path, main_offset);
            },
            .linux => {
                var writer = elf.ElfWriter.initArm64(self.allocator, code, data);
                writer.io = self.io;
                writer.symbols = self.func_symbols.items;
                writer.line_entries = self.line_entries.items;
                writer.source_file = src_name;
                writer.comp_dir = comp_dir;
                writer.entry_point = 0x1000 + main_offset;
                try writer.write(path);
            },
        }
    }

    /// Emit a relocatable object file (`MH_OBJECT` on macOS, `ET_REL` on Linux)
    /// for `--emit=obj`, linkable directly with `cc` / `ld` (#796).
    pub fn writeObject(self: *Aarch64NativeCodegen, path: []const u8) !void {
        self.emit_object = true;
        try self.emitProgram();

        const code = self.assembler.code.items;
        const data: []const u8 = &.{};
        const src_name = if (self.source_file) |sf| std.fs.path.basename(sf) else "main.home";
        const comp_dir = self.source_root orelse ".";

        switch (self.target.os) {
            .macos => {
                var writer = macho.MachOWriter.initArm64(self.allocator, code, data);
                writer.io = self.io;
                writer.symbols = self.func_symbols.items;
                writer.line_entries = self.line_entries.items;
                writer.source_file = src_name;
                writer.comp_dir = comp_dir;
                try writer.writeObject(path, self.object_relocs.items);
            },
            .linux => {
                var elf_relocs = std.ArrayList(elf.ElfWriter.ElfReloc).empty;
                defer elf_relocs.deinit(self.allocator);
                for (self.object_relocs.items) |r| {
                    // Strip leading macOS Mach-O `_` prefix for Linux ELF symbols.
                    const sym_name = if (r.symbol.len > 1 and r.symbol[0] == '_') r.symbol[1..] else r.symbol;
                    try elf_relocs.append(self.allocator, .{
                        .offset = r.code_offset,
                        .symbol = sym_name,
                        .r_type = 283, // R_AARCH64_CALL26
                        .addend = 0,
                    });
                }
                var writer = elf.ElfWriter.initArm64(self.allocator, code, data);
                writer.io = self.io;
                writer.symbols = self.func_symbols.items;
                writer.line_entries = self.line_entries.items;
                writer.source_file = src_name;
                writer.comp_dir = comp_dir;
                try writer.writeObjectWithRelocs(path, elf_relocs.items);
            },
        }
    }

    fn generateStmt(self: *Aarch64NativeCodegen, stmt: ast.Stmt) CodegenError!void {
        switch (stmt) {
            .FnDecl => |func| {
                // Forward declarations (issue #17) bind the name only —
                // emitting them would duplicate the later definition's symbol.
                if (!func.is_forward_decl) try self.generateFnDecl(func);
            },
            .ImportDecl => |decl| try self.handleImport(decl),
            .StructDecl => {}, // registered in emitProgram's pass 0
            .EnumDecl => {}, // registered in emitProgram's pass 0
            .LetDecl => |decl| {
                try self.recordLine(decl.node.loc.line);
                try self.generateLetDecl(decl);
            },
            .IfStmt => |if_stmt| {
                try self.recordLine(if_stmt.node.loc.line);
                try self.generateIfStmt(if_stmt);
            },
            .WhileStmt => |while_stmt| {
                try self.recordLine(while_stmt.node.loc.line);
                try self.generateWhileStmt(while_stmt);
            },
            .ReturnStmt => |ret| {
                try self.recordLine(ret.node.loc.line);
                try self.generateReturn(ret);
            },
            .AssertStmt => |as| {
                try self.recordLine(as.node.loc.line);
                try self.emitAssertCond(as.condition);
            },
            .ExprStmt => |expr| {
                try self.recordLine(exprLine(expr));
                if (expr.* == .AssignmentExpr) {
                    try self.generateAssignmentOpts(expr.AssignmentExpr, false);
                } else {
                    try self.generateExpr(expr);
                }
            },
            else => return error.NotImplemented,
        }
    }

    const CALLEE_REGS = [_]arm64.Assembler.Register{
        .x19, .x20, .x21, .x22, .x23, .x24, .x25, .x26, .x27, .x28,
    };

    fn exprMayAssign(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .IntegerLiteral, .FloatLiteral, .StringLiteral, .CharLiteral, .BooleanLiteral, .NullLiteral, .Identifier => false,
            .BinaryExpr => |b| exprMayAssign(b.left) or exprMayAssign(b.right),
            .UnaryExpr => |u| exprMayAssign(u.operand),
            .CallExpr => |c| blk: {
                if (exprMayAssign(c.callee)) break :blk true;
                for (c.args) |a| if (exprMayAssign(a)) break :blk true;
                break :blk false;
            },
            .StaticCallExpr => |sc| blk: {
                for (sc.args) |a| if (exprMayAssign(a)) break :blk true;
                break :blk false;
            },
            .IndexExpr => |ix| exprMayAssign(ix.array) or exprMayAssign(ix.index),
            .MemberExpr => |m| exprMayAssign(m.object),
            .IfExpr => |ie| exprMayAssign(ie.condition) or exprMayAssign(ie.then_branch) or exprMayAssign(ie.else_branch),
            .TernaryExpr => |te| exprMayAssign(te.condition) or exprMayAssign(te.true_val) or exprMayAssign(te.false_val),
            .NullCoalesceExpr => |nc| exprMayAssign(nc.left) or exprMayAssign(nc.right),
            .ElvisExpr => |ee| exprMayAssign(ee.left) or exprMayAssign(ee.right),
            .PipeExpr => |pe| exprMayAssign(pe.left) or exprMayAssign(pe.right),
            .SafeNavExpr => |sn| exprMayAssign(sn.object),
            .SafeIndexExpr => |si| exprMayAssign(si.object) or exprMayAssign(si.index),
            .RangeExpr => |re| exprMayAssign(re.start) or exprMayAssign(re.end) or (if (re.step) |s| exprMayAssign(s) else false),
            .SliceExpr => |se| exprMayAssign(se.array) or (if (se.start) |s| exprMayAssign(s) else false) or (if (se.end) |e| exprMayAssign(e) else false),
            .TypeCastExpr => |tc| exprMayAssign(tc.value),
            .IsExpr => |ie| exprMayAssign(ie.value),
            .TryExpr => |te| exprMayAssign(te.operand) or (if (te.else_branch) |eb| exprMayAssign(eb) else false),
            .ArrayLiteral => |arr| blk: {
                for (arr.elements) |el| if (exprMayAssign(el)) break :blk true;
                break :blk false;
            },
            .TupleExpr => |tup| blk: {
                for (tup.elements) |el| if (exprMayAssign(el)) break :blk true;
                break :blk false;
            },
            .StructLiteral => |sl| blk: {
                for (sl.fields) |f| if (exprMayAssign(f.value)) break :blk true;
                break :blk false;
            },
            // Fail closed for BlockExpr, MatchExpr, AssignmentExpr, ClosureExpr, and any unhandled variants.
            else => true,
        };
    }

    fn lookupLocalReg(self: *const Aarch64NativeCodegen, name: []const u8) ?arm64.Assembler.Register {
        if (self.locals.contains(name)) return null;
        return self.local_regs.get(name);
    }

    fn countDeclsInBlock(block: *const ast.BlockStmt, counts: *std.StringHashMap(u32)) !void {
        for (block.statements) |stmt| {
            switch (stmt) {
                .LetDecl => |decl| {
                    const gop = try counts.getOrPut(decl.name);
                    gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
                },
                .IfStmt => |if_stmt| {
                    try countDeclsInBlock(if_stmt.then_block, counts);
                    if (if_stmt.else_block) |eb| try countDeclsInBlock(eb, counts);
                },
                .WhileStmt => |while_stmt| {
                    try countDeclsInBlock(while_stmt.body, counts);
                },
                else => {},
            }
        }
    }

    fn isPromotableLetDecl(self: *Aarch64NativeCodegen, decl: *const ast.LetDecl) bool {
        if (decl.is_static) return false;
        const val = decl.value orelse return false;
        if (val.* == .NullLiteral and val.NullLiteral.isUndefined()) return false;
        if (val.* == .StructLiteral or val.* == .ArrayLiteral) return false;
        if (decl.type_name) |tn| {
            if (fixedArrayLength(tn) != null) return false;
            if (self.struct_layouts.contains(tn)) return false;
            if (self.enum_layouts.contains(tn)) return false;
        }
        if (matchEnumConstruction(val, &self.enum_layouts) != null) return false;
        if (val.* == .CallExpr) {
            if (isHeapAllocExpr(val)) return false;
            const cn = switch (val.CallExpr.callee.*) {
                .Identifier => |id| id.name,
                else => null,
            };
            if (cn) |name| {
                if (self.fn_decls.get(name)) |fdecl| {
                    if (self.fnReturnsPayloadEnum(fdecl)) return false;
                }
            }
        }
        return true;
    }

    fn planRegsInBlock(self: *Aarch64NativeCodegen, block: *const ast.BlockStmt, counts: *const std.StringHashMap(u32), next_reg: *u8) !void {
        for (block.statements) |stmt| {
            if (next_reg.* >= CALLEE_REGS.len) return;
            switch (stmt) {
                .LetDecl => |decl| {
                    if ((counts.get(decl.name) orelse 0) == 1 and self.isPromotableLetDecl(decl)) {
                        try self.reg_plan.put(decl.name, CALLEE_REGS[next_reg.*]);
                        next_reg.* += 1;
                    }
                },
                .IfStmt => |if_stmt| {
                    try self.planRegsInBlock(if_stmt.then_block, counts, next_reg);
                    if (if_stmt.else_block) |eb| try self.planRegsInBlock(eb, counts, next_reg);
                },
                .WhileStmt => |while_stmt| {
                    try self.planRegsInBlock(while_stmt.body, counts, next_reg);
                },
                else => {},
            }
        }
    }

    fn planFunctionRegs(self: *Aarch64NativeCodegen, func: *const ast.FnDecl) !void {
        self.reg_plan.clearRetainingCapacity();
        self.local_regs.clearRetainingCapacity();
        self.saved_callee_count = 0;

        var counts = std.StringHashMap(u32).init(self.allocator);
        defer counts.deinit();

        for (func.params) |param| {
            const gop = try counts.getOrPut(param.name);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }
        try countDeclsInBlock(func.body, &counts);

        var next_reg: u8 = 0;
        for (func.params) |param| {
            if (next_reg >= CALLEE_REGS.len) break;
            if (self.paramSlotCount(param) != 1) continue;
            if (self.enum_layouts.contains(param.type_name)) continue;
            if (self.struct_layouts.contains(param.type_name)) continue;
            if ((counts.get(param.name) orelse 0) == 1) {
                try self.reg_plan.put(param.name, CALLEE_REGS[next_reg]);
                next_reg += 1;
            }
        }
        try self.planRegsInBlock(func.body, &counts, &next_reg);
        self.saved_callee_count = next_reg;
    }

    fn emitCalleeRestoreAndEpilogue(self: *Aarch64NativeCodegen) CodegenError!void {
        if (self.frame_size > 0) {
            try self.assembler.addRegImm(.sp, .sp, @intCast(self.frame_size));
        }
        const pairs: u8 = (self.saved_callee_count + 1) / 2;
        var p: u8 = pairs;
        while (p > 0) {
            p -= 1;
            try self.assembler.ldpPostIndex(CALLEE_REGS[p * 2], CALLEE_REGS[p * 2 + 1], .sp, 16);
        }
        try self.assembler.functionEpilogue();
    }

    const CondBranch = struct { pos: usize, cond: arm64.Assembler.Cond };

    fn emitCondBranch(
        self: *Aarch64NativeCodegen,
        cond_expr: *ast.Expr,
        branch_on_true: bool,
        target_pos: ?usize,
    ) CodegenError!CondBranch {
        if (cond_expr.* == .BinaryExpr) {
            const bin = cond_expr.BinaryExpr;
            const cond_opt: ?arm64.Assembler.Cond = if (branch_on_true) switch (bin.op) {
                .Equal => .eq,
                .NotEqual => .ne,
                .Less => .lt,
                .LessEq => .le,
                .Greater => .gt,
                .GreaterEq => .ge,
                else => null,
            } else switch (bin.op) {
                .Equal => .ne,
                .NotEqual => .eq,
                .Less => .ge,
                .LessEq => .gt,
                .Greater => .le,
                .GreaterEq => .lt,
                else => null,
            };
            if (cond_opt) |cc| {
                // Direct register-resident LHS compare: zero loads, zero moves!
                const lhs_reg: ?arm64.Assembler.Register = if (bin.left.* == .Identifier)
                    self.lookupLocalReg(bin.left.Identifier.name)
                else
                    null;
                if (lhs_reg) |lr| {
                    if (tryExtractSmallImm12(bin.right)) |imm| {
                        try self.assembler.cmpRegImm(lr, imm);
                    } else if (bin.right.* == .Identifier and self.lookupLocalReg(bin.right.Identifier.name) != null) {
                        try self.assembler.cmpRegReg(lr, self.lookupLocalReg(bin.right.Identifier.name).?);
                    } else if (isLeafExpr(bin.right)) {
                        try self.loadLeafIntoReg(bin.right, .x1);
                        try self.assembler.cmpRegReg(lr, .x1);
                    } else if (!exprMayAssign(bin.right)) {
                        try self.generateExpr(bin.right);
                        try self.assembler.cmpRegReg(lr, .x0);
                    } else {
                        try self.assembler.pushReg(lr);
                        self.stack_delta += 16;
                        try self.generateExpr(bin.right);
                        try self.assembler.popReg(.x1);
                        self.stack_delta -= 16;
                        try self.assembler.cmpRegReg(.x1, .x0);
                    }
                } else if (tryExtractSmallImm12(bin.right)) |imm| {
                    try self.generateExpr(bin.left);
                    try self.assembler.cmpRegImm(.x0, imm);
                } else if (bin.right.* == .Identifier and self.lookupLocalReg(bin.right.Identifier.name) != null) {
                    try self.generateExpr(bin.left);
                    try self.assembler.cmpRegReg(.x0, self.lookupLocalReg(bin.right.Identifier.name).?);
                } else if (isLeafExpr(bin.right)) {
                    try self.generateExpr(bin.left);
                    try self.loadLeafIntoReg(bin.right, .x1);
                    try self.assembler.cmpRegReg(.x0, .x1);
                } else {
                    try self.generateExpr(bin.left);
                    try self.assembler.pushReg(.x0);
                    self.stack_delta += 16;
                    try self.generateExpr(bin.right);
                    try self.assembler.popReg(.x1);
                    self.stack_delta -= 16;
                    try self.assembler.cmpRegReg(.x1, .x0);
                }
                const branch_pos = self.assembler.getPosition();
                const off: i32 = if (target_pos) |tp|
                    @as(i32, @intCast(tp)) - @as(i32, @intCast(branch_pos))
                else
                    0;
                try self.assembler.bcond(cc, off);
                return .{ .pos = branch_pos, .cond = cc };
            }
        }
        const cond_reg: arm64.Assembler.Register = if (cond_expr.* == .Identifier and self.lookupLocalReg(cond_expr.Identifier.name) != null)
            self.lookupLocalReg(cond_expr.Identifier.name).?
        else blk: {
            try self.generateExpr(cond_expr);
            break :blk .x0;
        };
        try self.assembler.cmpRegImm(cond_reg, 0);
        const cc: arm64.Assembler.Cond = if (branch_on_true) .ne else .eq;
        const branch_pos = self.assembler.getPosition();
        const off: i32 = if (target_pos) |tp|
            @as(i32, @intCast(tp)) - @as(i32, @intCast(branch_pos))
        else
            0;
        try self.assembler.bcond(cc, off);
        return .{ .pos = branch_pos, .cond = cc };
    }

    fn emitBranchIfFalse(self: *Aarch64NativeCodegen, cond_expr: *ast.Expr) CodegenError!CondBranch {
        return self.emitCondBranch(cond_expr, false, null);
    }

    fn generateWhileStmt(self: *Aarch64NativeCodegen, while_stmt: *ast.WhileStmt) CodegenError!void {
        // Bottom-tested loop layout (1 branch per iteration instead of 2):
        //                b cond_check
        //   body_top:    <body>
        //                <continue-expr>        ; only if present
        //   cond_check:  fused cmp + b.<true> body_top
        const entry_jump_pos = self.assembler.getPosition();
        try self.assembler.b(0); // placeholder -> cond_check

        const body_top = self.assembler.getPosition();

        const heap_mark = self.owned_heap_locals.items.len;
        for (while_stmt.body.statements) |stmt| {
            try self.generateStmt(stmt);
        }
        // Automatically free any heap locals owned by this loop iteration before looping.
        try self.emitDropHeapLocals(heap_mark, null);
        self.owned_heap_locals.items.len = heap_mark;

        // Zig-style continue-expression: `while (cond) : (cexpr) { body }`
        if (while_stmt.continue_expr) |cexpr| {
            if (cexpr.* == .AssignmentExpr) {
                try self.generateAssignmentOpts(cexpr.AssignmentExpr, false);
            } else {
                try self.generateExpr(cexpr);
            }
        }

        // Patch entry jump to land right at the condition check.
        const cond_pos = self.assembler.getPosition();
        try self.assembler.patchB(entry_jump_pos, cond_pos);

        // Emit condition and branch back to body_top while true.
        _ = try self.emitCondBranch(while_stmt.condition, true, body_top);
    }

    fn generateIfStmt(self: *Aarch64NativeCodegen, if_stmt: *ast.IfStmt) CodegenError!void {
        const skip_then = try self.emitBranchIfFalse(if_stmt.condition);

        // Then block.
        const then_heap_mark = self.owned_heap_locals.items.len;
        for (if_stmt.then_block.statements) |stmt| {
            try self.generateStmt(stmt);
        }
        try self.emitDropHeapLocals(then_heap_mark, null);
        self.owned_heap_locals.items.len = then_heap_mark;

        if (if_stmt.else_block) |else_block| {
            // After the then block, branch unconditionally over the else block.
            const skip_else_pos = self.assembler.getPosition();
            try self.assembler.b(0); // placeholder

            // Patch the conditional skip to land here (start of else).
            try self.assembler.patchBcond(skip_then.pos, skip_then.cond, self.assembler.getPosition());

            const else_heap_mark = self.owned_heap_locals.items.len;
            for (else_block.statements) |stmt| {
                try self.generateStmt(stmt);
            }
            try self.emitDropHeapLocals(else_heap_mark, null);
            self.owned_heap_locals.items.len = else_heap_mark;

            // Patch the unconditional jump to land after the else block.
            try self.assembler.patchB(skip_else_pos, self.assembler.getPosition());
        } else {
            // No else: conditional skip lands here (just past the then block).
            try self.assembler.patchBcond(skip_then.pos, skip_then.cond, self.assembler.getPosition());
        }
    }

    fn generateFnDecl(self: *Aarch64NativeCodegen, func: *ast.FnDecl) CodegenError!void {
        const qualified = if (self.current_module_prefix) |prefix| try self.qualify(prefix, func.name) else null;
        defer if (qualified) |name| self.allocator.free(name);
        const effective_name = qualified orelse func.name;
        // Compute per-param register/slot counts up front so we can validate
        // the AAPCS64 budget (8 regs total) before emitting any code.
        var total_param_regs: u32 = 0;
        var total_param_slots: u32 = 0;
        for (func.params) |param| {
            const sc = self.paramSlotCount(param);
            total_param_regs += sc;
            total_param_slots += sc;
        }
        if (total_param_regs > 8) return error.TooManyArguments;

        const offset = self.assembler.getPosition();
        if (!self.functions.contains(effective_name)) {
            const owned = try self.allocator.dupe(u8, effective_name);
            errdefer self.allocator.free(owned);
            try self.functions.put(owned, offset);
        }

        const prev_name = self.current_function_name;
        self.current_function_name = effective_name;
        defer self.current_function_name = prev_name;

        // Reset per-function state.
        self.locals.clearRetainingCapacity();
        self.local_struct_types.clearRetainingCapacity();
        self.local_array_lens.clearRetainingCapacity();
        self.local_enum_types.clearRetainingCapacity();
        self.stack_delta = 0;
        self.next_slot = 0;

        // Plan callee-saved register promotion (x19..x28) for up to 10 scalar
        // params/locals before sizing the stack frame so pure-register functions
        // avoid allocating stack slots altogether.
        try self.planFunctionRegs(func);

        // Pre-pass: total slot count = parameter slots + reachable `let` slots
        // (including 2-slot payload-enum call results and nested MatchExpr bindings)
        // minus scalars promoted to callee-saved registers.
        const let_slot_count: u32 = countSlotsInBlock(func.body, &self.struct_layouts, &self.enum_layouts, &self.fn_decls);
        const total_slots: u32 = total_param_slots + let_slot_count;
        const promoted: u32 = self.saved_callee_count;
        const stack_slots: u32 = if (total_slots > promoted) total_slots - promoted else 0;
        const raw_frame: u32 = stack_slots * 8;
        self.frame_size = std.mem.alignForward(u32, raw_frame, 16);
        if (self.frame_size > 4095) return error.FrameTooLarge; // single ADD/SUB imm12

        // Record DWARF line entry for the function's declaration line at entry.
        try self.recordLine(func.node.loc.line);

        // Prologue: save FP/LR, then any callee-saved x19..x28 pairs we use,
        // then carve the local stack frame (if any).
        try self.assembler.functionPrologue();
        const save_pairs: u8 = (self.saved_callee_count + 1) / 2;
        var sp_i: u8 = 0;
        while (sp_i < save_pairs) : (sp_i += 1) {
            try self.assembler.stpPreIndex(CALLEE_REGS[sp_i * 2], CALLEE_REGS[sp_i * 2 + 1], .sp, -16);
        }
        if (self.frame_size > 0) {
            try self.assembler.subRegImm(.sp, .sp, @intCast(self.frame_size));
        }

        // Move promoted scalar params into their callee-saved registers, and
        // spill remaining params into local stack slots.
        var reg_idx: u32 = 0;
        var slot_off: u32 = 0;
        for (func.params) |param| {
            const sc = self.paramSlotCount(param);
            if (sc == 1) {
                if (self.reg_plan.get(param.name)) |dest_reg| {
                    try self.local_regs.put(param.name, dest_reg);
                    try self.assembler.movRegReg(dest_reg, argRegister(reg_idx));
                    reg_idx += 1;
                    continue;
                }
            }
            try self.locals.put(param.name, slot_off);
            try self.assembler.strRegMem(argRegister(reg_idx), .sp, @intCast(slot_off));
            if (sc == 2) {
                try self.assembler.strRegMem(argRegister(reg_idx + 1), .sp, @intCast(slot_off + 8));
                if (self.enum_layouts.get(param.type_name)) |edecl| {
                    try self.local_enum_types.put(param.name, edecl.name);
                }
            } else if (self.enum_layouts.get(param.type_name)) |edecl| {
                // Bare-tag enum param — single-slot, but still record type
                // so match-on-Identifier can see it.
                try self.local_enum_types.put(param.name, edecl.name);
            }
            reg_idx += sc;
            slot_off += sc * 8;
            self.next_slot = slot_off;
        }

        self.owned_heap_locals.clearRetainingCapacity();
        // Enforce runtime `requires` preconditions on function entry before running body.
        for (func.requires_clauses) |clause| {
            try self.emitAssertCond(clause.condition);
        }
        for (func.body.statements) |stmt| {
            try self.generateStmt(stmt);
        }
        try self.emitDropHeapLocals(0, null);
        self.owned_heap_locals.clearRetainingCapacity();

        // Implicit return-0 / fall-through-ret at the end of the function so
        // bodies that don't end in an explicit `return` still exit cleanly
        // (otherwise control would walk past the function into whatever
        // bytes follow — strings, the next function, etc.).
        const is_main = std.mem.eql(u8, effective_name, "main");
        if (is_main and !self.emit_object) {
            try self.assembler.movRegImm64(.x0, 0);
            try self.emitOsExit();
        } else {
            if (is_main) {
                try self.assembler.movRegImm64(.x0, 0);
            }
            try self.emitCalleeRestoreAndEpilogue();
        }

        const end_offset = self.assembler.getPosition();
        const sym_name = try self.allocator.dupe(u8, effective_name);
        errdefer self.allocator.free(sym_name);
        try self.func_symbols.append(self.allocator, .{
            .name = sym_name,
            .code_offset = offset,
            .code_size = end_offset - offset,
            .decl_line = @intCast(@max(func.node.loc.line, 1)),
        });
    }

    fn generateLetDecl(self: *Aarch64NativeCodegen, decl: *ast.LetDecl) CodegenError!void {
        if (decl.is_static) return error.NotImplemented;

        const uninitialized = if (decl.value) |value|
            value.* == .NullLiteral and value.NullLiteral.isUndefined()
        else
            true;
        if (uninitialized) {
            const type_name = decl.type_name orelse return error.NotImplemented;
            const slot_count = declaredTypeSlotCount(type_name, &self.struct_layouts, &self.enum_layouts);
            const bytes = std.math.mul(u32, @intCast(slot_count), 8) catch return error.FrameTooLarge;
            const new_next = std.math.add(u32, self.next_slot, bytes) catch return error.FrameTooLarge;
            if (new_next > self.frame_size) return error.FrameTooLarge;
            const base_slot = self.next_slot;
            self.next_slot = new_next;
            try self.locals.put(decl.name, base_slot);
            if (fixedArrayLength(type_name)) |len| {
                try self.local_array_lens.put(decl.name, len);
            } else if (self.struct_layouts.contains(type_name)) {
                try self.local_struct_types.put(decl.name, type_name);
            } else if (self.enum_layouts.get(type_name)) |edecl| {
                try self.local_enum_types.put(decl.name, edecl.name);
            }
            return;
        }

        // Struct-typed initializer: allocate N consecutive slots and write
        // each field into its own slot.
        if (decl.value) |value| {
            if (value.* == .StructLiteral) {
                return self.generateLetStruct(decl.name, value.StructLiteral);
            }
            if (value.* == .ArrayLiteral) {
                return self.generateLetArray(decl.name, value.ArrayLiteral);
            }
            // Enum construction: `let o = Option.Some(42)` or `let c = Color.Red`.
            // Bare-tag enums fall through to the scalar path (M10a) — the
            // MemberExpr returns the tag in x0 and we store one slot. Payload-
            // bearing enums need two slots and a dedicated builder.
            if (matchEnumConstruction(value, &self.enum_layouts)) |edecl| {
                if (enumIsPayloadBearing(edecl)) {
                    return self.generateLetEnumPayload(decl.name, value, edecl);
                }
                // Bare-tag: still record the local as enum-typed so later
                // match-on-Identifier can dispatch correctly.
                try self.generateExpr(value); // tag → x0
                const slot = self.next_slot;
                self.next_slot += 8;
                try self.locals.put(decl.name, slot);
                try self.local_enum_types.put(decl.name, edecl.name);
                try self.assembler.strRegMem(.x0, .sp, @intCast(slot));
                return;
            }
            // Call to a function returning a payload-bearing enum
            // (`let r = divide(a, b)` where `divide` returns Result).
            if (value.* == .CallExpr) {
                const cn = switch (value.CallExpr.callee.*) {
                    .Identifier => |id| id.name,
                    else => null,
                };
                if (cn) |name| {
                    if (self.fn_decls.get(name)) |fdecl| {
                        if (self.fnReturnsPayloadEnum(fdecl)) {
                            const rt = fdecl.return_type.?;
                            const edecl = self.enum_layouts.get(rt).?;
                            const slot = self.next_slot;
                            if (slot + 16 > self.frame_size) return error.FrameTooLarge;
                            self.next_slot += 16;
                            try self.locals.put(decl.name, slot);
                            try self.local_enum_types.put(decl.name, edecl.name);
                            try self.generateCallExpr(value.CallExpr); // x0=tag, x1=payload
                            try self.assembler.strRegMem(.x0, .sp, @intCast(slot));
                            try self.assembler.strRegMem(.x1, .sp, @intCast(slot + 8));
                            return;
                        }
                    }
                }
            }
        }

        // Scalar path.
        if (self.reg_plan.get(decl.name)) |dest_reg| {
            if (isLeafExpr(decl.value.?)) {
                try self.loadLeafIntoReg(decl.value.?, dest_reg);
            } else {
                try self.generateExpr(decl.value.?);
                try self.assembler.movRegReg(dest_reg, .x0);
            }
            if (!isHeapAllocExpr(decl.value.?)) {
                try self.emitNullEscapedHeapRefsInExpr(decl.value.?);
            }
            try self.local_regs.put(decl.name, dest_reg);
            return;
        }

        try self.generateExpr(decl.value.?);

        const slot = self.next_slot;
        if (slot + 8 > self.frame_size) return error.FrameTooLarge;
        self.next_slot += 8;
        try self.locals.put(decl.name, slot);

        // delta is 0 here — top-level statement, no expr in flight.
        try self.assembler.strRegMem(.x0, .sp, @intCast(slot));

        // Track heap allocations (`let p = alloc(...)` / `heap_alloc(...)`) using a
        // dedicated runtime ownership slot so conditional frees, reassignments, and
        // moves/escapes are tracked accurately across branches without UAF or leaks.
        if (isHeapAllocExpr(decl.value.?)) {
            const drop_slot = self.next_slot;
            if (drop_slot + 8 > self.frame_size) return error.FrameTooLarge;
            self.next_slot += 8;
            try self.assembler.strRegMem(.x0, .sp, @intCast(drop_slot));
            try self.owned_heap_locals.append(self.allocator, .{
                .name = decl.name,
                .drop_slot = drop_slot,
            });
        } else {
            // Aliasing/moving an owned heap local into this new binding transfers
            // responsibility out of the original local's auto-drop slot.
            try self.emitNullEscapedHeapRefsInExpr(decl.value.?);
        }
    }

    /// Lay down a payload-bearing enum value into a fresh 16-byte local
    /// slot pair: `[tag][payload]`. `value` is either `EnumName.Variant`
    /// (no payload) or `EnumName.Variant(arg)` (one payload arg).
    fn generateLetEnumPayload(
        self: *Aarch64NativeCodegen,
        name: []const u8,
        value: *ast.Expr,
        edecl: *const ast.EnumDecl,
    ) CodegenError!void {
        const member: *ast.MemberExpr = switch (value.*) {
            .MemberExpr => |m| m,
            .CallExpr => |c| switch (c.callee.*) {
                .MemberExpr => |m| m,
                else => return error.InvalidCallTarget,
            },
            else => return error.InvalidCallTarget,
        };
        const tag = variantIndex(edecl, member.member) orelse return error.UndefinedField;

        // Reserve the slots up front; record the local. Slot order is
        // [base+0]=tag, [base+8]=payload.
        const slot = self.next_slot;
        self.next_slot += 16;
        try self.locals.put(name, slot);
        try self.local_enum_types.put(name, edecl.name);

        // Evaluate payload (if any) into x0 first — it might read other
        // locals. Then write tag and payload to their slots.
        var has_payload: bool = false;
        if (value.* == .CallExpr) {
            const call = value.CallExpr;
            if (call.args.len > 1 or call.named_args.len != 0) return error.NotImplemented;
            if (call.args.len == 1) {
                try self.generateExpr(call.args[0]);
                try self.emitNullEscapedHeapRefsInExpr(call.args[0]);
                has_payload = true;
            }
        }

        if (has_payload) {
            // Stash payload while we materialize the tag. delta isn't
            // used (top-level stmt, delta=0), but be explicit.
            try self.assembler.strRegMem(.x0, .sp, @intCast(slot + 8));
        } else {
            try self.assembler.movRegImm64(.x0, 0);
            try self.assembler.strRegMem(.x0, .sp, @intCast(slot + 8));
        }

        try self.assembler.movRegImm64(.x1, tag);
        try self.assembler.strRegMem(.x1, .sp, @intCast(slot));
    }

    fn generateLetStruct(self: *Aarch64NativeCodegen, name: []const u8, lit: *const ast.StructLiteralExpr) CodegenError!void {
        const sdecl = self.struct_layouts.get(lit.type_name) orelse return error.UndefinedStruct;

        const base_slot = self.next_slot;
        const field_count: u32 = @intCast(sdecl.fields.len);
        self.next_slot += field_count * 8;
        try self.locals.put(name, base_slot);
        try self.local_struct_types.put(name, lit.type_name);

        // Write each field. Each FieldInit's name has to map to one of the
        // declared fields; we look up the offset from the StructDecl and
        // emit a store. Order of evaluation follows source order.
        for (lit.fields) |field| {
            try self.generateExpr(field.value); // x0 = field value
            const offset = fieldOffset(sdecl, field.name) orelse return error.UndefinedField;
            try self.assembler.strRegMem(.x0, .sp, @intCast(base_slot + offset));
            try self.emitNullEscapedHeapRefsInExpr(field.value);
        }
    }

    fn generateLetArray(self: *Aarch64NativeCodegen, name: []const u8, lit: *const ast.ArrayLiteral) CodegenError!void {
        const len: u32 = @intCast(lit.elements.len);
        const base_slot = self.next_slot;
        self.next_slot += len * 8;
        try self.locals.put(name, base_slot);
        try self.local_array_lens.put(name, len);

        // Store each element at base + i*8.
        for (lit.elements, 0..) |elem, i| {
            try self.generateExpr(elem); // x0 = element value
            const off: u32 = base_slot + @as(u32, @intCast(i)) * 8;
            try self.assembler.strRegMem(.x0, .sp, @intCast(off));
            try self.emitNullEscapedHeapRefsInExpr(elem);
        }
    }

    fn generateReturn(self: *Aarch64NativeCodegen, ret: *ast.ReturnStmt) CodegenError!void {
        // If the current function returns a payload-bearing enum, we must
        // produce tag in x0 *and* payload in x1 — generateExprEnumAware
        // does both. Scalar returns stay in x0.
        const returns_enum = blk: {
            const name = self.current_function_name orelse break :blk false;
            const fdecl = self.fn_decls.get(name) orelse break :blk false;
            break :blk self.fnReturnsPayloadEnum(fdecl);
        };

        if (ret.value) |value| {
            if (returns_enum) {
                _ = try self.generateExprEnumAware(value);
            } else {
                try self.generateExpr(value);
            }
            // Any owned heap local referenced by the returned expression escapes;
            // null its runtime drop slot so emitDropHeapLocals does not UAF it.
            try self.emitNullEscapedHeapRefsInExpr(value);
        } else {
            try self.assembler.movRegImm64(.x0, 0);
        }

        // Drop all remaining owned heap locals in reverse order; escaped or
        // already-freed locals have NULL in their drop slot (`free(NULL)` is a no-op).
        if (self.hasUnfreedHeapLocals(0, null)) {
            if (returns_enum) {
                // Preserve both x0 (enum tag) and x1 (enum payload) across heap drops!
                try self.assembler.stpPreIndex(.x0, .x1, .sp, -16);
                self.stack_delta += 16;
                try self.emitDropHeapLocals(0, null);
                try self.assembler.ldpPostIndex(.x0, .x1, .sp, 16);
                self.stack_delta -= 16;
            } else {
                try self.assembler.pushReg(.x0);
                self.stack_delta += 16;
                try self.emitDropHeapLocals(0, null);
                try self.assembler.popReg(.x0);
                self.stack_delta -= 16;
            }
        }

        const is_main = if (self.current_function_name) |name|
            std.mem.eql(u8, name, "main")
        else
            false;

        if (is_main and !self.emit_object) {
            // x0 already holds the exit code; call OS exit (libSystem `_exit` on macOS).
            try self.emitOsExit();
        } else {
            // Tear down locals frame + callee-saved regs, then standard epilogue.
            try self.emitCalleeRestoreAndEpilogue();
        }
    }

    fn generateExpr(self: *Aarch64NativeCodegen, expr: *ast.Expr) CodegenError!void {
        switch (expr.*) {
            .IntegerLiteral => |lit| {
                if (lit.value > std.math.maxInt(i64) or lit.value < std.math.minInt(i64)) {
                    return error.IntegerLiteralOutOfRange;
                }
                const v: i64 = @intCast(lit.value);
                try self.assembler.movRegImm64(.x0, v);
            },
            .BooleanLiteral => |lit| {
                try self.assembler.movRegImm64(.x0, if (lit.value) 1 else 0);
            },
            .UnaryExpr => |unary| {
                try self.generateExpr(unary.operand);
                switch (unary.op) {
                    .Neg => try self.assembler.negReg(.x0, .x0),
                    .Not => {
                        try self.assembler.cmpRegImm(.x0, 0);
                        try self.assembler.cset(.x0, .eq);
                    },
                    else => return error.NotImplemented,
                }
            },
            .NullLiteral => |literal| {
                if (literal.isUndefined()) return error.UndefinedHasNoRuntimeValue;
                try self.assembler.movRegImm64(.x0, 0);
            },
            .ComptimeExpr => |comptime_expr| {
                const store = self.comptime_store orelse return error.NotImplemented;
                const value = store.get(comptime_expr.expression) orelse return error.NotImplemented;
                switch (value) {
                    .int => |int_value| {
                        if (int_value > std.math.maxInt(i64) or int_value < std.math.minInt(i64)) {
                            return error.IntegerLiteralOutOfRange;
                        }
                        try self.assembler.movRegImm64(.x0, @intCast(int_value));
                    },
                    .bool => |bool_value| try self.assembler.movRegImm64(.x0, if (bool_value) 1 else 0),
                    else => return error.NotImplemented,
                }
            },
            .Identifier => |ident| {
                if (self.locals.get(ident.name)) |base| {
                    const offset: u32 = base + self.stack_delta;
                    try self.assembler.ldrRegMem(.x0, .sp, @intCast(offset));
                } else if (self.local_regs.get(ident.name)) |reg| {
                    try self.assembler.movRegReg(.x0, reg);
                } else {
                    return error.UndefinedIdentifier;
                }
            },
            .BinaryExpr => |bin| try self.generateBinaryExpr(bin),
            .AssignmentExpr => |assign| try self.generateAssignment(assign),
            .CallExpr => |call| try self.generateCallExpr(call),
            .MemberExpr => |member| try self.generateMemberRead(member),
            .IndexExpr => |idx| try self.generateIndexRead(idx),
            .MatchExpr => |match| try self.generateMatchExpr(match),
            .SpawnExpr => |sp| try self.generateSpawnExpr(sp),
            .AwaitExpr => |aw| try self.generateExpr(aw.expression),
            else => return error.NotImplemented,
        }
    }

    fn generateMatchExpr(self: *Aarch64NativeCodegen, match: *ast.MatchExpr) CodegenError!void {
        // Detect a payload-bearing enum scrutinee — handled specially so
        // we can spill the payload alongside the tag and bind it inside
        // arms that match by `Variant(ident)`. Other scrutinees go through
        // the M9 single-slot path.
        var scrut_is_payload_enum = false;
        switch (match.value.*) {
            .Identifier => |id| {
                if (self.local_enum_types.get(id.name)) |ename| {
                    if (self.enum_layouts.get(ename)) |edecl| {
                        if (enumIsPayloadBearing(edecl)) scrut_is_payload_enum = true;
                    }
                }
            },
            else => {},
        }

        if (scrut_is_payload_enum) {
            return self.generateMatchExprEnum(match);
        }

        // Evaluate the matched value once and spill to the stack so each
        // arm can reload it (and so it survives any push/pop the arm bodies
        // emit). The value lives at `[sp + 0]` while delta == 16.
        try self.generateExpr(match.value);
        try self.assembler.pushReg(.x0);
        self.stack_delta += 16;

        var end_jumps = std.ArrayList(usize).empty;
        defer end_jumps.deinit(self.allocator);

        for (match.arms) |arm| {
            if (arm.guard != null) return error.NotImplemented;

            // Pattern check. Returns the position of the conditional skip
            // branch (`bne next_arm`) for literal patterns, or null when the
            // pattern always matches (identifier / wildcard).
            const skip_pos = try self.emitArmPatternCheck(arm.pattern);

            // Body — its result lands in x0.
            try self.generateExpr(arm.body);

            // After the body, branch unconditionally to the match's end so
            // we don't fall through into the next arm.
            const end_jump_pos = self.assembler.getPosition();
            try self.assembler.b(0); // placeholder
            try end_jumps.append(self.allocator, end_jump_pos);

            // Patch the skip-to-next-arm branch to land just past this arm.
            if (skip_pos) |pos| {
                try self.assembler.patchBcond(pos, .ne, self.assembler.getPosition());
            }
        }

        // Patch every `b end` placeholder to land here.
        const end_target = self.assembler.getPosition();
        for (end_jumps.items) |pos| {
            try self.assembler.patchB(pos, end_target);
        }

        // Drop the saved match value off the stack. x1 is a scratch
        // register; we just need somewhere to land the popReg.
        try self.assembler.popReg(.x1);
        self.stack_delta -= 16;
    }

    /// Match dispatch where the scrutinee is a payload-bearing enum local.
    /// Reads tag + payload directly from the local's slot pair (no spill
    /// needed — the local lives in the stable frame). Patterns supported:
    ///   - `EnumName.Bare`     → tag check only
    ///   - `EnumName.Some(_)`  → tag check, payload ignored
    ///   - `EnumName.Some(x)`  → tag check, payload bound to identifier `x`
    ///   - `_`                 → wildcard
    fn generateMatchExprEnum(self: *Aarch64NativeCodegen, match: *ast.MatchExpr) CodegenError!void {
        const scrut_name = match.value.Identifier.name;
        const scrut_slot = self.locals.get(scrut_name) orelse return error.UndefinedIdentifier;

        var end_jumps = std.ArrayList(usize).empty;
        defer end_jumps.deinit(self.allocator);

        for (match.arms) |arm| {
            if (arm.guard != null) return error.NotImplemented;

            const arm_info = try self.emitEnumArmCheck(arm.pattern, scrut_slot);

            // If the pattern binds an identifier to the payload, allocate
            // a fresh slot, copy payload there, and register the binding
            // in `locals` for the duration of the arm body.
            var bind_name: ?[]const u8 = null;
            if (arm_info.binding) |name| {
                const bslot = self.next_slot;
                self.next_slot += 8;
                // payload is at [sp + scrut_slot + 8 + delta].
                try self.assembler.ldrRegMem(.x1, .sp, @intCast(scrut_slot + 8 + self.stack_delta));
                try self.assembler.strRegMem(.x1, .sp, @intCast(bslot + self.stack_delta));
                try self.locals.put(name, bslot);
                bind_name = name;
            }

            // Body — result lands in x0.
            try self.generateExpr(arm.body);

            // Tear down the binding before the next arm so the binding
            // name doesn't leak into a sibling arm with a different shape.
            if (bind_name) |name| {
                _ = self.locals.remove(name);
            }

            const end_jump_pos = self.assembler.getPosition();
            try self.assembler.b(0);
            try end_jumps.append(self.allocator, end_jump_pos);

            if (arm_info.skip_pos) |pos| {
                try self.assembler.patchBcond(pos, .ne, self.assembler.getPosition());
            }
        }

        const end_target = self.assembler.getPosition();
        for (end_jumps.items) |pos| {
            try self.assembler.patchB(pos, end_target);
        }
    }

    const EnumArmInfo = struct {
        /// Position of the conditional skip branch to patch with the
        /// next-arm address; null when the pattern always matches.
        skip_pos: ?usize,
        /// Name of the payload identifier this pattern binds, or null.
        binding: ?[]const u8,
    };

    /// Emit a tag check against an enum local at `scrut_slot` (slot+0=tag,
    /// slot+8=payload). Handles `_` wildcard, bare `EnumName.Variant`, and
    /// `EnumName.Variant(ident)` (with optional payload binding).
    fn emitEnumArmCheck(
        self: *Aarch64NativeCodegen,
        pattern: *ast.Expr,
        scrut_slot: u32,
    ) CodegenError!EnumArmInfo {
        switch (pattern.*) {
            .Identifier => |id| {
                if (std.mem.eql(u8, id.name, "_")) {
                    return .{ .skip_pos = null, .binding = null };
                }
                // Identifier without binding semantics — treat as wildcard
                // for compatibility with M9.
                return .{ .skip_pos = null, .binding = null };
            },
            .MemberExpr => |member| {
                const tag = try self.lookupEnumPatternTag(member);
                try self.emitEnumTagCheck(scrut_slot, tag);
                const pos = self.assembler.getPosition() - 4; // bcond just emitted
                return .{ .skip_pos = pos, .binding = null };
            },
            .CallExpr => |call| {
                const member = switch (call.callee.*) {
                    .MemberExpr => |m| m,
                    else => return error.NotImplemented,
                };
                const tag = try self.lookupEnumPatternTag(member);
                try self.emitEnumTagCheck(scrut_slot, tag);
                const pos = self.assembler.getPosition() - 4;
                if (call.args.len != 1) return error.NotImplemented;
                const bind: ?[]const u8 = switch (call.args[0].*) {
                    .Identifier => |id| if (std.mem.eql(u8, id.name, "_")) null else id.name,
                    else => return error.NotImplemented,
                };
                return .{ .skip_pos = pos, .binding = bind };
            },
            else => return error.NotImplemented,
        }
    }

    fn lookupEnumPatternTag(
        self: *Aarch64NativeCodegen,
        member: *ast.MemberExpr,
    ) CodegenError!i64 {
        const obj_name = switch (member.object.*) {
            .Identifier => |id| id.name,
            else => return error.NotImplemented,
        };
        const edecl = self.enum_layouts.get(obj_name) orelse return error.NotImplemented;
        return variantIndex(edecl, member.member) orelse error.UndefinedField;
    }

    /// Number of register/slot units a parameter occupies in AAPCS64
    /// terms: 1 for scalar types and bare-tag enums, 2 for payload-
    /// bearing enums (tag in xN, payload in xN+1).
    fn paramSlotCount(self: *Aarch64NativeCodegen, param: ast.Parameter) u32 {
        if (self.enum_layouts.get(param.type_name)) |edecl| {
            return enumSlotCount(edecl);
        }
        return 1;
    }

    /// True if this function returns a payload-bearing enum (16-byte
    /// register pair x0/x1 result).
    fn fnReturnsPayloadEnum(self: *Aarch64NativeCodegen, decl: *const ast.FnDecl) bool {
        const rt = decl.return_type orelse return false;
        const edecl = self.enum_layouts.get(rt) orelse return false;
        return enumIsPayloadBearing(edecl);
    }

    /// Evaluate `expr` as a (potentially) enum-typed value. On return,
    /// x0 holds the tag and x1 holds the payload — or just x0 for scalar
    /// expressions, with x1 left untouched. Returns the enum decl if the
    /// result is an enum value, or null for a scalar.
    ///
    /// Supports: enum-typed Identifier, bare/payload enum construction,
    /// and CallExpr to a function whose return type is a payload enum.
    /// Other shapes fall back to plain `generateExpr` (scalar in x0).
    fn generateExprEnumAware(
        self: *Aarch64NativeCodegen,
        expr: *ast.Expr,
    ) CodegenError!?*const ast.EnumDecl {
        switch (expr.*) {
            .Identifier => |id| {
                if (self.local_enum_types.get(id.name)) |ename| {
                    if (self.enum_layouts.get(ename)) |edecl| {
                        const base = self.locals.get(id.name) orelse return error.UndefinedIdentifier;
                        const off = base + self.stack_delta;
                        try self.assembler.ldrRegMem(.x0, .sp, @intCast(off));
                        if (enumIsPayloadBearing(edecl)) {
                            try self.assembler.ldrRegMem(.x1, .sp, @intCast(off + 8));
                        }
                        return edecl;
                    }
                }
            },
            .MemberExpr => |member| {
                if (matchEnumConstruction(expr, &self.enum_layouts)) |edecl| {
                    const tag = variantIndex(edecl, member.member) orelse return error.UndefinedField;
                    try self.assembler.movRegImm64(.x0, tag);
                    if (enumIsPayloadBearing(edecl)) {
                        try self.assembler.movRegImm64(.x1, 0);
                    }
                    return edecl;
                }
            },
            .CallExpr => |call| {
                // Enum construction `EnumName.Variant(arg)`?
                if (matchEnumConstruction(expr, &self.enum_layouts)) |edecl| {
                    const member = call.callee.MemberExpr;
                    const tag = variantIndex(edecl, member.member) orelse return error.UndefinedField;
                    if (call.args.len > 1 or call.named_args.len != 0) return error.NotImplemented;
                    if (call.args.len == 1) {
                        // Evaluate payload, leave in x1 without clobbering x0.
                        try self.generateExpr(call.args[0]); // → x0
                        // Move x0 → x1, then load tag → x0.
                        try self.assembler.movRegReg(.x1, .x0);
                    } else if (enumIsPayloadBearing(edecl)) {
                        try self.assembler.movRegImm64(.x1, 0);
                    }
                    try self.assembler.movRegImm64(.x0, tag);
                    return edecl;
                }
                // Call to a function returning a payload enum?
                const callee_name = switch (call.callee.*) {
                    .Identifier => |i| i.name,
                    else => return null,
                };
                if (self.fn_decls.get(callee_name)) |fdecl| {
                    if (self.fnReturnsPayloadEnum(fdecl)) {
                        try self.generateCallExpr(call); // returns x0 (tag) + x1 (payload)
                        const rt = fdecl.return_type.?;
                        return self.enum_layouts.get(rt);
                    }
                }
            },
            else => {},
        }
        // Fallback: treat as scalar.
        try self.generateExpr(expr);
        return null;
    }

    /// Emit `ldr x1, [sp + scrut_slot + delta]; cmp x1, #tag; bcond ne, 0`.
    /// Caller patches the bcond once the next-arm address is known.
    fn emitEnumTagCheck(self: *Aarch64NativeCodegen, scrut_slot: u32, tag: i64) CodegenError!void {
        try self.assembler.ldrRegMem(.x1, .sp, @intCast(scrut_slot + self.stack_delta));
        if (tag >= 0 and tag <= 4095) {
            try self.assembler.cmpRegImm(.x1, @intCast(tag));
        } else {
            try self.assembler.movRegImm64(.x2, tag);
            try self.assembler.cmpRegReg(.x1, .x2);
        }
        try self.assembler.bcond(.ne, 0);
    }

    /// Emit the comparison + conditional skip for one arm. Returns the
    /// position of the `bne next_arm` instruction so the caller can patch
    /// it once it knows where the next arm starts; or `null` if the
    /// pattern always matches (no skip needed).
    fn emitArmPatternCheck(self: *Aarch64NativeCodegen, pattern: *ast.Expr) CodegenError!?usize {
        switch (pattern.*) {
            .IntegerLiteral => |lit| {
                if (lit.value > std.math.maxInt(i64) or lit.value < std.math.minInt(i64)) {
                    return error.IntegerLiteralOutOfRange;
                }
                // Reload the saved match value into x1.
                try self.assembler.ldrRegMem(.x1, .sp, 0);
                // Compare with the literal. Small unsigned values can use
                // the immediate form; everything else needs a temp register.
                if (lit.value >= 0 and lit.value <= 4095) {
                    try self.assembler.cmpRegImm(.x1, @intCast(lit.value));
                } else {
                    try self.assembler.movRegImm64(.x2, @intCast(lit.value));
                    try self.assembler.cmpRegReg(.x1, .x2);
                }
                const pos = self.assembler.getPosition();
                try self.assembler.bcond(.ne, 0); // placeholder
                return pos;
            },
            .BooleanLiteral => |lit| {
                try self.assembler.ldrRegMem(.x1, .sp, 0);
                try self.assembler.cmpRegImm(.x1, if (lit.value) 1 else 0);
                const pos = self.assembler.getPosition();
                try self.assembler.bcond(.ne, 0);
                return pos;
            },
            .Identifier => {
                // Wildcard / unbound name — always matches. We don't bind
                // the value to the identifier in M9; if the body references
                // the name and it isn't already a function-scope local, it
                // will fail with UndefinedIdentifier.
                return null;
            },
            .MemberExpr => |member| {
                // M10a: bare enum-variant pattern, e.g. `Color.Red` →
                // compare the spilled scrutinee against the variant's tag.
                const ident = switch (member.object.*) {
                    .Identifier => |id| id.name,
                    else => return error.NotImplemented,
                };
                const edecl = self.enum_layouts.get(ident) orelse return error.NotImplemented;
                const idx = variantIndex(edecl, member.member) orelse return error.UndefinedField;

                try self.assembler.ldrRegMem(.x1, .sp, 0);
                if (idx >= 0 and idx <= 4095) {
                    try self.assembler.cmpRegImm(.x1, @intCast(idx));
                } else {
                    try self.assembler.movRegImm64(.x2, idx);
                    try self.assembler.cmpRegReg(.x1, .x2);
                }
                const pos = self.assembler.getPosition();
                try self.assembler.bcond(.ne, 0);
                return pos;
            },
            else => return error.NotImplemented,
        }
    }

    fn generateIndexRead(self: *Aarch64NativeCodegen, idx: *ast.IndexExpr) CodegenError!void {
        // M8 only supports `local[expr]` where local is an array on the stack.
        const ident = switch (idx.array.*) {
            .Identifier => |id| id.name,
            else => return error.NotImplemented,
        };
        const base = self.locals.get(ident) orelse return error.UndefinedIdentifier;
        const arr_len = self.local_array_lens.get(ident) orelse return error.NotAnArrayLocal;

        // Constant-index fast path with compile-time bounds check.
        if (idx.index.* == .IntegerLiteral) {
            const iv = idx.index.IntegerLiteral.value;
            if (iv < 0 or iv >= arr_len) {
                try self.assembler.movRegImm64(.x0, 1);
                try self.emitOsExit();
                return;
            }
            const off: u32 = base + @as(u32, @intCast(iv)) * 8 + self.stack_delta;
            try self.assembler.ldrRegMem(.x0, .sp, @intCast(off));
            return;
        }

        // Evaluate the index → x0, bounds-check `0 <= idx < arr_len` (unsigned `< arr_len`),
        // then bias by (base + delta) / 8 so `[sp, x0, LSL #3]` lands on the right element.
        const bias: u32 = (base + self.stack_delta) / 8;
        if (idx.index.* == .Identifier) {
            if (self.lookupLocalReg(idx.index.Identifier.name)) |ireg| {
                try self.emitArrayBoundsCheck(ireg, arr_len);
                if (bias == 0) {
                    try self.assembler.ldrRegRegLsl3(.x0, .sp, ireg);
                } else {
                    try self.assembler.addRegImm(.x0, ireg, @intCast(bias));
                    try self.assembler.ldrRegRegLsl3(.x0, .sp, .x0);
                }
                return;
            }
        }
        try self.generateExpr(idx.index);
        try self.emitArrayBoundsCheck(.x0, arr_len);
        if (bias != 0) try self.assembler.addRegImm(.x0, .x0, @intCast(bias));
        try self.assembler.ldrRegRegLsl3(.x0, .sp, .x0);
    }

    fn emitArrayBoundsCheck(self: *Aarch64NativeCodegen, idx_reg: arm64.Assembler.Register, arr_len: u32) CodegenError!void {
        if (arr_len <= 4095) {
            try self.assembler.cmpRegImm(idx_reg, @intCast(arr_len));
        } else {
            try self.assembler.movRegImm64(.x15, @intCast(arr_len));
            try self.assembler.cmpRegReg(idx_reg, .x15);
        }
        const b_ok = self.assembler.getPosition();
        try self.assembler.bcond(.lo, 0);
        try self.assembler.movRegImm64(.x0, 1);
        try self.emitOsExit();
        const ok_pos = self.assembler.getPosition();
        try self.assembler.patchBcond(b_ok, .lo, ok_pos);
    }

    fn generateMemberRead(self: *Aarch64NativeCodegen, member: *ast.MemberExpr) CodegenError!void {
        // M7 only handles the `local.field` shape — `obj.method()` chains,
        // pointer dereference, etc. are M-later.
        const ident = switch (member.object.*) {
            .Identifier => |id| id.name,
            else => return error.NotImplemented,
        };

        // M10a: `EnumName.Variant` produces the variant's index (i64). Bare
        // variants only — payload-bearing variants (e.g. `Some(x)`) flow
        // through a CallExpr whose callee is this MemberExpr and are handled
        // separately.
        if (self.enum_layouts.get(ident)) |edecl| {
            const idx = variantIndex(edecl, member.member) orelse return error.UndefinedField;
            try self.assembler.movRegImm64(.x0, idx);
            return;
        }

        const base = self.locals.get(ident) orelse return error.UndefinedIdentifier;
        const struct_name = self.local_struct_types.get(ident) orelse return error.NotAStructLocal;
        const sdecl = self.struct_layouts.get(struct_name) orelse return error.UndefinedStruct;
        const off = fieldOffset(sdecl, member.member) orelse return error.UndefinedField;

        const total: u32 = base + off + self.stack_delta;
        try self.assembler.ldrRegMem(.x0, .sp, @intCast(total));
    }

    fn generateCallExpr(self: *Aarch64NativeCodegen, call: *ast.CallExpr) CodegenError!void {
        if (call.named_args.len != 0) return error.NotImplemented;

        // `handle.join()` on a `JoinHandle` returned by `spawn`:
        // calls `_pthread_join`, extracts the result from the packet, and frees the packet.
        if (call.callee.* == .MemberExpr and std.mem.eql(u8, call.callee.MemberExpr.member, "join") and call.args.len == 0) {
            return self.generateJoinCall(call.callee.MemberExpr.object);
        }

        var owned_callee: ?[]u8 = null;
        defer if (owned_callee) |name| self.allocator.free(name);
        const callee_name: []const u8 = switch (call.callee.*) {
            .Identifier => |ident| blk: {
                if (self.current_module_prefix) |prefix| {
                    const qualified = try self.qualify(prefix, ident.name);
                    if (self.fn_decls.contains(qualified) or self.functions.contains(qualified)) {
                        owned_callee = qualified;
                        break :blk qualified;
                    }
                    self.allocator.free(qualified);
                }
                break :blk ident.name;
            },
            .MemberExpr => |member| blk: {
                const object = switch (member.object.*) {
                    .Identifier => |ident| ident.name,
                    else => return error.InvalidCallTarget,
                };
                const alias_key = try self.scopedAliasKey(object);
                defer self.allocator.free(alias_key);
                const module_key = self.module_aliases.get(alias_key) orelse return error.InvalidCallTarget;
                const qualified = try self.qualify(module_key, member.member);
                owned_callee = qualified;
                break :blk qualified;
            },
            else => return error.InvalidCallTarget,
        };

        // Built-in print/println for string-literal arguments. Anything more
        // ambitious (interpolation, integer arguments, etc.) is M-later.
        if (std.mem.eql(u8, callee_name, "print") or
            std.mem.eql(u8, callee_name, "println"))
        {
            return self.emitPrintBuiltin(call, std.mem.eql(u8, callee_name, "println"));
        }
        if (std.mem.eql(u8, callee_name, "panic")) {
            return self.emitPanicBuiltin(call);
        }
        if (std.mem.eql(u8, callee_name, "assert")) {
            return self.emitAssertBuiltin(call);
        }
        if (try self.tryEmitTcpBuiltin(callee_name, call)) {
            return;
        }
        if (std.mem.eql(u8, callee_name, "alloc") or std.mem.eql(u8, callee_name, "heap_alloc")) {
            if (call.args.len != 1) return error.NotImplemented;
            if (self.target.os != .macos) return error.UnsupportedPlatform;
            self.uses_threading = true;
            try self.generateExpr(call.args[0]);
            try self.emitPendingBl("__ext__malloc");
            return;
        }
        if (std.mem.eql(u8, callee_name, "free") or std.mem.eql(u8, callee_name, "heap_free") or std.mem.eql(u8, callee_name, "drop")) {
            if (call.args.len != 1) return error.NotImplemented;
            if (self.target.os != .macos) return error.UnsupportedPlatform;
            self.uses_threading = true;
            try self.generateExpr(call.args[0]);
            try self.emitPendingBl("__ext__free");
            // Store NULL (0) into the local's runtime ownership drop slot so scope-exit
            // auto-drop becomes a no-op on this dynamic path without suppressing drops on
            // sibling branches where `free` did not execute.
            if (call.args[0].* == .Identifier) {
                try self.emitNullOwnedHeapSlot(call.args[0].Identifier.name);
            }
            try self.assembler.movRegImm64(.x0, 0);
            return;
        }
        if (try self.tryEmitAtomicBuiltin(callee_name, call)) {
            return;
        }

        // If we know the callee's signature, walk its params to determine
        // each arg's register footprint (1 or 2 slots). Unknown callees
        // default to 1 slot per arg.
        const callee_params: []const ast.Parameter = if (self.fn_decls.get(callee_name)) |fd|
            fd.params
        else
            &[_]ast.Parameter{};

        var total_reg_slots: u32 = 0;
        for (call.args, 0..) |_, i| {
            total_reg_slots += if (i < callee_params.len)
                self.paramSlotCount(callee_params[i])
            else
                1;
        }
        if (total_reg_slots > 8) return error.TooManyArguments;

        // Fast path: single arg. Whether scalar or enum, produce in xN
        // registers directly — generateExprEnumAware lands tag in x0
        // and payload in x1 with no spill needed.
        if (call.args.len == 1) {
            const sc: u32 = if (callee_params.len >= 1) self.paramSlotCount(callee_params[0]) else 1;
            if (sc == 2) {
                _ = try self.generateExprEnumAware(call.args[0]);
            } else {
                try self.generateExpr(call.args[0]);
            }
        } else if (call.args.len > 1) {
            // Zero-spill fast path: when every arg is a 1-slot scalar and all args
            // after arg[0] are leaf expressions (literals or scalar locals), evaluate
            // arg[0] into x0 and load arg[1..] directly into x1..xN with zero stack traffic.
            const all_single_slot = (total_reg_slots == call.args.len);
            const tail_are_leaves = blk: {
                if (!all_single_slot) break :blk false;
                for (call.args[1..]) |arg| {
                    if (!isLeafExpr(arg)) break :blk false;
                }
                break :blk true;
            };
            if (tail_are_leaves) {
                try self.generateExpr(call.args[0]);
                for (call.args[1..], 1..) |arg, idx| {
                    try self.loadLeafIntoReg(arg, argRegister(@intCast(idx)));
                }
            } else {
                // General path: spill each arg's halves to the stack, then
                // pop into xN..x0 so register N holds the last arg's last
                // slot. Push a 2-slot enum arg as (tag, payload) — popping
                // in reverse register order gives the right placement.
                for (call.args, 0..) |arg, i| {
                    const sc: u32 = if (i < callee_params.len) self.paramSlotCount(callee_params[i]) else 1;
                    if (sc == 2) {
                        _ = try self.generateExprEnumAware(arg);
                        try self.assembler.pushReg(.x0);
                        self.stack_delta += 16;
                        try self.assembler.pushReg(.x1);
                        self.stack_delta += 16;
                    } else {
                        try self.generateExpr(arg);
                        try self.assembler.pushReg(.x0);
                        self.stack_delta += 16;
                    }
                }
                var ri: u32 = total_reg_slots;
                while (ri > 0) {
                    ri -= 1;
                    try self.assembler.popReg(argRegister(ri));
                    self.stack_delta -= 16;
                }
            }
        }

        // Emit BL. If the callee's address is already known, encode it now;
        // otherwise record a pending fixup and emit a placeholder.
        const call_pos = self.assembler.getPosition();
        if (self.functions.get(callee_name)) |target| {
            const back: i32 = @as(i32, @intCast(target)) - @as(i32, @intCast(call_pos));
            try self.assembler.bl(back);
        } else {
            const pending_callee = try self.allocator.dupe(u8, callee_name);
            errdefer self.allocator.free(pending_callee);
            try self.pending_calls.append(self.allocator, .{
                .pos = call_pos,
                .callee = pending_callee,
            });
            try self.assembler.bl(0); // placeholder
        }
        // Result lives in x0 (and x1 for payload-enum returns); the caller
        // is responsible for knowing which.
    }

    fn generateAssignment(self: *Aarch64NativeCodegen, assign: *ast.AssignmentExpr) CodegenError!void {
        return self.generateAssignmentOpts(assign, true);
    }

    fn generateAssignmentOpts(self: *Aarch64NativeCodegen, assign: *ast.AssignmentExpr, need_x0: bool) CodegenError!void {
        // Ultra-fast 3-address direct register assignment for promoted scalar locals!
        if (assign.target.* == .Identifier) {
            const name = assign.target.Identifier.name;
            if (self.lookupLocalReg(name)) |dest_reg| {
                var emitted_direct = false;
                if (isLeafExpr(assign.value)) {
                    try self.loadLeafIntoReg(assign.value, dest_reg);
                    emitted_direct = true;
                } else if (assign.value.* == .BinaryExpr) {
                    const bin = assign.value.BinaryExpr;
                    if (bin.left.* == .Identifier) {
                        if (self.lookupLocalReg(bin.left.Identifier.name)) |lr| {
                            if ((bin.op == .Add or bin.op == .Sub) and tryExtractSmallImm12(bin.right) != null) {
                                const imm = tryExtractSmallImm12(bin.right).?;
                                if (imm == 0) {
                                    if (dest_reg != lr) try self.assembler.movRegReg(dest_reg, lr);
                                } else if (bin.op == .Add) {
                                    try self.assembler.addRegImm(dest_reg, lr, imm);
                                } else {
                                    try self.assembler.subRegImm(dest_reg, lr, imm);
                                }
                                emitted_direct = true;
                            } else if (bin.op == .Mul and tryExtractPow2Shift(bin.right) != null) {
                                const shift = tryExtractPow2Shift(bin.right).?;
                                if (shift == 0) {
                                    if (dest_reg != lr) try self.assembler.movRegReg(dest_reg, lr);
                                } else {
                                    try self.assembler.lslRegImm(dest_reg, lr, shift);
                                }
                                emitted_direct = true;
                            } else if (bin.right.* == .Identifier and self.lookupLocalReg(bin.right.Identifier.name) != null) {
                                const rr = self.lookupLocalReg(bin.right.Identifier.name).?;
                                switch (bin.op) {
                                    .Add => {
                                        try self.assembler.addRegReg(dest_reg, lr, rr);
                                        emitted_direct = true;
                                    },
                                    .Sub => {
                                        try self.assembler.subRegReg(dest_reg, lr, rr);
                                        emitted_direct = true;
                                    },
                                    .Mul => {
                                        try self.assembler.mulRegReg(dest_reg, lr, rr);
                                        emitted_direct = true;
                                    },
                                    .Div, .IntDiv => {
                                        try self.emitGuardedDiv(dest_reg, lr, rr);
                                        emitted_direct = true;
                                    },
                                    else => {},
                                }
                            }
                        }
                    }
                }
                if (!emitted_direct) {
                    try self.generateExpr(assign.value);
                    try self.assembler.movRegReg(dest_reg, .x0);
                    if (!isHeapAllocExpr(assign.value)) {
                        try self.emitNullEscapedHeapRefsInExpr(assign.value);
                    }
                    return; // x0 already holds the assigned value
                }
                if (!isHeapAllocExpr(assign.value)) {
                    try self.emitNullEscapedHeapRefsInExpr(assign.value);
                }
                if (need_x0) try self.assembler.movRegReg(.x0, dest_reg);
                return;
            }
        }

        // Evaluate value into x0, then store to the target's slot. Supports
        // identifier targets and `local.field` member targets.
        try self.generateExpr(assign.value);

        switch (assign.target.*) {
            .Identifier => |ident| {
                const base = self.locals.get(ident.name) orelse return error.UndefinedIdentifier;
                const offset: u32 = base + self.stack_delta;
                try self.assembler.strRegMem(.x0, .sp, @intCast(offset));
                if (self.findOwnedHeapLocal(ident.name)) |item| {
                    // Preserve x0 across freeing any previously owned allocation in this slot,
                    // then record the new owned pointer (if reassigned from alloc) or NULL.
                    self.uses_threading = true;
                    try self.assembler.pushReg(.x0);
                    self.stack_delta += 16;
                    try self.assembler.ldrRegMem(.x0, .sp, @intCast(item.drop_slot + self.stack_delta));
                    try self.emitPendingBl("__ext__free");
                    try self.assembler.popReg(.x0);
                    self.stack_delta -= 16;
                    if (isHeapAllocExpr(assign.value)) {
                        try self.assembler.strRegMem(.x0, .sp, @intCast(item.drop_slot + self.stack_delta));
                    } else {
                        try self.assembler.movRegImm64(.x9, 0);
                        try self.assembler.strRegMem(.x9, .sp, @intCast(item.drop_slot + self.stack_delta));
                        try self.emitNullEscapedHeapRefsInExpr(assign.value);
                    }
                } else if (!isHeapAllocExpr(assign.value)) {
                    try self.emitNullEscapedHeapRefsInExpr(assign.value);
                }
            },
            .MemberExpr => |member| {
                const ident = switch (member.object.*) {
                    .Identifier => |id| id.name,
                    else => return error.NotImplemented,
                };
                const base = self.locals.get(ident) orelse return error.UndefinedIdentifier;
                const struct_name = self.local_struct_types.get(ident) orelse return error.NotAStructLocal;
                const sdecl = self.struct_layouts.get(struct_name) orelse return error.UndefinedStruct;
                const off = fieldOffset(sdecl, member.member) orelse return error.UndefinedField;
                const total: u32 = base + off + self.stack_delta;
                try self.assembler.strRegMem(.x0, .sp, @intCast(total));
                try self.emitNullEscapedHeapRefsInExpr(assign.value);
            },
            .IndexExpr => |idx| {
                // arr[i] = value. Value is already in x0.
                const ident = switch (idx.array.*) {
                    .Identifier => |id| id.name,
                    else => return error.NotImplemented,
                };
                const base = self.locals.get(ident) orelse return error.UndefinedIdentifier;
                const arr_len = self.local_array_lens.get(ident) orelse return error.NotAnArrayLocal;

                // Constant-index fast path with compile-time bounds check.
                if (idx.index.* == .IntegerLiteral) {
                    const iv = idx.index.IntegerLiteral.value;
                    if (iv < 0 or iv >= arr_len) {
                        try self.assembler.movRegImm64(.x0, 1);
                        try self.emitOsExit();
                        return;
                    }
                    const off: u32 = base + @as(u32, @intCast(iv)) * 8 + self.stack_delta;
                    try self.assembler.strRegMem(.x0, .sp, @intCast(off));
                    return;
                }

                // Leaf-index fast path: load index into x1, bounds-check, zero stack spill!
                if (isLeafExpr(idx.index)) {
                    const bias: u32 = (base + self.stack_delta) / 8;
                    try self.loadLeafIntoReg(idx.index, .x1);
                    try self.emitArrayBoundsCheck(.x1, arr_len);
                    if (bias != 0) try self.assembler.addRegImm(.x1, .x1, @intCast(bias));
                    try self.assembler.strRegRegLsl3(.x0, .sp, .x1);
                    return;
                }

                // General fallback: spill value, evaluate index, restore value, bounds-check, store.
                try self.assembler.pushReg(.x0);
                self.stack_delta += 16;

                try self.generateExpr(idx.index); // x0 = i (with delta=16)

                try self.assembler.popReg(.x1);
                self.stack_delta -= 16;
                // Now x0 = i, x1 = value, delta back to its outer level.
                try self.emitArrayBoundsCheck(.x0, arr_len);

                const bias: u32 = (base + self.stack_delta) / 8;
                if (bias != 0) try self.assembler.addRegImm(.x0, .x0, @intCast(bias));
                try self.assembler.strRegRegLsl3(.x1, .sp, .x0);
                if (need_x0) try self.assembler.movRegReg(.x0, .x1);
            },
            else => return error.NotImplemented,
        }
    }

    fn isLeafExpr(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .IntegerLiteral, .BooleanLiteral, .Identifier => true,
            else => false,
        };
    }

    fn tryExtractSmallImm12(expr: *const ast.Expr) ?u12 {
        if (expr.* != .IntegerLiteral) return null;
        const v = expr.IntegerLiteral.value;
        if (v >= 0 and v <= std.math.maxInt(u12)) return @intCast(v);
        return null;
    }

    fn tryExtractPow2Shift(expr: *const ast.Expr) ?u6 {
        if (expr.* != .IntegerLiteral) return null;
        const v = expr.IntegerLiteral.value;
        if (v <= 0 or v > std.math.maxInt(i64)) return null;
        const u: u64 = @intCast(v);
        if (u != 0 and (u & (u - 1)) == 0) {
            return @intCast(@ctz(u));
        }
        return null;
    }

    fn loadLeafIntoReg(self: *Aarch64NativeCodegen, expr: *const ast.Expr, dest: arm64.Assembler.Register) CodegenError!void {
        switch (expr.*) {
            .IntegerLiteral => |lit| {
                if (lit.value > std.math.maxInt(i64) or lit.value < std.math.minInt(i64)) {
                    return error.IntegerLiteralOutOfRange;
                }
                try self.assembler.movRegImm64(dest, @intCast(lit.value));
            },
            .BooleanLiteral => |lit| {
                try self.assembler.movRegImm64(dest, if (lit.value) 1 else 0);
            },
            .Identifier => |ident| {
                if (self.locals.get(ident.name)) |base| {
                    const offset: u32 = base + self.stack_delta;
                    try self.assembler.ldrRegMem(dest, .sp, @intCast(offset));
                } else if (self.local_regs.get(ident.name)) |reg| {
                    if (dest != reg) try self.assembler.movRegReg(dest, reg);
                } else {
                    return error.UndefinedIdentifier;
                }
            },
            else => unreachable,
        }
    }

    /// Guarded signed 64-bit division: exits with code 1 on `rhs == 0` (AArch64 SDIV
    /// otherwise silently returns 0) and on `INT64_MIN / -1` overflow.
    fn emitGuardedDiv(
        self: *Aarch64NativeCodegen,
        dest: arm64.Assembler.Register,
        lhs: arm64.Assembler.Register,
        rhs: arm64.Assembler.Register,
    ) CodegenError!void {
        // Check rhs != 0
        try self.assembler.cmpRegImm(rhs, 0);
        const b_nz = self.assembler.getPosition();
        try self.assembler.bcond(.ne, 0);
        try self.assembler.movRegImm64(.x0, 1);
        try self.emitOsExit();
        const nz_pos = self.assembler.getPosition();
        try self.assembler.patchBcond(b_nz, .ne, nz_pos);

        // Check !(rhs == -1 && lhs == INT64_MIN)
        try self.assembler.movRegImm64(.x15, -1);
        try self.assembler.cmpRegReg(rhs, .x15);
        const b_not_neg1 = self.assembler.getPosition();
        try self.assembler.bcond(.ne, 0);
        try self.assembler.movRegImm64(.x15, std.math.minInt(i64));
        try self.assembler.cmpRegReg(lhs, .x15);
        const b_not_min = self.assembler.getPosition();
        try self.assembler.bcond(.ne, 0);
        try self.assembler.movRegImm64(.x0, 1);
        try self.emitOsExit();
        const ok_pos = self.assembler.getPosition();
        try self.assembler.patchBcond(b_not_neg1, .ne, ok_pos);
        try self.assembler.patchBcond(b_not_min, .ne, ok_pos);

        try self.assembler.divRegReg(dest, lhs, rhs);
    }

    fn emitBinaryRegs(self: *Aarch64NativeCodegen, op: ast.BinaryOp, lhs: arm64.Assembler.Register, rhs: arm64.Assembler.Register) CodegenError!void {
        switch (op) {
            .Add => try self.assembler.addRegReg(.x0, lhs, rhs),
            .Sub => try self.assembler.subRegReg(.x0, lhs, rhs),
            .Mul => try self.assembler.mulRegReg(.x0, lhs, rhs),
            .Div, .IntDiv => try self.emitGuardedDiv(.x0, lhs, rhs),
            .Mod => {
                // a % b = a - (a / b) * b using guarded division.
                try self.emitGuardedDiv(.x14, lhs, rhs);
                try self.assembler.mulRegReg(.x14, .x14, rhs);
                try self.assembler.subRegReg(.x0, lhs, .x14);
            },
            .Equal => {
                try self.assembler.cmpRegReg(lhs, rhs);
                try self.assembler.cset(.x0, .eq);
            },
            .NotEqual => {
                try self.assembler.cmpRegReg(lhs, rhs);
                try self.assembler.cset(.x0, .ne);
            },
            .Less => {
                try self.assembler.cmpRegReg(lhs, rhs);
                try self.assembler.cset(.x0, .lt);
            },
            .LessEq => {
                try self.assembler.cmpRegReg(lhs, rhs);
                try self.assembler.cset(.x0, .le);
            },
            .Greater => {
                try self.assembler.cmpRegReg(lhs, rhs);
                try self.assembler.cset(.x0, .gt);
            },
            .GreaterEq => {
                try self.assembler.cmpRegReg(lhs, rhs);
                try self.assembler.cset(.x0, .ge);
            },
            else => return error.NotImplemented,
        }
    }

    fn generateBinaryExpr(self: *Aarch64NativeCodegen, bin: *ast.BinaryExpr) CodegenError!void {
        // 1. Constant folding for integer literal pairs.
        if (bin.left.* == .IntegerLiteral and bin.right.* == .IntegerLiteral) {
            const lv = bin.left.IntegerLiteral.value;
            const rv = bin.right.IntegerLiteral.value;
            if (lv >= std.math.minInt(i64) and lv <= std.math.maxInt(i64) and
                rv >= std.math.minInt(i64) and rv <= std.math.maxInt(i64))
            {
                const a: i64 = @intCast(lv);
                const b: i64 = @intCast(rv);
                const folded: ?i64 = switch (bin.op) {
                    .Add => a +% b,
                    .Sub => a -% b,
                    .Mul => a *% b,
                    .Div, .IntDiv => if (b != 0 and !(a == std.math.minInt(i64) and b == -1)) @divTrunc(a, b) else null,
                    .Equal => @intFromBool(a == b),
                    .NotEqual => @intFromBool(a != b),
                    .Less => @intFromBool(a < b),
                    .LessEq => @intFromBool(a <= b),
                    .Greater => @intFromBool(a > b),
                    .GreaterEq => @intFromBool(a >= b),
                    else => null,
                };
                if (folded) |res| {
                    try self.assembler.movRegImm64(.x0, res);
                    return;
                }
            }
        }

        // 2. Immediate & power-of-2 strength reduction fast paths (zero stack traffic,
        //    and direct 3-address register source when LHS is promoted to x19..x28).
        const lhs_reg: ?arm64.Assembler.Register = if (bin.left.* == .Identifier)
            self.lookupLocalReg(bin.left.Identifier.name)
        else
            null;

        if (bin.op == .Add or bin.op == .Sub) {
            if (tryExtractSmallImm12(bin.right)) |imm| {
                const src = lhs_reg orelse blk: {
                    try self.generateExpr(bin.left);
                    break :blk arm64.Assembler.Register.x0;
                };
                if (imm != 0) {
                    if (bin.op == .Add)
                        try self.assembler.addRegImm(.x0, src, imm)
                    else
                        try self.assembler.subRegImm(.x0, src, imm);
                } else if (src != .x0) {
                    try self.assembler.movRegReg(.x0, src);
                }
                return;
            }
        }
        if (bin.op == .Mul) {
            if (tryExtractPow2Shift(bin.right)) |shift| {
                const src = lhs_reg orelse blk: {
                    try self.generateExpr(bin.left);
                    break :blk arm64.Assembler.Register.x0;
                };
                if (shift != 0) {
                    try self.assembler.lslRegImm(.x0, src, shift);
                } else if (src != .x0) {
                    try self.assembler.movRegReg(.x0, src);
                }
                return;
            }
        }
        if (bin.op == .Equal or bin.op == .NotEqual or bin.op == .Less or bin.op == .LessEq or bin.op == .Greater or bin.op == .GreaterEq) {
            if (tryExtractSmallImm12(bin.right)) |imm| {
                const src = lhs_reg orelse blk: {
                    try self.generateExpr(bin.left);
                    break :blk arm64.Assembler.Register.x0;
                };
                try self.assembler.cmpRegImm(src, imm);
                const cond: arm64.Assembler.Cond = switch (bin.op) {
                    .Equal => .eq,
                    .NotEqual => .ne,
                    .Less => .lt,
                    .LessEq => .le,
                    .Greater => .gt,
                    .GreaterEq => .ge,
                    else => unreachable,
                };
                try self.assembler.cset(.x0, cond);
                return;
            }
        }

        // 3. Direct register-pair or leaf RHS fast path (no stack spill!).
        if (lhs_reg) |lr| {
            if (bin.right.* == .Identifier) {
                if (self.lookupLocalReg(bin.right.Identifier.name)) |rr| {
                    return self.emitBinaryRegs(bin.op, lr, rr);
                }
            }
            if (isLeafExpr(bin.right)) {
                try self.loadLeafIntoReg(bin.right, .x1);
                return self.emitBinaryRegs(bin.op, lr, .x1);
            }
            if (!exprMayAssign(bin.right)) {
                // Non-leaf pure RHS: since lr is callee-saved (x19..x28) and has no
                // address taken, evaluating RHS into x0 preserves lr with ZERO stack spill!
                try self.generateExpr(bin.right);
                return self.emitBinaryRegs(bin.op, lr, .x0);
            }
        }
        if (bin.right.* == .Identifier) {
            if (self.lookupLocalReg(bin.right.Identifier.name)) |rr| {
                try self.generateExpr(bin.left);
                return self.emitBinaryRegs(bin.op, .x0, rr);
            }
        }
        if (isLeafExpr(bin.right)) {
            try self.generateExpr(bin.left);
            try self.loadLeafIntoReg(bin.right, .x1);
            return self.emitBinaryRegs(bin.op, .x0, .x1);
        }

        // 4. General expression fallback: evaluate lhs, spill to stack, evaluate rhs, pop lhs into x1.
        try self.generateExpr(bin.left);
        try self.assembler.pushReg(.x0);
        self.stack_delta += 16;

        try self.generateExpr(bin.right);

        try self.assembler.popReg(.x1);
        self.stack_delta -= 16;

        return self.emitBinaryRegs(bin.op, .x1, .x0);
    }

    fn emitCompare(self: *Aarch64NativeCodegen, cond: arm64.Assembler.Cond) !void {
        try self.assembler.cmpRegReg(.x1, .x0);
        try self.assembler.cset(.x0, cond);
    }

    fn isHeapAllocExpr(expr: *const ast.Expr) bool {
        if (expr.* != .CallExpr) return false;
        const call = expr.CallExpr;
        if (call.callee.* != .Identifier) return false;
        const name = call.callee.Identifier.name;
        return std.mem.eql(u8, name, "alloc") or std.mem.eql(u8, name, "heap_alloc");
    }

    fn findOwnedHeapLocal(self: *const Aarch64NativeCodegen, name: []const u8) ?OwnedHeapLocal {
        var idx = self.owned_heap_locals.items.len;
        while (idx > 0) {
            idx -= 1;
            const item = self.owned_heap_locals.items[idx];
            if (std.mem.eql(u8, item.name, name)) return item;
        }
        return null;
    }

    fn emitNullOwnedHeapSlot(self: *Aarch64NativeCodegen, name: []const u8) CodegenError!void {
        const item = self.findOwnedHeapLocal(name) orelse return;
        try self.assembler.movRegImm64(.x9, 0);
        try self.assembler.strRegMem(.x9, .sp, @intCast(item.drop_slot + self.stack_delta));
    }

    fn emitNullEscapedHeapRefsInExpr(self: *Aarch64NativeCodegen, expr: *const ast.Expr) CodegenError!void {
        if (self.owned_heap_locals.items.len == 0) return;
        switch (expr.*) {
            .Identifier => |id| try self.emitNullOwnedHeapSlot(id.name),
            .BinaryExpr => |b| {
                try self.emitNullEscapedHeapRefsInExpr(b.left);
                try self.emitNullEscapedHeapRefsInExpr(b.right);
            },
            .UnaryExpr => |u| try self.emitNullEscapedHeapRefsInExpr(u.operand),
            .CallExpr => |c| {
                try self.emitNullEscapedHeapRefsInExpr(c.callee);
                for (c.args) |a| try self.emitNullEscapedHeapRefsInExpr(a);
                for (c.named_args) |na| try self.emitNullEscapedHeapRefsInExpr(na.value);
            },
            .MemberExpr => |m| try self.emitNullEscapedHeapRefsInExpr(m.object),
            .IndexExpr => |ix| {
                try self.emitNullEscapedHeapRefsInExpr(ix.array);
                try self.emitNullEscapedHeapRefsInExpr(ix.index);
            },
            .StructLiteral => |sl| {
                for (sl.fields) |f| try self.emitNullEscapedHeapRefsInExpr(f.value);
            },
            .ArrayLiteral => |al| {
                for (al.elements) |el| try self.emitNullEscapedHeapRefsInExpr(el);
            },
            .TupleExpr => |te| {
                for (te.elements) |el| try self.emitNullEscapedHeapRefsInExpr(el);
            },
            .TernaryExpr => |te| {
                try self.emitNullEscapedHeapRefsInExpr(te.condition);
                try self.emitNullEscapedHeapRefsInExpr(te.true_val);
                try self.emitNullEscapedHeapRefsInExpr(te.false_val);
            },
            .IfExpr => |ie| {
                try self.emitNullEscapedHeapRefsInExpr(ie.condition);
                try self.emitNullEscapedHeapRefsInExpr(ie.then_branch);
                try self.emitNullEscapedHeapRefsInExpr(ie.else_branch);
            },
            .MatchExpr => |me| {
                try self.emitNullEscapedHeapRefsInExpr(me.value);
                for (me.arms) |arm| try self.emitNullEscapedHeapRefsInExpr(arm.body);
            },
            .TypeCastExpr => |ce| try self.emitNullEscapedHeapRefsInExpr(ce.value),
            .AssignmentExpr => |ae| try self.emitNullEscapedHeapRefsInExpr(ae.value),
            else => {},
        }
    }

    fn hasUnfreedHeapLocals(self: *const Aarch64NativeCodegen, mark: usize, skip_name: ?[]const u8) bool {
        var idx = self.owned_heap_locals.items.len;
        while (idx > mark) {
            idx -= 1;
            const item = self.owned_heap_locals.items[idx];
            if (skip_name) |sn| {
                if (std.mem.eql(u8, item.name, sn)) continue;
            }
            return true;
        }
        return false;
    }

    fn emitDropHeapLocals(self: *Aarch64NativeCodegen, mark: usize, skip_name: ?[]const u8) CodegenError!void {
        var idx = self.owned_heap_locals.items.len;
        while (idx > mark) {
            idx -= 1;
            const item = self.owned_heap_locals.items[idx];
            if (skip_name) |sn| {
                if (std.mem.eql(u8, item.name, sn)) continue;
            }
            self.uses_threading = true;
            try self.assembler.ldrRegMem(.x0, .sp, @intCast(item.drop_slot + self.stack_delta));
            try self.emitPendingBl("__ext__free");
        }
    }

    fn emitAssertCond(self: *Aarch64NativeCodegen, cond: *ast.Expr) CodegenError!void {
        try self.generateExpr(cond);
        try self.assembler.cmpRegImm(.x0, 0);
        const ok_branch = self.assembler.getPosition();
        try self.assembler.bcond(.ne, 0);
        // Assertion failed: exit(1) via libSystem `_exit` on macOS / exit syscall on Linux.
        try self.assembler.movRegImm64(.x0, 1);
        try self.emitOsExit();
        const ok_target = self.assembler.getPosition();
        try self.assembler.patchBcond(ok_branch, .ne, ok_target);
        try self.assembler.movRegImm64(.x0, 0);
    }

    fn emitAssertBuiltin(self: *Aarch64NativeCodegen, call: *ast.CallExpr) CodegenError!void {
        if (call.args.len != 1) return error.NotImplemented;
        return self.emitAssertCond(call.args[0]);
    }

    fn emitPendingBl(self: *Aarch64NativeCodegen, name: []const u8) CodegenError!void {
        const call_pos = self.assembler.getPosition();
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.pending_calls.append(self.allocator, .{
            .pos = call_pos,
            .callee = owned,
        });
        try self.assembler.bl(0);
    }

    /// Lower `spawn func(a0, ..., aN)` to a real OS thread via `malloc` + `pthread_create`.
    /// Packet layout (80 bytes):
    ///   [+0]  pthread_t handle
    ///   [+8]  i64 return value
    ///   [+16] i64 arg0 .. [+72] i64 arg7
    fn generateSpawnExpr(self: *Aarch64NativeCodegen, sp: *ast.SpawnExpr) CodegenError!void {
        if (self.target.os != .macos) return error.UnsupportedPlatform;
        const call = switch (sp.expression.*) {
            .CallExpr => |c| c,
            else => return error.NotImplemented,
        };
        if (call.named_args.len != 0 or call.args.len > 8) return error.TooManyArguments;

        const callee_name = switch (call.callee.*) {
            .Identifier => |id| id.name,
            else => return error.InvalidCallTarget,
        };

        self.uses_threading = true;

        // Register trampoline thunk for this (callee, arg_count).
        const thunk_idx = self.spawn_thunks.items.len;
        const owned_callee = try self.allocator.dupe(u8, callee_name);
        errdefer self.allocator.free(owned_callee);
        try self.spawn_thunks.append(self.allocator, .{
            .callee = owned_callee,
            .arg_count = @intCast(call.args.len),
        });

        // 1. Evaluate all arguments and spill them onto the stack.
        for (call.args) |arg| {
            try self.generateExpr(arg);
            try self.assembler.pushReg(.x0);
            self.stack_delta += 16;
        }

        // 2. Allocate 80-byte packet via `_malloc(80)`.
        try self.assembler.movRegImm64(.x0, 80);
        try self.emitPendingBl("__ext__malloc");
        try self.assembler.movRegReg(.x9, .x0); // x9 = pkt

        // 3. Pop evaluated args in reverse order into pkt[16 + i*8].
        var i: usize = call.args.len;
        while (i > 0) {
            i -= 1;
            try self.assembler.popReg(.x10);
            self.stack_delta -= 16;
            try self.assembler.strRegMem(.x10, .x9, @intCast(16 + i * 8));
        }

        // 4. Zero result slot and save pkt across `_pthread_create`.
        try self.assembler.movRegImm64(.x10, 0);
        try self.assembler.strRegMem(.x10, .x9, 8);
        try self.assembler.pushReg(.x9);
        self.stack_delta += 16;

        // 5. Call `_pthread_create(&pkt[0], NULL, thunk, pkt)`.
        try self.assembler.movRegReg(.x0, .x9); // &pkt.pthread_t (offset 0)
        try self.assembler.movRegImm64(.x1, 0); // attr = NULL
        const adr_pos = self.assembler.getPosition();
        try self.assembler.adr(.x2, 0); // patched to thunk address
        try self.thunk_adr_fixups.append(self.allocator, .{
            .adr_pos = adr_pos,
            .thunk_index = thunk_idx,
        });
        try self.assembler.movRegReg(.x3, .x9); // arg = pkt
        try self.emitPendingBl("__ext__pthread_create");

        // 6. Restore pkt into x0 as the returned JoinHandle.
        try self.assembler.popReg(.x0);
        self.stack_delta -= 16;
    }

    /// Lower `handle.join()` to `_pthread_join` + result load + `_free`.
    fn generateJoinCall(self: *Aarch64NativeCodegen, handle_expr: *ast.Expr) CodegenError!void {
        if (self.target.os != .macos) return error.UnsupportedPlatform;
        self.uses_threading = true;

        try self.generateExpr(handle_expr); // x0 = pkt
        try self.assembler.pushReg(.x0);
        self.stack_delta += 16;

        // pthread_join(pkt->tid, NULL)
        try self.assembler.ldrRegMem(.x0, .x0, 0);
        try self.assembler.movRegImm64(.x1, 0);
        try self.emitPendingBl("__ext__pthread_join");

        // Reload pkt, extract pkt->result into [sp, #0], then free(pkt).
        try self.assembler.ldrRegMem(.x0, .sp, 0);
        try self.assembler.ldrRegMem(.x1, .x0, 8);
        try self.assembler.strRegMem(.x1, .sp, 0);
        try self.emitPendingBl("__ext__free");

        // Pop saved result into x0.
        try self.assembler.popReg(.x0);
        self.stack_delta -= 16;
    }

    fn emitSpawnThunksAndExternStubs(self: *Aarch64NativeCodegen, emit_got_stubs: bool) CodegenError!void {
        // 1. Emit each pthread trampoline thunk.
        for (self.spawn_thunks.items) |*thunk| {
            thunk.code_offset = self.assembler.getPosition();
            // Frame: 32 bytes (x29, x30 at [sp,#0..#15], callee-saved x19 at [sp,#16]).
            try self.assembler.stpPreIndex(.x29, .x30, .sp, -32);
            try self.assembler.addRegImm(.x29, .sp, 0);
            try self.assembler.strRegMem(.x19, .sp, 16);
            try self.assembler.movRegReg(.x19, .x0); // x19 = pkt

            // Load arguments from pkt[16 + i*8] into x0..x(N-1).
            var idx: u32 = 0;
            while (idx < thunk.arg_count) : (idx += 1) {
                try self.assembler.ldrRegMem(argRegister(idx), .x19, @intCast(16 + idx * 8));
            }

            // Call target Home function.
            try self.emitPendingBl(thunk.callee);

            // Store return value in pkt[8] and return NULL to pthread runtime.
            try self.assembler.strRegMem(.x0, .x19, 8);
            try self.assembler.movRegImm64(.x0, 0);
            try self.assembler.ldrRegMem(.x19, .sp, 16);
            try self.assembler.ldpPostIndex(.x29, .x30, .sp, 32);
            try self.assembler.ret();
        }

        // 2. Emit PIE GOT stubs for each libSystem import (executable mode only).
        if (!emit_got_stubs) return;
        for (LIBSYSTEM_STUB_NAMES, 0..) |stub_name, slot| {
            const stub_pos = self.assembler.getPosition();
            const owned_name = try self.allocator.dupe(u8, stub_name);
            errdefer self.allocator.free(owned_name);
            try self.functions.put(owned_name, stub_pos);

            try self.extern_stub_adrp_fixups.append(self.allocator, .{ .adrp_pos = stub_pos });
            try self.assembler.adrp(.x16, 0); // patched once code_size_aligned is known
            try self.assembler.ldrRegMem(.x16, .x16, @intCast(slot * 8));
            try self.assembler.br(.x16);
        }
    }

    fn emitTcpSysCallOrLib(self: *Aarch64NativeCodegen, macos_stub: []const u8, linux_nr: i64) CodegenError!void {
        switch (self.target.os) {
            .macos => {
                self.uses_threading = true;
                try self.emitPendingBl(macos_stub);
            },
            .linux => {
                try self.assembler.movRegImm64(.x8, linux_nr);
                try self.assembler.svc(0);
            },
        }
    }

    fn tryEmitTcpBuiltin(self: *Aarch64NativeCodegen, name: []const u8, call: *ast.CallExpr) CodegenError!bool {
        if (std.mem.eql(u8, name, "tcp_listen")) {
            if (call.args.len != 1) return error.NotImplemented;
            // Evaluate port into x0, save on stack alongside 16-byte sockaddr_in + 4-byte optval.
            // Stack layout (32 bytes below sp):
            //   [sp+0..15]  sockaddr_in (16 bytes)
            //   [sp+16..23] optval = 1
            //   [sp+24..31] saved port / fd
            try self.generateExpr(call.args[0]);
            try self.assembler.subRegImm(.sp, .sp, 32);
            self.stack_delta += 32;
            try self.assembler.strRegMem(.x0, .sp, 24); // save port

            // fd = socket(AF_INET=2, SOCK_STREAM=1, 0)
            try self.assembler.movRegImm64(.x0, 2);
            try self.assembler.movRegImm64(.x1, 1);
            try self.assembler.movRegImm64(.x2, 0);
            try self.emitTcpSysCallOrLib("__ext__socket", 198);
            // Sign-extend 32-bit C `int` return value via shift-left 32 + cmp < 0 so `socket() < 0` returns -1 without close().
            try self.assembler.lslRegImm(.x10, .x0, 32);
            try self.assembler.cmpRegImm(.x10, 0);
            const socket_fail = self.assembler.getPosition();
            try self.assembler.bcond(.lt, 0);
            // Save port -> x9, save fd -> [sp+24]
            try self.assembler.ldrRegMem(.x9, .sp, 24);
            try self.assembler.strRegMem(.x0, .sp, 24);

            // Build sockaddr_in word0: header | ((port & 0xFF) << 24) | (((port >> 8) & 0xFF) << 16)
            try self.assembler.movRegImm64(.x10, 0xFF);
            try self.assembler.andRegReg(.x11, .x9, .x10);
            try self.assembler.lslRegImm(.x11, .x11, 24);
            try self.assembler.lsrRegImm(.x12, .x9, 8);
            try self.assembler.andRegReg(.x12, .x12, .x10);
            try self.assembler.lslRegImm(.x12, .x12, 16);
            try self.assembler.orrRegReg(.x11, .x11, .x12);
            try self.assembler.movRegImm64(.x12, self.target.sockaddrInHeader());
            try self.assembler.orrRegReg(.x11, .x11, .x12);
            try self.assembler.strRegMem(.x11, .sp, 0);
            try self.assembler.movRegImm64(.x11, 0);
            try self.assembler.strRegMem(.x11, .sp, 8);
            try self.assembler.movRegImm64(.x11, 1);
            try self.assembler.strRegMem(.x11, .sp, 16); // optval = 1

            // setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &optval, 4)
            try self.assembler.ldrRegMem(.x0, .sp, 24);
            try self.assembler.movRegImm64(.x1, self.target.solSocket());
            try self.assembler.movRegImm64(.x2, self.target.soReuseAddr());
            try self.assembler.addRegImm(.x3, .sp, 16);
            try self.assembler.movRegImm64(.x4, 4);
            try self.emitTcpSysCallOrLib("__ext__setsockopt", 208);

            // bind(fd, &sockaddr_in, 16) — test low 32-bit C `int` return value.
            try self.assembler.ldrRegMem(.x0, .sp, 24);
            try self.assembler.addRegImm(.x1, .sp, 0);
            try self.assembler.movRegImm64(.x2, 16);
            try self.emitTcpSysCallOrLib("__ext__bind", 200);
            try self.assembler.lslRegImm(.x10, .x0, 32);
            try self.assembler.cmpRegImm(.x10, 0);
            const bind_fail = self.assembler.getPosition();
            try self.assembler.bcond(.ne, 0);

            // listen(fd, 128) — test low 32-bit C `int` return value.
            try self.assembler.ldrRegMem(.x0, .sp, 24);
            try self.assembler.movRegImm64(.x1, 128);
            try self.emitTcpSysCallOrLib("__ext__listen", 201);
            try self.assembler.lslRegImm(.x10, .x0, 32);
            try self.assembler.cmpRegImm(.x10, 0);
            const listen_fail = self.assembler.getPosition();
            try self.assembler.bcond(.ne, 0);

            // Success: return fd
            try self.assembler.ldrRegMem(.x0, .sp, 24);
            const done_br = self.assembler.getPosition();
            try self.assembler.b(0);

            // Failure after socket(): close(fd) and return -1
            const fail_pos = self.assembler.getPosition();
            try self.assembler.patchBcond(bind_fail, .ne, fail_pos);
            try self.assembler.patchBcond(listen_fail, .ne, fail_pos);
            try self.assembler.ldrRegMem(.x0, .sp, 24);
            try self.emitTcpSysCallOrLib("__ext__close", 57);
            const fail_ret_pos = self.assembler.getPosition();
            try self.assembler.patchBcond(socket_fail, .lt, fail_ret_pos);
            try self.assembler.movRegImm64(.x0, -1);

            const end_pos = self.assembler.getPosition();
            try self.assembler.patchB(done_br, end_pos);
            try self.assembler.addRegImm(.sp, .sp, 32);
            self.stack_delta -= 32;
            return true;
        }
        if (std.mem.eql(u8, name, "tcp_accept")) {
            if (call.args.len != 1) return error.NotImplemented;
            try self.generateExpr(call.args[0]);
            try self.assembler.movRegImm64(.x1, 0);
            try self.assembler.movRegImm64(.x2, 0);
            try self.emitTcpSysCallOrLib("__ext__accept", 202);
            return true;
        }
        if (std.mem.eql(u8, name, "tcp_drain_request")) {
            if (call.args.len != 1) return error.NotImplemented;
            try self.generateExpr(call.args[0]);
            try self.assembler.subRegImm(.sp, .sp, 512);
            self.stack_delta += 512;
            try self.assembler.addRegImm(.x1, .sp, 0);
            try self.assembler.movRegImm64(.x2, 512);
            try self.emitTcpSysCallOrLib("__ext__read", 63);
            try self.assembler.addRegImm(.sp, .sp, 512);
            self.stack_delta -= 512;
            return true;
        }
        if (std.mem.eql(u8, name, "tcp_write")) {
            if (call.args.len != 2) return error.NotImplemented;
            const lit = switch (call.args[1].*) {
                .StringLiteral => |s| s,
                else => return error.NotImplemented,
            };
            var buf = std.ArrayList(u8).empty;
            errdefer buf.deinit(self.allocator);
            var i: usize = 0;
            while (i < lit.value.len) : (i += 1) {
                if (lit.value[i] == '\\' and i + 1 < lit.value.len) {
                    i += 1;
                    switch (lit.value[i]) {
                        'r' => try buf.append(self.allocator, '\r'),
                        'n' => try buf.append(self.allocator, '\n'),
                        't' => try buf.append(self.allocator, '\t'),
                        '\\' => try buf.append(self.allocator, '\\'),
                        '"' => try buf.append(self.allocator, '"'),
                        else => {
                            try buf.append(self.allocator, '\\');
                            try buf.append(self.allocator, lit.value[i]);
                        },
                    }
                } else {
                    try buf.append(self.allocator, lit.value[i]);
                }
            }
            const owned = try buf.toOwnedSlice(self.allocator);
            const str_idx = self.strings.items.len;
            try self.strings.append(self.allocator, .{ .bytes = owned });

            try self.generateExpr(call.args[0]); // x0 = fd
            const adr_pos = self.assembler.getPosition();
            try self.assembler.adr(.x1, 0);
            try self.string_fixups.append(self.allocator, .{ .adr_pos = adr_pos, .string_index = str_idx });
            try self.assembler.movRegImm64(.x2, @intCast(owned.len));
            try self.emitOsWrite();
            return true;
        }
        if (std.mem.eql(u8, name, "tcp_close")) {
            if (call.args.len != 1) return error.NotImplemented;
            try self.generateExpr(call.args[0]);
            try self.emitTcpSysCallOrLib("__ext__close", 57);
            return true;
        }
        return false;
    }

    fn emitPrintBuiltin(self: *Aarch64NativeCodegen, call: *ast.CallExpr, append_newline: bool) CodegenError!void {
        if (call.args.len != 1) return error.NotImplemented;
        const lit = switch (call.args[0].*) {
            .StringLiteral => |s| s,
            else => return error.NotImplemented, // M6 only supports string literals
        };

        try self.emitStaticWrite(lit.value, 1, append_newline);
    }

    fn parseAtomicOrderArg(args: []const *ast.Expr, idx: usize) arm64.Assembler.AtomicOrder {
        if (idx >= args.len) return .seq_cst;
        if (args[idx].* == .StringLiteral) {
            if (arm64.Assembler.AtomicOrder.parse(args[idx].StringLiteral.value)) |ord| return ord;
        }
        return .seq_cst;
    }

    fn parseAtomicName(name: []const u8) ?struct { base: []const u8, width: arm64.Assembler.AtomicWidth } {
        if (!std.mem.startsWith(u8, name, "atomic_")) return null;
        if (std.mem.endsWith(u8, name, "64")) return .{ .base = name[0 .. name.len - 2], .width = .w64 };
        if (std.mem.endsWith(u8, name, "32")) return .{ .base = name[0 .. name.len - 2], .width = .w32 };
        if (std.mem.endsWith(u8, name, "8")) return .{ .base = name[0 .. name.len - 1], .width = .w8 };
        return .{ .base = name, .width = .w64 };
    }

    fn tryEmitAtomicBuiltin(self: *Aarch64NativeCodegen, name: []const u8, call: *ast.CallExpr) CodegenError!bool {
        if (std.mem.eql(u8, name, "atomic_fence")) {
            const ord = parseAtomicOrderArg(call.args, 0);
            try self.assembler.atomicFence(ord);
            return true;
        }
        const parsed = parseAtomicName(name) orelse return false;
        const base = parsed.base;
        const width = parsed.width;

        if (std.mem.eql(u8, base, "atomic_load")) {
            if (call.args.len < 1) return error.NotImplemented;
            const ord = parseAtomicOrderArg(call.args, 1);
            try self.generateExpr(call.args[0]);
            try self.assembler.movRegReg(.x9, .x0);
            try self.assembler.atomicLoad(.x0, .x9, width, ord);
            return true;
        }
        if (std.mem.eql(u8, base, "atomic_store")) {
            if (call.args.len < 2) return error.NotImplemented;
            const ord = parseAtomicOrderArg(call.args, 2);
            try self.generateExpr(call.args[0]);
            try self.assembler.pushReg(.x0);
            self.stack_delta += 16;
            try self.generateExpr(call.args[1]);
            try self.assembler.movRegReg(.x10, .x0);
            try self.assembler.popReg(.x9);
            self.stack_delta -= 16;
            try self.assembler.atomicStore(.x10, .x9, width, ord);
            return true;
        }
        if (std.mem.eql(u8, base, "atomic_swap")) {
            if (call.args.len < 2) return error.NotImplemented;
            const ord = parseAtomicOrderArg(call.args, 2);
            try self.generateExpr(call.args[0]);
            try self.assembler.pushReg(.x0);
            self.stack_delta += 16;
            try self.generateExpr(call.args[1]);
            try self.assembler.movRegReg(.x10, .x0);
            try self.assembler.popReg(.x9);
            self.stack_delta -= 16;
            try self.assembler.atomicSwap(.x0, .x9, .x10, .x12, width, ord);
            return true;
        }
        if (std.mem.eql(u8, base, "atomic_cas")) {
            if (call.args.len < 3) return error.NotImplemented;
            const ord = parseAtomicOrderArg(call.args, 3);
            try self.generateExpr(call.args[0]);
            try self.assembler.pushReg(.x0);
            self.stack_delta += 16;
            try self.generateExpr(call.args[1]);
            try self.assembler.pushReg(.x0);
            self.stack_delta += 16;
            try self.generateExpr(call.args[2]);
            try self.assembler.movRegReg(.x11, .x0);
            try self.assembler.popReg(.x10);
            self.stack_delta -= 16;
            try self.assembler.popReg(.x9);
            self.stack_delta -= 16;
            try self.assembler.atomicCas(.x0, .x9, .x10, .x11, .x12, width, ord);
            return true;
        }
        const rmw_op: ?arm64.Assembler.AtomicRmwOp = if (std.mem.eql(u8, base, "atomic_fetch_add"))
            .add
        else if (std.mem.eql(u8, base, "atomic_fetch_sub"))
            .sub
        else if (std.mem.eql(u8, base, "atomic_fetch_and"))
            .bit_and
        else if (std.mem.eql(u8, base, "atomic_fetch_or"))
            .bit_or
        else
            null;
        if (rmw_op) |op| {
            if (call.args.len < 2) return error.NotImplemented;
            const ord = parseAtomicOrderArg(call.args, 2);
            try self.generateExpr(call.args[0]);
            try self.assembler.pushReg(.x0);
            self.stack_delta += 16;
            try self.generateExpr(call.args[1]);
            try self.assembler.movRegReg(.x10, .x0);
            try self.assembler.popReg(.x9);
            self.stack_delta -= 16;
            try self.assembler.atomicFetchOp(op, .x0, .x9, .x10, .x11, .x12, width, ord);
            return true;
        }
        return false;
    }

    fn emitPanicBuiltin(self: *Aarch64NativeCodegen, call: *ast.CallExpr) CodegenError!void {
        if (call.args.len != 1) return error.NotImplemented;
        const lit = switch (call.args[0].*) {
            .StringLiteral => |s| s,
            else => return error.NotImplemented,
        };

        try self.emitStaticWrite(lit.value, 2, true);
        try self.assembler.movRegImm64(.x0, 101);
        try self.emitOsExit();
    }

    fn emitStaticWrite(self: *Aarch64NativeCodegen, bytes: []const u8, fd: i64, append_newline: bool) CodegenError!void {

        // Build the final byte sequence (with optional trailing newline) and
        // intern it. Bytes are owned by this codegen instance and freed in
        // deinit.
        const len_with_nl: usize = bytes.len + @as(usize, if (append_newline) 1 else 0);
        const owned = try self.allocator.alloc(u8, len_with_nl);
        @memcpy(owned[0..bytes.len], bytes);
        if (append_newline) owned[bytes.len] = '\n';

        const string_index: usize = self.strings.items.len;
        try self.strings.append(self.allocator, .{ .bytes = owned });

        // Emit the syscall sequence:
        //   adr  x1, <string addr>      ; ptr   (patched after string layout)
        //   mov  x0, #1                  ; fd = stdout
        //   mov  x2, #<len>              ; count
        //   mov  x16, #4 / x8, #64       ; SYS_write (Darwin / Linux)
        //   svc  #0x80   / svc #0
        const adr_pos = self.assembler.getPosition();
        try self.assembler.adr(.x1, 0); // placeholder
        try self.string_fixups.append(self.allocator, .{ .adr_pos = adr_pos, .string_index = string_index });

        try self.assembler.movRegImm64(.x0, fd);
        try self.assembler.movRegImm64(.x2, @intCast(len_with_nl));
        try self.emitOsWrite();
    }

    /// Append every interned string to the end of the code buffer (still
    /// inside the __TEXT segment) and patch each ADR fixup so callers point
    /// at the right offset.
    fn appendStringsAndPatch(self: *Aarch64NativeCodegen) CodegenError!void {
        if (self.strings.items.len == 0) return;

        // Pad code to 8-byte alignment before string data.
        while (self.assembler.code.items.len % 8 != 0) {
            try self.assembler.code.append(self.assembler.allocator, 0);
        }

        for (self.strings.items) |*str| {
            str.offset = self.assembler.code.items.len;
            try self.assembler.code.appendSlice(self.assembler.allocator, str.bytes);
        }

        for (self.string_fixups.items) |fixup| {
            const target = self.strings.items[fixup.string_index].offset;
            try self.assembler.patchAdr(fixup.adr_pos, .x1, target);
        }
    }
};

/// AAPCS64 argument register for the i-th positional argument (i in 0..7).
fn argRegister(i: usize) arm64.Assembler.Register {
    return switch (i) {
        0 => .x0,
        1 => .x1,
        2 => .x2,
        3 => .x3,
        4 => .x4,
        5 => .x5,
        6 => .x6,
        7 => .x7,
        else => unreachable,
    };
}

/// Recursively count slot-equivalents for `let` bindings reachable from a
/// block. Scalars contribute 1 slot, struct-typed `let`s contribute N slots
/// (where N is the field count). Branches of an if/else are summed
/// (over-allocates when branches are mutually exclusive — fine for now).
fn countSlotsInBlock(
    block: *const ast.BlockStmt,
    struct_layouts: *std.StringHashMap(*const ast.StructDecl),
    enum_layouts: *std.StringHashMap(*const ast.EnumDecl),
    fn_decls: *std.StringHashMap(*const ast.FnDecl),
) u32 {
    var count: u32 = 0;
    for (block.statements) |stmt| {
        count += countSlotsInStmt(stmt, struct_layouts, enum_layouts, fn_decls);
    }
    return count;
}

fn countSlotsInExpr(expr: *const ast.Expr) u32 {
    return switch (expr.*) {
        .MatchExpr => |m| blk: {
            var c: u32 = countSlotsInExpr(m.value);
            for (m.arms) |arm| {
                c += armBindingSlotCount(arm.pattern);
                c += countSlotsInExpr(arm.body);
            }
            break :blk c;
        },
        .BinaryExpr => |b| countSlotsInExpr(b.left) + countSlotsInExpr(b.right),
        .UnaryExpr => |u| countSlotsInExpr(u.operand),
        .CallExpr => |call| blk: {
            var c = countSlotsInExpr(call.callee);
            for (call.args) |a| c += countSlotsInExpr(a);
            break :blk c;
        },
        .IfExpr => |ie| countSlotsInExpr(ie.condition) + countSlotsInExpr(ie.then_branch) +
            countSlotsInExpr(ie.else_branch),
        else => 0,
    };
}

fn countSlotsInStmt(
    stmt: ast.Stmt,
    struct_layouts: *std.StringHashMap(*const ast.StructDecl),
    enum_layouts: *std.StringHashMap(*const ast.EnumDecl),
    fn_decls: *std.StringHashMap(*const ast.FnDecl),
) u32 {
    return switch (stmt) {
        .LetDecl => |decl| blk: {
            const uninitialized = if (decl.value) |value|
                value.* == .NullLiteral and value.NullLiteral.isUndefined()
            else
                true;
            if (uninitialized) {
                if (decl.type_name) |type_name| {
                    break :blk declaredTypeSlotCount(type_name, struct_layouts, enum_layouts);
                }
            }
            if (decl.value) |v| {
                const nested_match_slots = countSlotsInExpr(v);
                if (v.* == .StructLiteral) {
                    if (struct_layouts.get(v.StructLiteral.type_name)) |sdecl| {
                        break :blk @as(u32, @intCast(sdecl.fields.len)) + nested_match_slots;
                    }
                }
                if (v.* == .ArrayLiteral) {
                    break :blk @as(u32, @intCast(v.ArrayLiteral.elements.len)) + nested_match_slots;
                }
                if (matchEnumConstruction(v, enum_layouts)) |edecl| {
                    break :blk enumSlotCount(edecl) + nested_match_slots;
                }
                if (v.* == .CallExpr and v.CallExpr.callee.* == .Identifier) {
                    if (fn_decls.get(v.CallExpr.callee.Identifier.name)) |fdecl| {
                        if (fdecl.return_type) |rt| {
                            if (enum_layouts.get(rt)) |edecl| {
                                if (enumSlotCount(edecl) > 1) break :blk 2 + nested_match_slots;
                            }
                        }
                    }
                }
                if (Aarch64NativeCodegen.isHeapAllocExpr(v)) {
                    break :blk 2 + nested_match_slots;
                }
                break :blk 1 + nested_match_slots;
            }
            break :blk 1;
        },
        .IfStmt => |if_stmt| blk: {
            var c = countSlotsInExpr(if_stmt.condition) + countSlotsInBlock(if_stmt.then_block, struct_layouts, enum_layouts, fn_decls);
            if (if_stmt.else_block) |eb| c += countSlotsInBlock(eb, struct_layouts, enum_layouts, fn_decls);
            break :blk c;
        },
        .WhileStmt => |while_stmt| countSlotsInExpr(while_stmt.condition) + countSlotsInBlock(while_stmt.body, struct_layouts, enum_layouts, fn_decls),
        .ReturnStmt => |ret| if (ret.value) |v| countSlotsInExpr(v) else 0,
        .ExprStmt => |e| countSlotsInExpr(e),
        else => 0,
    };
}

fn fixedArrayLength(type_name: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, type_name, " \t\r\n");
    if (trimmed.len < 3 or trimmed[0] != '[') return null;
    const close = std.mem.indexOfScalar(u8, trimmed, ']') orelse return null;
    const inside = std.mem.trim(u8, trimmed[1..close], " \t\r\n");
    const count_text = if (std.mem.lastIndexOfScalar(u8, inside, ';')) |semi|
        std.mem.trim(u8, inside[semi + 1 ..], " \t\r\n")
    else
        inside;
    if (count_text.len == 0) return null;
    const length = std.fmt.parseInt(u32, count_text, 10) catch return null;
    return @max(@as(u32, 1), length);
}

fn declaredTypeSlotCount(
    type_name: []const u8,
    struct_layouts: *std.StringHashMap(*const ast.StructDecl),
    enum_layouts: *std.StringHashMap(*const ast.EnumDecl),
) u32 {
    if (fixedArrayLength(type_name)) |length| return length;
    if (struct_layouts.get(type_name)) |decl| {
        return @max(@as(u32, 1), @as(u32, @intCast(decl.fields.len)));
    }
    if (enum_layouts.get(type_name)) |decl| return enumSlotCount(decl);
    return 1;
}

/// Number of frame slots required to hold any payload bindings introduced
/// by a single match arm pattern. M10b only supports one binding (the
/// payload identifier of an enum variant), so the answer is 0 or 1.
fn armBindingSlotCount(pattern: *ast.Expr) u32 {
    return switch (pattern.*) {
        .CallExpr => |call| blk: {
            if (call.args.len != 1) break :blk 0;
            switch (call.args[0].*) {
                .Identifier => |id| {
                    // `_` is a wildcard, no binding needed.
                    if (std.mem.eql(u8, id.name, "_")) break :blk 0;
                    break :blk 1;
                },
                else => break :blk 0,
            }
        },
        else => 0,
    };
}

/// Linear search for a field by name; returns its byte offset within the
/// struct (each field is 8 bytes). All fields scalar for now.
fn fieldOffset(decl: *const ast.StructDecl, name: []const u8) ?u32 {
    var offset: u32 = 0;
    for (decl.fields) |f| {
        if (std.mem.eql(u8, f.name, name)) return offset;
        offset += 8;
    }
    return null;
}

/// Look up a variant by name in an enum declaration; returns its 0-based
/// declaration index, used as the runtime tag value in M10a.
fn variantIndex(decl: *const ast.EnumDecl, name: []const u8) ?i64 {
    for (decl.variants, 0..) |v, i| {
        if (std.mem.eql(u8, v.name, name)) return @intCast(i);
    }
    return null;
}

/// True if any variant of this enum carries a payload (`Some(int)`,
/// `Err(string)`, etc.). Payload-bearing enums are stored as two
/// consecutive 8-byte slots (`[tag][payload]`), bare-tag enums as one.
fn enumIsPayloadBearing(decl: *const ast.EnumDecl) bool {
    for (decl.variants) |v| {
        if (v.data_type != null) return true;
    }
    return false;
}

/// Returns the local-slot footprint of an enum value of this declaration:
/// 1 slot (8 bytes) for bare-tag enums, 2 slots (16 bytes) for payload-
/// bearing ones. M-later: variants with payloads larger than 8 bytes.
fn enumSlotCount(decl: *const ast.EnumDecl) u32 {
    return if (enumIsPayloadBearing(decl)) 2 else 1;
}

/// True if this Expr is a syntactic enum-value construction:
/// either `EnumName.Variant` (MemberExpr whose object resolves to an
/// enum name in `enum_layouts`) or `EnumName.Variant(arg)` (CallExpr
/// whose callee is such a MemberExpr). Returns the matching enum decl
/// or null.
fn matchEnumConstruction(
    expr: *ast.Expr,
    enum_layouts: *std.StringHashMap(*const ast.EnumDecl),
) ?*const ast.EnumDecl {
    const member: *ast.MemberExpr = switch (expr.*) {
        .MemberExpr => |m| m,
        .CallExpr => |c| switch (c.callee.*) {
            .MemberExpr => |m| m,
            else => return null,
        },
        else => return null,
    };
    const obj_name = switch (member.object.*) {
        .Identifier => |id| id.name,
        else => return null,
    };
    return enum_layouts.get(obj_name);
}
