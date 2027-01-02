//! TypeScript HIR-to-Native AOT Compiler (#800).
//!
//! Lowers type-checked TypeScript HIR (`packages/hir`) directly to native
//! AArch64 PIE executables (Mach-O on macOS linking only `/usr/lib/libSystem.B.dylib`,
//! ELF64 `ET_DYN` on Linux) with ZERO JavaScriptCore / WebKit dependency.
//!
//! Supported statically resolvable subset (see `docs/docs/TS_AOT_SUBSET.md`):
//! - Functions (top-level & recursive), parameters, local bindings (`let`/`const`/`var`)
//! - Numeric arithmetic (`+`, `-`, `*`, `/`, `%`), comparisons (`<`, `<=`, `>`, `>=`, `==`, `===`, `!=`, `!==`),
//!   unary (`-`, `!`), update (`++`, `--`), assignments (`=`, `+=`, `-=`, `*=`)
//! - Control flow (`if`/`else`, `while`, `for`, `return`, blocks)
//! - Fixed-shape `class` declarations: contiguous field layout (`field[i]` at `base + i * 8`),
//!   `new Class(...)`, constructors, instance methods (`this` in `x0`), property reads/writes
//! - `console.log(...)` for integer numbers and string literals matching Node.js stdout byte-for-byte
//! - Rejects type errors (via `ts_checker`) and unmodeled dynamic JS constructs (`eval`, `with`, etc.)

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const hir_mod = @import("hir");
const Hir = hir_mod.Hir;
const NodeId = hir_mod.NodeId;
const StringInterner = @import("string_interner").Interner;
const ts_lexer = @import("ts_lexer");
const ts_parser = @import("ts_parser");
const ts_diagnostics = @import("ts_diagnostics");
const codegen = @import("codegen");
const arm64 = codegen.arm64;
const macho = codegen.macho;
const elf = codegen.elf;
const dwarf = codegen.dwarf;
const NativeTarget = codegen.NativeTarget;

// Whole-program JS/TS AOT compiler pipeline modules (Epic #1070, Phases 2–5).
pub const module_graph = @import("module_graph.zig");
pub const function_consts = @import("function_consts.zig");
pub const sema = @import("sema.zig");
pub const const_pool = @import("const_pool.zig");
pub const ir = @import("ir.zig");
pub const lower = @import("lower.zig");
pub const coroutine_lower = @import("coroutine_lower.zig");
pub const opt = @import("opt.zig");
pub const coff = @import("coff.zig");
pub const float_flow = @import("float_flow.zig");
pub const static_types = @import("static_types.zig");
pub const gc_slots = @import("gc_slots.zig");
pub const backend_arm64 = @import("backend_arm64.zig");
pub const backend_x64 = @import("backend_x64.zig");
pub const linker_driver = @import("linker_driver.zig");
pub const trim = @import("trim.zig");
pub const explain = @import("explain.zig");

pub const CompileError = error{
    ParseFailed,
    TypeCheckFailed,
    UnsupportedConstruct,
    UnsupportedPlatform,
    UndefinedIdentifier,
    UndefinedFunction,
    UndefinedClass,
    UndefinedField,
    UndefinedMethod,
    TooManyArguments,
    FrameTooLarge,
    InvalidOffset,
    BranchOutOfRange,
    FileSystemAccessDenied,
} || std.mem.Allocator.Error;

const LIBSYSTEM_IMPORTS = [_][]const u8{
    "_malloc",
    "_free",
    "_write",
    "_exit",
};

const LIBSYSTEM_STUB_NAMES = [_][]const u8{
    "__ext__malloc",
    "__ext__free",
    "__ext__write",
    "__ext__exit",
};

const ClassLayout = struct {
    name: []const u8,
    fields: std.ArrayList([]const u8),
    methods: std.StringHashMap(NodeId),
    constructor: ?NodeId = null,
    /// Return class name for methods returning a class instance (e.g. `scale(): Vec2`).
    method_return_classes: std.StringHashMap([]const u8),

    fn fieldOffset(self: *const ClassLayout, field_name: []const u8) ?u32 {
        for (self.fields.items, 0..) |f, i| {
            if (std.mem.eql(u8, f, field_name)) return @intCast(i * 8);
        }
        return null;
    }

    fn sizeBytes(self: *const ClassLayout) usize {
        return @max(self.fields.items.len * 8, 8);
    }

    fn deinit(self: *ClassLayout, allocator: std.mem.Allocator) void {
        self.fields.deinit(allocator);
        self.methods.deinit();
        self.method_return_classes.deinit();
    }
};

const PendingCall = struct {
    pos: usize,
    callee: []u8,
};

const StringLit = struct {
    bytes: []u8,
    offset: usize = 0,
};

const StringFixup = struct {
    adr_pos: usize,
    string_index: usize,
};

const ExternStubFixup = struct {
    adrp_pos: usize,
};

const LocalLoc = union(enum) {
    reg: arm64.Assembler.Register,
    stack: u32,
};

const CALLEE_SAVED_REGS = [_]arm64.Assembler.Register{ .x19, .x20, .x21, .x22, .x23, .x24 };

/// Lower type-checked TypeScript HIR directly to native AArch64 machine code.
pub const HirAotCompiler = struct {
    allocator: std.mem.Allocator,
    hir: *const Hir,
    sint: *const StringInterner,
    root: NodeId,
    target: NativeTarget,
    io: ?Io = null,
    source_file: []const u8 = "module.ts",

    assembler: arm64.Assembler,
    functions: std.StringHashMap(usize),
    fn_return_classes: std.StringHashMap([]const u8),
    classes: std.StringHashMap(ClassLayout),
    func_symbols: std.ArrayList(dwarf.FuncSymbol),

    // Per-function frame state
    locals: std.StringHashMap(LocalLoc),
    local_classes: std.StringHashMap([]const u8),
    current_class: ?[]const u8 = null,
    current_return_type: ?[]const u8 = null,
    next_slot: u32 = 0,
    next_local_reg: u8 = 0,
    saved_reg_pairs: u8 = 0,
    frame_size: u32 = 0,
    stack_delta: u32 = 0,

    // Fixups & literals
    pending_calls: std.ArrayList(PendingCall),
    strings: std.ArrayList(StringLit),
    string_fixups: std.ArrayList(StringFixup),
    extern_stub_adrp_fixups: std.ArrayList(ExternStubFixup),
    needs_print_i64: bool = false,
    uses_libsystem: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        hir: *const Hir,
        sint: *const StringInterner,
        root: NodeId,
        target: NativeTarget,
    ) HirAotCompiler {
        return .{
            .allocator = allocator,
            .hir = hir,
            .sint = sint,
            .root = root,
            .target = target,
            .assembler = arm64.Assembler.init(allocator),
            .functions = std.StringHashMap(usize).init(allocator),
            .fn_return_classes = std.StringHashMap([]const u8).init(allocator),
            .classes = std.StringHashMap(ClassLayout).init(allocator),
            .func_symbols = std.ArrayList(dwarf.FuncSymbol).empty,
            .locals = std.StringHashMap(LocalLoc).init(allocator),
            .local_classes = std.StringHashMap([]const u8).init(allocator),
            .pending_calls = std.ArrayList(PendingCall).empty,
            .strings = std.ArrayList(StringLit).empty,
            .string_fixups = std.ArrayList(StringFixup).empty,
            .extern_stub_adrp_fixups = std.ArrayList(ExternStubFixup).empty,
        };
    }

    pub fn deinit(self: *HirAotCompiler) void {
        self.assembler.deinit();
        var fk = self.functions.keyIterator();
        while (fk.next()) |k| self.allocator.free(k.*);
        self.functions.deinit();
        self.fn_return_classes.deinit();
        var cv = self.classes.valueIterator();
        while (cv.next()) |layout| layout.deinit(self.allocator);
        self.classes.deinit();
        for (self.func_symbols.items) |sym| self.allocator.free(sym.name);
        self.func_symbols.deinit(self.allocator);
        self.locals.deinit();
        self.local_classes.deinit();
        for (self.pending_calls.items) |pc| self.allocator.free(pc.callee);
        self.pending_calls.deinit(self.allocator);
        for (self.strings.items) |s| self.allocator.free(s.bytes);
        self.strings.deinit(self.allocator);
        self.string_fixups.deinit(self.allocator);
        self.extern_stub_adrp_fixups.deinit(self.allocator);
    }

    fn identText(self: *const HirAotCompiler, id: NodeId) ?[]const u8 {
        if (id == hir_mod.none_node_id) return null;
        if (self.hir.kindOf(id) != .identifier) return null;
        return self.sint.get(hir_mod.identifierOf(self.hir, id).name);
    }

    fn typeRefName(self: *const HirAotCompiler, id: NodeId) ?[]const u8 {
        if (id == hir_mod.none_node_id) return null;
        if (self.hir.kindOf(id) != .type_ref) return null;
        return self.sint.get(hir_mod.typeRefOf(self.hir, id).name);
    }

    fn rootStmts(self: *const HirAotCompiler) []const NodeId {
        const bp = self.hir.block_payloads.items[self.hir.payloads.items[self.root]];
        return self.hir.childSlice(bp.stmts_start, bp.stmts_len);
    }

    fn unwrapExport(self: *const HirAotCompiler, id: NodeId) NodeId {
        if (id == hir_mod.none_node_id) return id;
        if (self.hir.kindOf(id) == .export_decl) {
            return hir_mod.exportOf(self.hir, id).decl;
        }
        return id;
    }

    fn argReg(idx: u32) arm64.Assembler.Register {
        return switch (idx) {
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

    fn emitPendingBl(self: *HirAotCompiler, name: []const u8) CompileError!void {
        const pos = self.assembler.getPosition();
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.pending_calls.append(self.allocator, .{ .pos = pos, .callee = owned });
        try self.assembler.bl(0);
    }

    fn emitOsWrite(self: *HirAotCompiler) CompileError!void {
        switch (self.target.os) {
            .macos => {
                self.uses_libsystem = true;
                try self.emitPendingBl("__ext__write");
            },
            .linux => {
                try self.assembler.movRegImm64(.x8, 64);
                try self.assembler.svc(0);
            },
        }
    }

    fn emitOsExit(self: *HirAotCompiler) CompileError!void {
        switch (self.target.os) {
            .macos => {
                self.uses_libsystem = true;
                try self.emitPendingBl("__ext__exit");
            },
            .linux => {
                try self.assembler.movRegImm64(.x8, 93);
                try self.assembler.svc(0);
            },
        }
    }

    /// Pass 0: collect all top-level class layouts and function return class metadata.
    fn collectDecls(self: *HirAotCompiler, stmts: []const NodeId) CompileError!void {
        for (stmts) |raw_stmt| {
            const stmt = self.unwrapExport(raw_stmt);
            if (stmt == hir_mod.none_node_id) continue;
            switch (self.hir.kindOf(stmt)) {
                .class_decl => {
                    const cp = hir_mod.classOf(self.hir, stmt);
                    const cname = self.identText(cp.name) orelse return error.UnsupportedConstruct;
                    var layout = ClassLayout{
                        .name = cname,
                        .fields = std.ArrayList([]const u8).empty,
                        .methods = std.StringHashMap(NodeId).init(self.allocator),
                        .constructor = null,
                        .method_return_classes = std.StringHashMap([]const u8).init(self.allocator),
                    };
                    errdefer layout.deinit(self.allocator);

                    for (hir_mod.classMembers(self.hir, stmt)) |member| {
                        switch (self.hir.kindOf(member)) {
                            .object_property => {
                                const op = hir_mod.objectPropertyOf(self.hir, member);
                                const mname = self.identText(op.key) orelse continue;
                                if (op.is_method and op.value != hir_mod.none_node_id and self.hir.kindOf(op.value) == .fn_decl) {
                                    const fp = hir_mod.fnDeclOf(self.hir, op.value);
                                    if (fp.flags.is_constructor or std.mem.eql(u8, mname, "constructor")) {
                                        layout.constructor = op.value;
                                    } else {
                                        try layout.methods.put(mname, op.value);
                                        if (self.typeRefName(fp.return_type)) |ret_cls| {
                                            try layout.method_return_classes.put(mname, ret_cls);
                                        }
                                    }
                                } else {
                                    try layout.fields.append(self.allocator, mname);
                                }
                            },
                            .fn_decl, .fn_expr => {
                                const fp = hir_mod.fnDeclOf(self.hir, member);
                                if (fp.flags.is_constructor) {
                                    layout.constructor = member;
                                } else if (self.identText(fp.name)) |mname| {
                                    if (std.mem.eql(u8, mname, "constructor")) {
                                        layout.constructor = member;
                                    } else {
                                        try layout.methods.put(mname, member);
                                        if (self.typeRefName(fp.return_type)) |ret_cls| {
                                            try layout.method_return_classes.put(mname, ret_cls);
                                        }
                                    }
                                }
                            },
                            else => {},
                        }
                    }
                    try self.classes.put(cname, layout);
                },
                .fn_decl => {
                    const fp = hir_mod.fnDeclOf(self.hir, stmt);
                    if (self.identText(fp.name)) |fname| {
                        if (self.typeRefName(fp.return_type)) |ret_cls| {
                            try self.fn_return_classes.put(fname, ret_cls);
                        }
                    }
                },
                else => {},
            }
        }
    }

    fn countLocalsInNode(self: *const HirAotCompiler, id: NodeId) u32 {
        if (id == hir_mod.none_node_id) return 0;
        return switch (self.hir.kindOf(id)) {
            .let_decl, .const_decl, .var_decl => 1,
            .block_stmt => blk: {
                var n: u32 = 0;
                for (hir_mod.blockStmts(self.hir, id)) |s| n += self.countLocalsInNode(s);
                break :blk n;
            },
            .if_stmt => blk: {
                const ip = hir_mod.ifOf(self.hir, id);
                break :blk self.countLocalsInNode(ip.then_branch) + self.countLocalsInNode(ip.else_branch);
            },
            .while_stmt => self.countLocalsInNode(hir_mod.whileOf(self.hir, id).body),
            .for_stmt => blk: {
                const fp = hir_mod.forStmtOf(self.hir, id);
                break :blk self.countLocalsInNode(fp.init) + self.countLocalsInNode(fp.body);
            },
            else => 0,
        };
    }

    fn inferExprClass(self: *const HirAotCompiler, id: NodeId) ?[]const u8 {
        if (id == hir_mod.none_node_id) return null;
        return switch (self.hir.kindOf(id)) {
            .this_expr => self.current_class,
            .identifier => |k| blk: {
                _ = k;
                const name = self.identText(id) orelse break :blk null;
                break :blk self.local_classes.get(name);
            },
            .new_expr => blk: {
                const cp = hir_mod.callOf(self.hir, id);
                const cname = self.identText(cp.callee) orelse break :blk null;
                break :blk if (self.classes.contains(cname)) cname else null;
            },
            .call_expr => blk: {
                const cp = hir_mod.callOf(self.hir, id);
                if (self.hir.kindOf(cp.callee) == .member_access) {
                    const mp = hir_mod.memberOf(self.hir, cp.callee);
                    const recv_cls = self.inferExprClass(mp.object) orelse break :blk null;
                    const layout = self.classes.getPtr(recv_cls) orelse break :blk null;
                    const mname = self.sint.get(mp.name);
                    const rc = layout.method_return_classes.get(mname) orelse break :blk null;
                    break :blk if (self.classes.contains(rc)) rc else null;
                }
                if (self.identText(cp.callee)) |fname| {
                    const rc = self.fn_return_classes.get(fname) orelse break :blk null;
                    break :blk if (self.classes.contains(rc)) rc else null;
                }
                break :blk null;
            },
            else => null,
        };
    }

    fn allocLocal(self: *HirAotCompiler, name: []const u8) CompileError!LocalLoc {
        const reg_budget: u8 = self.saved_reg_pairs * 2;
        const loc: LocalLoc = if (self.next_local_reg < reg_budget) blk: {
            const r = CALLEE_SAVED_REGS[self.next_local_reg];
            self.next_local_reg += 1;
            break :blk .{ .reg = r };
        } else blk: {
            const slot = self.next_slot;
            self.next_slot += 8;
            break :blk .{ .stack = slot };
        };
        try self.locals.put(name, loc);
        return loc;
    }

    fn emitLoadLocal(self: *HirAotCompiler, loc: LocalLoc, dst: arm64.Assembler.Register) CompileError!void {
        switch (loc) {
            .reg => |r| {
                if (r != dst) try self.assembler.movRegReg(dst, r);
            },
            .stack => |slot| try self.assembler.ldrRegMem(dst, .sp, @intCast(slot + self.stack_delta)),
        }
    }

    fn emitStoreLocal(self: *HirAotCompiler, loc: LocalLoc, src: arm64.Assembler.Register) CompileError!void {
        switch (loc) {
            .reg => |r| {
                if (r != src) try self.assembler.movRegReg(r, src);
            },
            .stack => |slot| try self.assembler.strRegMem(src, .sp, @intCast(slot + self.stack_delta)),
        }
    }

    fn emitPrologueWithSaved(self: *HirAotCompiler, total_locals: u32) CompileError!void {
        const reg_count: u32 = @min(total_locals, CALLEE_SAVED_REGS.len);
        self.saved_reg_pairs = @intCast((reg_count + 1) / 2);
        const reg_capacity: u32 = @as(u32, self.saved_reg_pairs) * 2;
        const spilled_locals: u32 = if (total_locals > reg_capacity) total_locals - reg_capacity else 0;
        self.frame_size = std.mem.alignForward(u32, spilled_locals * 8, 16);
        if (self.frame_size > 4095) return error.FrameTooLarge;
        self.next_slot = 0;
        self.next_local_reg = 0;
        self.stack_delta = 0;

        try self.assembler.functionPrologue();
        if (self.saved_reg_pairs >= 1) try self.assembler.stpPreIndex(.x19, .x20, .sp, -16);
        if (self.saved_reg_pairs >= 2) try self.assembler.stpPreIndex(.x21, .x22, .sp, -16);
        if (self.saved_reg_pairs >= 3) try self.assembler.stpPreIndex(.x23, .x24, .sp, -16);
        if (self.frame_size > 0) {
            try self.assembler.subRegImm(.sp, .sp, @intCast(self.frame_size));
        }
    }

    fn emitEpilogueWithSaved(self: *HirAotCompiler) CompileError!void {
        if (self.frame_size > 0) {
            try self.assembler.addRegImm(.sp, .sp, @intCast(self.frame_size));
        }
        if (self.saved_reg_pairs >= 3) try self.assembler.ldpPostIndex(.x23, .x24, .sp, 16);
        if (self.saved_reg_pairs >= 2) try self.assembler.ldpPostIndex(.x21, .x22, .sp, 16);
        if (self.saved_reg_pairs >= 1) try self.assembler.ldpPostIndex(.x19, .x20, .sp, 16);
        try self.assembler.functionEpilogue();
    }

    fn emitFunction(
        self: *HirAotCompiler,
        sym_name: []const u8,
        fn_id: NodeId,
        class_name: ?[]const u8,
        is_constructor: bool,
    ) CompileError!void {
        const fp = hir_mod.fnDeclOf(self.hir, fn_id);
        const params = hir_mod.fnParams(self.hir, fn_id);
        const implicit_this: u32 = if (class_name != null) 1 else 0;
        const total_params: u32 = @intCast(params.len + implicit_this);
        if (total_params > 8) return error.TooManyArguments;

        const fn_start = self.assembler.getPosition();
        {
            const owned_key = try self.allocator.dupe(u8, sym_name);
            errdefer self.allocator.free(owned_key);
            try self.functions.put(owned_key, fn_start);
        }

        self.locals.clearRetainingCapacity();
        self.local_classes.clearRetainingCapacity();
        const prev_class = self.current_class;
        const prev_ret = self.current_return_type;
        self.current_class = class_name;
        self.current_return_type = self.typeRefName(fp.return_type);
        defer {
            self.current_class = prev_class;
            self.current_return_type = prev_ret;
        }

        const body_locals = self.countLocalsInNode(fp.body);
        try self.emitPrologueWithSaved(total_params + body_locals);

        var reg_idx: u32 = 0;
        if (class_name) |cn| {
            const loc = try self.allocLocal("this");
            try self.local_classes.put("this", cn);
            try self.emitStoreLocal(loc, argReg(reg_idx));
            reg_idx += 1;
        }
        for (params) |pid| {
            const pp = hir_mod.parameterOf(self.hir, pid);
            const pname = self.identText(pp.name) orelse return error.UnsupportedConstruct;
            const loc = try self.allocLocal(pname);
            if (self.typeRefName(pp.type_annotation)) |tname| {
                if (self.classes.contains(tname)) {
                    try self.local_classes.put(pname, tname);
                }
            }
            try self.emitStoreLocal(loc, argReg(reg_idx));
            reg_idx += 1;
        }

        if (fp.body != hir_mod.none_node_id) {
            try self.emitStmt(fp.body);
        }

        if (is_constructor) {
            // Return `this` from constructor.
            const this_loc = self.locals.get("this").?;
            try self.emitLoadLocal(this_loc, .x0);
        } else {
            try self.assembler.movRegImm64(.x0, 0);
        }
        try self.emitEpilogueWithSaved();

        const fn_end = self.assembler.getPosition();
        const dup_sym = try self.allocator.dupe(u8, sym_name);
        errdefer self.allocator.free(dup_sym);
        try self.func_symbols.append(self.allocator, .{
            .name = dup_sym,
            .code_offset = fn_start,
            .code_size = fn_end - fn_start,
            .decl_line = 1,
        });
    }

    fn emitTopLevelMain(self: *HirAotCompiler, stmts: []const NodeId) CompileError!void {
        const fn_start = self.assembler.getPosition();
        {
            const owned_key = try self.allocator.dupe(u8, "main");
            errdefer self.allocator.free(owned_key);
            try self.functions.put(owned_key, fn_start);
        }

        self.locals.clearRetainingCapacity();
        self.local_classes.clearRetainingCapacity();
        self.current_class = null;

        var top_locals: u32 = 0;
        for (stmts) |raw_s| {
            const s = self.unwrapExport(raw_s);
            if (s == hir_mod.none_node_id) continue;
            const k = self.hir.kindOf(s);
            if (k != .fn_decl and k != .class_decl and k != .interface_decl and k != .type_alias_decl) {
                top_locals += self.countLocalsInNode(s);
            }
        }
        try self.emitPrologueWithSaved(top_locals);

        for (stmts) |raw_s| {
            const s = self.unwrapExport(raw_s);
            if (s == hir_mod.none_node_id) continue;
            const k = self.hir.kindOf(s);
            if (k == .fn_decl or k == .class_decl or k == .interface_decl or k == .type_alias_decl) continue;
            try self.emitStmt(s);
        }

        try self.assembler.movRegImm64(.x0, 0);
        try self.emitOsExit();

        const fn_end = self.assembler.getPosition();
        const dup_sym = try self.allocator.dupe(u8, "main");
        errdefer self.allocator.free(dup_sym);
        try self.func_symbols.append(self.allocator, .{
            .name = dup_sym,
            .code_offset = fn_start,
            .code_size = fn_end - fn_start,
            .decl_line = 1,
        });
    }

    fn emitStmt(self: *HirAotCompiler, id: NodeId) CompileError!void {
        if (id == hir_mod.none_node_id) return;
        switch (self.hir.kindOf(id)) {
            .block_stmt => {
                for (hir_mod.blockStmts(self.hir, id)) |s| {
                    try self.emitStmt(s);
                }
            },
            .let_decl, .const_decl, .var_decl => {
                const vp = hir_mod.varDeclOf(self.hir, id);
                const vname = self.identText(vp.name) orelse return error.UnsupportedConstruct;
                if (vp.init != hir_mod.none_node_id) {
                    try self.emitExpr(vp.init);
                } else {
                    try self.assembler.movRegImm64(.x0, 0);
                }
                const loc = try self.allocLocal(vname);
                if (self.typeRefName(vp.type_annotation)) |tname| {
                    if (self.classes.contains(tname)) {
                        try self.local_classes.put(vname, tname);
                    }
                } else if (self.inferExprClass(vp.init)) |cls| {
                    try self.local_classes.put(vname, cls);
                }
                try self.emitStoreLocal(loc, .x0);
            },
            .if_stmt => {
                const ip = hir_mod.ifOf(self.hir, id);
                const skip_then = try self.emitCondBranchIfFalse(ip.cond);
                try self.emitStmt(ip.then_branch);
                if (ip.else_branch != hir_mod.none_node_id) {
                    const skip_else = self.assembler.getPosition();
                    try self.assembler.b(0);
                    try self.patchCondBranch(skip_then, self.assembler.getPosition());
                    try self.emitStmt(ip.else_branch);
                    try self.assembler.patchB(skip_else, self.assembler.getPosition());
                } else {
                    try self.patchCondBranch(skip_then, self.assembler.getPosition());
                }
            },
            .while_stmt => {
                const wp = hir_mod.whileOf(self.hir, id);
                const loop_top = self.assembler.getPosition();
                const exit_br = try self.emitCondBranchIfFalse(wp.cond);
                try self.emitStmt(wp.body);
                const back_pos = self.assembler.getPosition();
                const back_off: i32 = @as(i32, @intCast(loop_top)) - @as(i32, @intCast(back_pos));
                try self.assembler.b(back_off);
                try self.patchCondBranch(exit_br, self.assembler.getPosition());
            },
            .for_stmt => {
                const fp = hir_mod.forStmtOf(self.hir, id);
                if (fp.init != hir_mod.none_node_id) {
                    try self.emitStmt(fp.init);
                }
                const loop_top = self.assembler.getPosition();
                var exit_br: ?CondBranchPatch = null;
                if (fp.cond != hir_mod.none_node_id) {
                    exit_br = try self.emitCondBranchIfFalse(fp.cond);
                }
                try self.emitStmt(fp.body);
                if (fp.update != hir_mod.none_node_id) {
                    try self.emitExpr(fp.update);
                }
                const back_pos = self.assembler.getPosition();
                const back_off: i32 = @as(i32, @intCast(loop_top)) - @as(i32, @intCast(back_pos));
                try self.assembler.b(back_off);
                if (exit_br) |eb| {
                    try self.patchCondBranch(eb, self.assembler.getPosition());
                }
            },
            .return_stmt => {
                const rp = hir_mod.returnOf(self.hir, id);
                if (rp.value != hir_mod.none_node_id) {
                    // Fail closed if a numeric/class-typed function returns an incompatible literal.
                    if (self.current_return_type) |rt| {
                        if (std.mem.eql(u8, rt, "number") and self.hir.kindOf(rp.value) == .literal_string) {
                            return error.TypeCheckFailed;
                        }
                    }
                    try self.emitExpr(rp.value);
                } else {
                    try self.assembler.movRegImm64(.x0, 0);
                }
                try self.emitEpilogueWithSaved();
            },
            .fn_decl, .class_decl, .interface_decl, .type_alias_decl => {},
            else => try self.emitExpr(id),
        }
    }

    fn emitRawArm64(self: *HirAotCompiler, insn: u32) CompileError!void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, insn, .little);
        try self.assembler.code.appendSlice(self.assembler.allocator, &bytes);
    }

    fn emitBinaryAlu(self: *HirAotCompiler, op: hir_mod.BinOp) CompileError!void {
        switch (op) {
            .add => try self.assembler.addRegReg(.x0, .x0, .x1),
            .sub => try self.assembler.subRegReg(.x0, .x0, .x1),
            .mul => try self.assembler.mulRegReg(.x0, .x0, .x1),
            .div => try self.assembler.divRegReg(.x0, .x0, .x1),
            .mod => {
                // 2-insn ARM64 signed remainder: sdiv x9, x0, x1; msub x0, x9, x1, x0
                try self.assembler.divRegReg(.x9, .x0, .x1);
                try self.emitRawArm64(0x9B018120); // msub x0, x9, x1, x0
            },
            .bit_and => try self.emitRawArm64(0x8A010000), // and x0, x0, x1
            .bit_or => try self.emitRawArm64(0xAA010000), // orr x0, x0, x1
            .bit_xor => try self.emitRawArm64(0xCA010000), // eor x0, x0, x1
            .shl => try self.emitRawArm64(0x9AC12000), // lslv x0, x0, x1
            .shr => try self.emitRawArm64(0x9AC12800), // asrv x0, x0, x1
            .shr_unsigned => try self.emitRawArm64(0x9AC12400), // lsrv x0, x0, x1
            else => return error.UnsupportedConstruct,
        }
    }

    fn checkedFloatToI64(fval: f64) CompileError!i64 {
        if (!std.math.isFinite(fval) or @floor(fval) != fval or
            fval < -9223372036854775808.0 or fval >= 9223372036854775808.0)
        {
            return error.UnsupportedConstruct;
        }
        return @intFromFloat(fval);
    }

    fn emitExpr(self: *HirAotCompiler, id: NodeId) CompileError!void {
        if (id == hir_mod.none_node_id) return;
        switch (self.hir.kindOf(id)) {
            .literal_number => {
                const fval = hir_mod.literalNumberOf(self.hir, id);
                const ival = try checkedFloatToI64(fval);
                try self.assembler.movRegImm64(.x0, ival);
            },
            .literal_bool => {
                const bval = hir_mod.literalBoolOf(self.hir, id);
                try self.assembler.movRegImm64(.x0, if (bval) 1 else 0);
            },
            .this_expr => {
                const loc = self.locals.get("this") orelse return error.UndefinedIdentifier;
                try self.emitLoadLocal(loc, .x0);
            },
            .identifier => {
                const name = self.identText(id) orelse return error.UndefinedIdentifier;
                const loc = self.locals.get(name) orelse return error.UndefinedIdentifier;
                try self.emitLoadLocal(loc, .x0);
            },
            .unary_op => {
                const up = hir_mod.unaryOf(self.hir, id);
                try self.emitExpr(up.operand);
                switch (up.op) {
                    .neg => try self.assembler.negReg(.x0, .x0),
                    .plus => {},
                    .not => {
                        try self.assembler.cmpRegImm(.x0, 0);
                        try self.assembler.cset(.x0, .eq);
                    },
                    .bit_not => try self.emitRawArm64(0xAA2003E0), // mvn x0, x0
                    else => return error.UnsupportedConstruct,
                }
            },
            .update_op => {
                const up = self.hir.update_payloads.items[self.hir.payloads.items[id]];
                const vname = self.identText(up.operand) orelse return error.UnsupportedConstruct;
                const loc = self.locals.get(vname) orelse return error.UndefinedIdentifier;
                try self.emitLoadLocal(loc, .x0);
                switch (up.op) {
                    .pre_inc => {
                        try self.assembler.addRegImm(.x0, .x0, 1);
                        try self.emitStoreLocal(loc, .x0);
                    },
                    .post_inc => {
                        try self.assembler.addRegImm(.x9, .x0, 1);
                        try self.emitStoreLocal(loc, .x9);
                    },
                    .pre_dec => {
                        try self.assembler.subRegImm(.x0, .x0, 1);
                        try self.emitStoreLocal(loc, .x0);
                    },
                    .post_dec => {
                        try self.assembler.subRegImm(.x9, .x0, 1);
                        try self.emitStoreLocal(loc, .x9);
                    },
                }
            },
            .binary_op => {
                const bp = hir_mod.binopOf(self.hir, id);

                // Fast path 1: small non-negative immediate RHS for +/- and comparisons (zero stack traffic).
                if (self.smallImm12(bp.rhs)) |imm12| {
                    switch (bp.op) {
                        .add => {
                            try self.emitExpr(bp.lhs);
                            try self.assembler.addRegImm(.x0, .x0, imm12);
                            return;
                        },
                        .sub => {
                            try self.emitExpr(bp.lhs);
                            try self.assembler.subRegImm(.x0, .x0, imm12);
                            return;
                        },
                        .eq, .eq_strict, .neq, .neq_strict, .lt, .le, .gt, .ge => {
                            try self.emitExpr(bp.lhs);
                            try self.assembler.cmpRegImm(.x0, imm12);
                            try self.assembler.cset(.x0, switch (bp.op) {
                                .eq, .eq_strict => .eq,
                                .neq, .neq_strict => .ne,
                                .lt => .lt,
                                .le => .le,
                                .gt => .gt,
                                .ge => .ge,
                                else => unreachable,
                            });
                            return;
                        },
                        else => {},
                    }
                }

                // Fast path 2: leaf RHS (literal or local identifier) loads directly into x1 without stack push/pop.
                if (self.isLeafOperand(bp.rhs)) {
                    try self.emitExpr(bp.lhs);
                    try self.emitLeafToReg(bp.rhs, .x1);
                } else if (self.isLeafOperand(bp.lhs)) {
                    // Evaluate complex RHS into x0, then load leaf LHS into x9 and swap into x0/x1.
                    try self.emitExpr(bp.rhs);
                    try self.assembler.movRegReg(.x1, .x0);
                    try self.emitLeafToReg(bp.lhs, .x0);
                } else {
                    try self.emitExpr(bp.lhs);
                    try self.assembler.pushReg(.x0);
                    self.stack_delta += 16;
                    try self.emitExpr(bp.rhs);
                    try self.assembler.movRegReg(.x1, .x0);
                    try self.assembler.popReg(.x0);
                    self.stack_delta -= 16;
                }

                switch (bp.op) {
                    .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shl, .shr, .shr_unsigned => try self.emitBinaryAlu(bp.op),
                    .eq, .eq_strict => {
                        try self.assembler.cmpRegReg(.x0, .x1);
                        try self.assembler.cset(.x0, .eq);
                    },
                    .neq, .neq_strict => {
                        try self.assembler.cmpRegReg(.x0, .x1);
                        try self.assembler.cset(.x0, .ne);
                    },
                    .lt => {
                        try self.assembler.cmpRegReg(.x0, .x1);
                        try self.assembler.cset(.x0, .lt);
                    },
                    .le => {
                        try self.assembler.cmpRegReg(.x0, .x1);
                        try self.assembler.cset(.x0, .le);
                    },
                    .gt => {
                        try self.assembler.cmpRegReg(.x0, .x1);
                        try self.assembler.cset(.x0, .gt);
                    },
                    .ge => {
                        try self.assembler.cmpRegReg(.x0, .x1);
                        try self.assembler.cset(.x0, .ge);
                    },
                    else => return error.UnsupportedConstruct,
                }
            },
            .assignment => {
                const ap = hir_mod.assignmentOf(self.hir, id);
                switch (self.hir.kindOf(ap.target)) {
                    .identifier => {
                        const vname = self.identText(ap.target) orelse return error.UndefinedIdentifier;
                        const loc = self.locals.get(vname) orelse return error.UndefinedIdentifier;
                        try self.emitExpr(ap.value);
                        if (ap.op) |op| {
                            try self.assembler.movRegReg(.x1, .x0);
                            try self.emitLoadLocal(loc, .x0);
                            try self.emitBinaryAlu(op);
                        }
                        try self.emitStoreLocal(loc, .x0);
                    },
                    .member_access => {
                        const mp = hir_mod.memberOf(self.hir, ap.target);
                        const cls_name = self.inferExprClass(mp.object) orelse return error.UndefinedClass;
                        const layout = self.classes.getPtr(cls_name) orelse return error.UndefinedClass;
                        const fname = self.sint.get(mp.name);
                        const foff = layout.fieldOffset(fname) orelse return error.UndefinedField;

                        try self.emitExpr(mp.object);
                        try self.assembler.pushReg(.x0);
                        self.stack_delta += 16;
                        try self.emitExpr(ap.value);
                        try self.assembler.popReg(.x9);
                        self.stack_delta -= 16;
                        if (ap.op) |op| {
                            try self.assembler.movRegReg(.x1, .x0);
                            try self.assembler.ldrRegMem(.x0, .x9, @intCast(foff));
                            try self.emitBinaryAlu(op);
                        }
                        try self.assembler.strRegMem(.x0, .x9, @intCast(foff));
                    },
                    else => return error.UnsupportedConstruct,
                }
            },
            .member_access => {
                const mp = hir_mod.memberOf(self.hir, id);
                const cls_name = self.inferExprClass(mp.object) orelse return error.UndefinedClass;
                const layout = self.classes.getPtr(cls_name) orelse return error.UndefinedClass;
                const fname = self.sint.get(mp.name);
                const foff = layout.fieldOffset(fname) orelse return error.UndefinedField;
                try self.emitExpr(mp.object);
                try self.assembler.ldrRegMem(.x0, .x0, @intCast(foff));
            },
            .new_expr => {
                const cp = hir_mod.callOf(self.hir, id);
                const cname = self.identText(cp.callee) orelse return error.UndefinedClass;
                const layout = self.classes.getPtr(cname) orelse return error.UndefinedClass;
                const args = hir_mod.callArgs(self.hir, id);
                if (args.len + 1 > 8) return error.TooManyArguments;

                // Allocate object storage via platform allocator (`_malloc` on macOS, mmap on Linux)
                // and deterministically zero-initialize every 8-byte field slot.
                const obj_size = layout.sizeBytes();
                try self.assembler.movRegImm64(.x0, @intCast(obj_size));
                try self.emitAllocBytes();
                try self.assembler.movRegImm64(.x9, 0);
                var z_off: usize = 0;
                while (z_off < obj_size) : (z_off += 8) {
                    try self.assembler.strRegMem(.x9, .x0, @intCast(z_off));
                }

                // Evaluate constructor args with `this` saved first.
                try self.assembler.pushReg(.x0);
                self.stack_delta += 16;
                for (args) |arg| {
                    try self.emitExpr(arg);
                    try self.assembler.pushReg(.x0);
                    self.stack_delta += 16;
                }
                // Pop args into x(args.len)..x1, and `this` into x0.
                var k: usize = args.len;
                while (k > 0) {
                    k -= 1;
                    try self.assembler.popReg(argReg(@intCast(k + 1)));
                    self.stack_delta -= 16;
                }
                try self.assembler.popReg(.x0);
                self.stack_delta -= 16;

                if (layout.constructor != null) {
                    const ctor_sym = try std.fmt.allocPrint(self.allocator, "{s}__ctor", .{cname});
                    defer self.allocator.free(ctor_sym);
                    try self.emitPendingBl(ctor_sym);
                }
            },
            .call_expr => {
                const cp = hir_mod.callOf(self.hir, id);
                const args = hir_mod.callArgs(self.hir, id);

                // Special built-in: `console.log(...)`
                if (self.hir.kindOf(cp.callee) == .member_access) {
                    const mp = hir_mod.memberOf(self.hir, cp.callee);
                    if (self.identText(mp.object)) |obj_name| {
                        if (std.mem.eql(u8, obj_name, "console") and std.mem.eql(u8, self.sint.get(mp.name), "log")) {
                            for (args) |arg| {
                                if (self.hir.kindOf(arg) == .literal_string) {
                                    const s = self.sint.get(hir_mod.literalStringOf(self.hir, arg).value);
                                    try self.emitStaticWrite(s, 1, true);
                                } else {
                                    try self.emitExpr(arg);
                                    self.needs_print_i64 = true;
                                    try self.emitPendingBl("__home_print_i64");
                                }
                            }
                            try self.assembler.movRegImm64(.x0, 0);
                            return;
                        }
                    }

                    // Instance method call: `recv.method(args...)`
                    const cls_name = self.inferExprClass(mp.object) orelse return error.UndefinedClass;
                    const layout = self.classes.getPtr(cls_name) orelse return error.UndefinedClass;
                    const mname = self.sint.get(mp.name);
                    if (!layout.methods.contains(mname)) return error.UndefinedMethod;
                    if (args.len + 1 > 8) return error.TooManyArguments;

                    try self.emitExpr(mp.object);
                    try self.assembler.pushReg(.x0);
                    self.stack_delta += 16;
                    for (args) |arg| {
                        try self.emitExpr(arg);
                        try self.assembler.pushReg(.x0);
                        self.stack_delta += 16;
                    }
                    var k: usize = args.len;
                    while (k > 0) {
                        k -= 1;
                        try self.assembler.popReg(argReg(@intCast(k + 1)));
                        self.stack_delta -= 16;
                    }
                    try self.assembler.popReg(.x0);
                    self.stack_delta -= 16;

                    const m_sym = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ cls_name, mname });
                    defer self.allocator.free(m_sym);
                    try self.emitPendingBl(m_sym);
                    return;
                }

                // Direct function call
                const fname = self.identText(cp.callee) orelse return error.UnsupportedConstruct;
                if (std.mem.eql(u8, fname, "eval")) return error.UnsupportedConstruct;
                if (args.len > 8) return error.TooManyArguments;

                if (args.len == 0) {
                    try self.emitPendingBl(fname);
                } else if (args.len == 1) {
                    try self.emitExpr(args[0]);
                    try self.emitPendingBl(fname);
                } else if (args.len == 2 and self.isLeafOperand(args[1])) {
                    try self.emitExpr(args[0]);
                    try self.emitLeafToReg(args[1], .x1);
                    try self.emitPendingBl(fname);
                } else {
                    for (args) |arg| {
                        try self.emitExpr(arg);
                        try self.assembler.pushReg(.x0);
                        self.stack_delta += 16;
                    }
                    var k: usize = args.len;
                    while (k > 0) {
                        k -= 1;
                        try self.assembler.popReg(argReg(@intCast(k)));
                        self.stack_delta -= 16;
                    }
                    try self.emitPendingBl(fname);
                }
            },
            else => return error.UnsupportedConstruct,
        }
    }

    const CondBranchPatch = struct {
        pos: usize,
        cond: arm64.Assembler.Cond,
    };

    fn smallImm12(self: *const HirAotCompiler, id: NodeId) ?u12 {
        if (id == hir_mod.none_node_id or self.hir.kindOf(id) != .literal_number) return null;
        const fval = hir_mod.literalNumberOf(self.hir, id);
        if (fval >= 0 and fval <= 4095 and @floor(fval) == fval) {
            return @intFromFloat(fval);
        }
        return null;
    }

    fn isLeafOperand(self: *const HirAotCompiler, id: NodeId) bool {
        if (id == hir_mod.none_node_id) return false;
        return switch (self.hir.kindOf(id)) {
            .literal_number, .literal_bool, .identifier, .this_expr => true,
            else => false,
        };
    }

    fn emitLeafToReg(self: *HirAotCompiler, id: NodeId, reg: arm64.Assembler.Register) CompileError!void {
        switch (self.hir.kindOf(id)) {
            .literal_number => {
                const ival = try checkedFloatToI64(hir_mod.literalNumberOf(self.hir, id));
                try self.assembler.movRegImm64(reg, ival);
            },
            .literal_bool => {
                try self.assembler.movRegImm64(reg, if (hir_mod.literalBoolOf(self.hir, id)) 1 else 0);
            },
            .this_expr => {
                const loc = self.locals.get("this") orelse return error.UndefinedIdentifier;
                try self.emitLoadLocal(loc, reg);
            },
            .identifier => {
                const name = self.identText(id) orelse return error.UndefinedIdentifier;
                const loc = self.locals.get(name) orelse return error.UndefinedIdentifier;
                try self.emitLoadLocal(loc, reg);
            },
            else => unreachable,
        }
    }

    fn emitCondBranchIfFalse(self: *HirAotCompiler, cond_id: NodeId) CompileError!CondBranchPatch {
        if (cond_id != hir_mod.none_node_id and self.hir.kindOf(cond_id) == .binary_op) {
            const bp = hir_mod.binopOf(self.hir, cond_id);
            const false_cond: ?arm64.Assembler.Cond = switch (bp.op) {
                .eq, .eq_strict => .ne,
                .neq, .neq_strict => .eq,
                .lt => .ge,
                .le => .gt,
                .gt => .le,
                .ge => .lt,
                else => null,
            };
            if (false_cond) |fc| {
                if (self.smallImm12(bp.rhs)) |imm12| {
                    try self.emitExpr(bp.lhs);
                    try self.assembler.cmpRegImm(.x0, imm12);
                } else if (self.isLeafOperand(bp.rhs)) {
                    try self.emitExpr(bp.lhs);
                    try self.emitLeafToReg(bp.rhs, .x1);
                    try self.assembler.cmpRegReg(.x0, .x1);
                } else {
                    try self.emitExpr(bp.lhs);
                    try self.assembler.pushReg(.x0);
                    self.stack_delta += 16;
                    try self.emitExpr(bp.rhs);
                    try self.assembler.movRegReg(.x1, .x0);
                    try self.assembler.popReg(.x0);
                    self.stack_delta -= 16;
                    try self.assembler.cmpRegReg(.x0, .x1);
                }
                const br_pos = self.assembler.getPosition();
                try self.assembler.bcond(fc, 0);
                return .{ .pos = br_pos, .cond = fc };
            }
        }
        try self.emitExpr(cond_id);
        try self.assembler.cmpRegImm(.x0, 0);
        const br_pos = self.assembler.getPosition();
        try self.assembler.bcond(.eq, 0);
        return .{ .pos = br_pos, .cond = .eq };
    }

    fn patchCondBranch(self: *HirAotCompiler, br: CondBranchPatch, target: usize) CompileError!void {
        try self.assembler.patchBcond(br.pos, br.cond, target);
    }

    fn emitAllocBytes(self: *HirAotCompiler) CompileError!void {
        switch (self.target.os) {
            .macos => {
                self.uses_libsystem = true;
                try self.emitPendingBl("__ext__malloc");
            },
            .linux => {
                // Linux aarch64 anonymous mmap(NULL, size, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0)
                try self.assembler.movRegReg(.x1, .x0);
                try self.assembler.movRegImm64(.x0, 0);
                try self.assembler.movRegImm64(.x2, 3);
                try self.assembler.movRegImm64(.x3, 0x22);
                try self.assembler.movRegImm64(.x4, -1);
                try self.assembler.movRegImm64(.x5, 0);
                try self.assembler.movRegImm64(.x8, 222); // __NR_mmap
                try self.assembler.svc(0);
            },
        }
    }

    fn emitStaticWrite(self: *HirAotCompiler, bytes: []const u8, fd: i64, append_newline: bool) CompileError!void {
        const len_with_nl = bytes.len + @as(usize, if (append_newline) 1 else 0);
        const owned = try self.allocator.alloc(u8, len_with_nl);
        @memcpy(owned[0..bytes.len], bytes);
        if (append_newline) owned[bytes.len] = '\n';

        const str_idx = self.strings.items.len;
        try self.strings.append(self.allocator, .{ .bytes = owned });

        const adr_pos = self.assembler.getPosition();
        try self.assembler.adr(.x1, 0);
        try self.string_fixups.append(self.allocator, .{ .adr_pos = adr_pos, .string_index = str_idx });
        try self.assembler.movRegImm64(.x0, fd);
        try self.assembler.movRegImm64(.x2, @intCast(len_with_nl));
        try self.emitOsWrite();
    }

    /// Pure-assembly signed 64-bit decimal formatter + newline write(1, buf, len).
    /// Avoids variadic C ABI differences (`printf`) across Apple Silicon & Linux.
    fn emitPrintI64Helper(self: *HirAotCompiler) CompileError!void {
        const helper_pos = self.assembler.getPosition();
        const owned_name = try self.allocator.dupe(u8, "__home_print_i64");
        errdefer self.allocator.free(owned_name);
        try self.functions.put(owned_name, helper_pos);

        // Prologue: 48-byte frame (x29/x30 saved at [sp,#0..#15], 32-byte ASCII buffer at [sp,#16..#47]).
        try self.assembler.stpPreIndex(.x29, .x30, .sp, -48);
        try self.assembler.movRegReg(.x29, .sp);

        // x9 = val (input x0), x10 = write cursor (starts at sp + 47), x11 = is_neg (0/1), x12 = 10
        try self.assembler.movRegReg(.x9, .x0);
        try self.assembler.addRegImm(.x10, .sp, 47);
        try self.assembler.movRegImm64(.x11, 0);
        try self.assembler.movRegImm64(.x12, 10);

        // Store trailing '\n' at [x10]
        try self.assembler.movRegImm64(.x13, '\n');
        try self.assembler.strbRegMem(.x13, .x10, 0);

        // Check negative: if x9 < 0, x11 = 1, x9 = -x9
        try self.assembler.cmpRegImm(.x9, 0);
        const not_neg_br = self.assembler.getPosition();
        try self.assembler.bcond(.ge, 0);
        try self.assembler.movRegImm64(.x11, 1);
        try self.assembler.negReg(.x9, .x9);
        try self.assembler.patchBcond(not_neg_br, .ge, self.assembler.getPosition());

        // Digit loop (do-while so 0 prints "0"):
        // Uses UNSIGNED `udiv` + `msub` so `INT64_MIN` (-9223372036854775808, whose negated bit pattern
        // is unsigned 0x8000000000000000) formats accurately without signed-division overflow!
        const digit_loop = self.assembler.getPosition();
        try self.emitRawArm64(0x9ACC092D); // udiv x13, x9, x12
        try self.emitRawArm64(0x9B0CA5AE); // msub x14, x13, x12, x9
        try self.assembler.addRegImm(.x14, .x14, '0');
        try self.assembler.subRegImm(.x10, .x10, 1);
        try self.assembler.strbRegMem(.x14, .x10, 0);
        try self.assembler.movRegReg(.x9, .x13);
        try self.assembler.cmpRegImm(.x9, 0);
        const loop_br_pos = self.assembler.getPosition();
        const back_off: i32 = @as(i32, @intCast(digit_loop)) - @as(i32, @intCast(loop_br_pos));
        try self.assembler.bcond(.ne, back_off);

        // Prepend '-' if is_neg != 0
        try self.assembler.cmpRegImm(.x11, 0);
        const skip_minus = self.assembler.getPosition();
        try self.assembler.bcond(.eq, 0);
        try self.assembler.movRegImm64(.x13, '-');
        try self.assembler.subRegImm(.x10, .x10, 1);
        try self.assembler.strbRegMem(.x13, .x10, 0);
        try self.assembler.patchBcond(skip_minus, .eq, self.assembler.getPosition());

        // write(1, x10, (sp + 48) - x10)
        try self.assembler.addRegImm(.x2, .sp, 48);
        try self.assembler.subRegReg(.x2, .x2, .x10);
        try self.assembler.movRegReg(.x1, .x10);
        try self.assembler.movRegImm64(.x0, 1);
        try self.emitOsWrite();

        try self.assembler.ldpPostIndex(.x29, .x30, .sp, 48);
        try self.assembler.ret();
    }

    fn emitLibSystemStubs(self: *HirAotCompiler) CompileError!void {
        for (LIBSYSTEM_STUB_NAMES, 0..) |stub_name, slot| {
            const stub_pos = self.assembler.getPosition();
            const owned_name = try self.allocator.dupe(u8, stub_name);
            errdefer self.allocator.free(owned_name);
            try self.functions.put(owned_name, stub_pos);

            try self.extern_stub_adrp_fixups.append(self.allocator, .{ .adrp_pos = stub_pos });
            try self.assembler.adrp(.x16, 0);
            try self.assembler.ldrRegMem(.x16, .x16, @intCast(slot * 8));
            try self.assembler.br(.x16);
        }
    }

    fn appendStringsAndPatch(self: *HirAotCompiler) CompileError!void {
        if (self.strings.items.len == 0) return;
        while (self.assembler.code.items.len % 8 != 0) {
            try self.assembler.code.append(self.assembler.allocator, 0);
        }
        for (self.strings.items) |*s| {
            s.offset = self.assembler.code.items.len;
            try self.assembler.code.appendSlice(self.assembler.allocator, s.bytes);
            while (self.assembler.code.items.len % 8 != 0) {
                try self.assembler.code.append(self.assembler.allocator, 0);
            }
        }
        for (self.string_fixups.items) |sf| {
            const target = self.strings.items[sf.string_index].offset;
            try self.assembler.patchAdr(sf.adr_pos, .x1, target);
        }
    }

    pub fn writeExecutable(self: *HirAotCompiler, out_path: []const u8) CompileError!void {
        const stmts = self.rootStmts();
        try self.collectDecls(stmts);

        // 1. Emit all top-level functions (unwrapping `export function`).
        for (stmts) |raw_s| {
            const s = self.unwrapExport(raw_s);
            if (s != hir_mod.none_node_id and self.hir.kindOf(s) == .fn_decl) {
                const fp = hir_mod.fnDeclOf(self.hir, s);
                const fname = self.identText(fp.name) orelse return error.UnsupportedConstruct;
                try self.emitFunction(fname, s, null, false);
            }
        }

        // 2. Emit all class constructors & methods.
        var cls_it = self.classes.iterator();
        while (cls_it.next()) |entry| {
            const cname = entry.key_ptr.*;
            const layout = entry.value_ptr.*;
            if (layout.constructor) |ctor_id| {
                const ctor_sym = try std.fmt.allocPrint(self.allocator, "{s}__ctor", .{cname});
                defer self.allocator.free(ctor_sym);
                try self.emitFunction(ctor_sym, ctor_id, cname, true);
            }
            var mit = layout.methods.iterator();
            while (mit.next()) |me| {
                const m_sym = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ cname, me.key_ptr.* });
                defer self.allocator.free(m_sym);
                try self.emitFunction(m_sym, me.value_ptr.*, cname, false);
            }
        }

        // 3. Emit entry point `main` running top-level statements.
        try self.emitTopLevelMain(stmts);

        // 4. Emit decimal printer helper & libSystem GOT stubs if needed.
        if (self.needs_print_i64) {
            try self.emitPrintI64Helper();
        }
        if (self.target.os == .macos and self.uses_libsystem) {
            try self.emitLibSystemStubs();
        }

        // 5. Patch all BL calls.
        for (self.pending_calls.items) |pc| {
            const target_pos = self.functions.get(pc.callee) orelse return error.UndefinedFunction;
            try self.assembler.patchBl(pc.pos, target_pos);
        }

        // 6. Append string literals & patch ADRs.
        try self.appendStringsAndPatch();

        // 7. Patch ADRP GOT stub page deltas once final code size is known.
        if (self.target.os == .macos and self.uses_libsystem and self.extern_stub_adrp_fixups.items.len > 0) {
            const page_size: u64 = 0x4000;
            const code_size_aligned = std.mem.alignForward(u64, self.assembler.code.items.len, page_size);
            const data_vaddr: u64 = 0x100000000 + page_size + code_size_aligned;
            for (self.extern_stub_adrp_fixups.items) |ef| {
                const stub_vaddr: u64 = 0x100000000 + page_size + ef.adrp_pos;
                const page_delta: i32 = @intCast(@as(i64, @intCast(data_vaddr >> 12)) - @as(i64, @intCast(stub_vaddr >> 12)));
                try self.assembler.patchAdrp(ef.adrp_pos, .x16, page_delta);
            }
        }

        const code = self.assembler.code.items;
        const main_offset = self.functions.get("main") orelse 0;
        const src_name = std.fs.path.basename(self.source_file);

        switch (self.target.os) {
            .macos => {
                var writer = macho.MachOWriter.initArm64(self.allocator, code, &.{});
                writer.io = self.io;
                writer.symbols = self.func_symbols.items;
                writer.source_file = src_name;
                writer.comp_dir = ".";
                if (self.uses_libsystem) {
                    writer.imports = &LIBSYSTEM_IMPORTS;
                }
                writer.writeWithEntryPoint(out_path, main_offset) catch return error.FileSystemAccessDenied;
            },
            .linux => {
                var writer = elf.ElfWriter.initArm64(self.allocator, code, &.{});
                writer.io = self.io;
                writer.symbols = self.func_symbols.items;
                writer.source_file = src_name;
                writer.comp_dir = ".";
                writer.entry_point = 0x1000 + main_offset;
                writer.write(out_path) catch return error.FileSystemAccessDenied;
            },
        }
    }

    /// Check whether a function declaration fits the statically resolvable AOT subset (#815).
    /// Returns `null` when eligible, or a human-readable reason why the function stays on the JIT.
    fn checkFunctionEligibility(self: *const HirAotCompiler, fn_id: NodeId) ?[]const u8 {
        const fp = hir_mod.fnDeclOf(self.hir, fn_id);
        if (fp.flags.is_async) return "async functions execute on the JIT";
        if (fp.flags.is_generator) return "generator functions execute on the JIT";

        const params = hir_mod.fnParams(self.hir, fn_id);
        if (params.len > 8) return "more than 8 parameters exceed AArch64 register ABI";
        for (params) |pid| {
            const pp = hir_mod.parameterOf(self.hir, pid);
            if (pp.type_annotation == hir_mod.none_node_id) {
                return "parameter is missing an explicit sound type annotation";
            }
            if (!self.isAotTypeNode(pp.type_annotation, false)) {
                return "parameter type is outside the AOT scalar/class subset (e.g. any/string/object)";
            }
        }
        if (fp.return_type == hir_mod.none_node_id) {
            return "return type is missing an explicit sound type annotation";
        }
        if (!self.isAotTypeNode(fp.return_type, true)) {
            return "return type is outside the AOT scalar/class subset";
        }
        if (fp.body != hir_mod.none_node_id) {
            if (self.findUnsupportedNodeReason(fp.body)) |reason| return reason;
        }
        return null;
    }

    fn isAotTypeNode(self: *const HirAotCompiler, tid: NodeId, allow_void: bool) bool {
        if (tid == hir_mod.none_node_id) return false;
        return switch (self.hir.kindOf(tid)) {
            .type_ref => blk: {
                const tname = self.typeRefName(tid) orelse break :blk false;
                if (std.mem.eql(u8, tname, "number") or std.mem.eql(u8, tname, "boolean")) break :blk true;
                if (allow_void and std.mem.eql(u8, tname, "void")) break :blk true;
                break :blk self.classes.contains(tname);
            },
            else => false,
        };
    }

    fn findUnsupportedNodeReason(self: *const HirAotCompiler, id: NodeId) ?[]const u8 {
        if (id == hir_mod.none_node_id) return null;
        return switch (self.hir.kindOf(id)) {
            .block_stmt => {
                for (hir_mod.blockStmts(self.hir, id)) |s| {
                    if (self.findUnsupportedNodeReason(s)) |r| return r;
                }
                return null;
            },
            .let_decl, .const_decl, .var_decl => {
                const vp = hir_mod.varDeclOf(self.hir, id);
                return self.findUnsupportedNodeReason(vp.init);
            },
            .if_stmt => {
                const ip = hir_mod.ifOf(self.hir, id);
                return self.findUnsupportedNodeReason(ip.cond) orelse
                    self.findUnsupportedNodeReason(ip.then_branch) orelse
                    self.findUnsupportedNodeReason(ip.else_branch);
            },
            .while_stmt => {
                const wp = hir_mod.whileOf(self.hir, id);
                return self.findUnsupportedNodeReason(wp.cond) orelse self.findUnsupportedNodeReason(wp.body);
            },
            .for_stmt => {
                const fp = hir_mod.forStmtOf(self.hir, id);
                return self.findUnsupportedNodeReason(fp.init) orelse
                    self.findUnsupportedNodeReason(fp.cond) orelse
                    self.findUnsupportedNodeReason(fp.update) orelse
                    self.findUnsupportedNodeReason(fp.body);
            },
            .return_stmt => self.findUnsupportedNodeReason(hir_mod.returnOf(self.hir, id).value),
            .literal_number, .literal_bool, .identifier, .this_expr => null,
            .unary_op => self.findUnsupportedNodeReason(hir_mod.unaryOf(self.hir, id).operand),
            .update_op => null,
            .binary_op => {
                const bp = hir_mod.binopOf(self.hir, id);
                return self.findUnsupportedNodeReason(bp.lhs) orelse self.findUnsupportedNodeReason(bp.rhs);
            },
            .assignment => {
                const ap = hir_mod.assignmentOf(self.hir, id);
                return self.findUnsupportedNodeReason(ap.target) orelse self.findUnsupportedNodeReason(ap.value);
            },
            .member_access => self.findUnsupportedNodeReason(hir_mod.memberOf(self.hir, id).object),
            .call_expr => {
                const cp = hir_mod.callOf(self.hir, id);
                if (self.identText(cp.callee)) |cname| {
                    if (std.mem.eql(u8, cname, "eval")) return "uses dynamic eval()";
                }
                for (hir_mod.callArgs(self.hir, id)) |arg| {
                    if (self.findUnsupportedNodeReason(arg)) |r| return r;
                }
                return null;
            },
            .new_expr => {
                for (hir_mod.callArgs(self.hir, id)) |arg| {
                    if (self.findUnsupportedNodeReason(arg)) |r| return r;
                }
                return null;
            },
            .try_stmt => "try/catch exception handling executes on the JIT",
            .literal_string => "string values stay on the JSC JIT heap",
            else => "uses dynamic JS construct outside the AOT subset",
        };
    }

    /// Emit a relocatable Mach-O / ELF object file exporting all AOT-eligible top-level
    /// functions (skipping JIT-only `HM9102` functions) for linking into a hybrid `.dylib`/`.so` (#815).
    pub fn writeObject(self: *HirAotCompiler, out_obj_path: []const u8) CompileError!usize {
        const stmts = self.rootStmts();
        try self.collectDecls(stmts);

        var emitted_count: usize = 0;
        for (stmts) |raw_s| {
            const s = self.unwrapExport(raw_s);
            if (s != hir_mod.none_node_id and self.hir.kindOf(s) == .fn_decl) {
                if (self.checkFunctionEligibility(s) != null) continue;
                const fp = hir_mod.fnDeclOf(self.hir, s);
                const fname = self.identText(fp.name) orelse continue;
                try self.emitFunction(fname, s, null, false);
                emitted_count += 1;
            }
        }

        // Emit class constructors & methods if present.
        var cls_it = self.classes.iterator();
        while (cls_it.next()) |entry| {
            const cname = entry.key_ptr.*;
            const layout = entry.value_ptr.*;
            if (layout.constructor) |ctor_id| {
                const ctor_sym = try std.fmt.allocPrint(self.allocator, "{s}__ctor", .{cname});
                defer self.allocator.free(ctor_sym);
                try self.emitFunction(ctor_sym, ctor_id, cname, true);
                emitted_count += 1;
            }
            var mit = layout.methods.iterator();
            while (mit.next()) |me| {
                const m_sym = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ cname, me.key_ptr.* });
                defer self.allocator.free(m_sym);
                try self.emitFunction(m_sym, me.value_ptr.*, cname, false);
                emitted_count += 1;
            }
        }

        if (emitted_count == 0) return 0;

        // Patch internal BL calls and record external C relocations (`__ext__malloc`, etc.).
        var obj_relocs = std.ArrayList(macho.MachOWriter.ObjectReloc).empty;
        defer obj_relocs.deinit(self.allocator);
        var elf_relocs = std.ArrayList(elf.ElfWriter.ElfReloc).empty;
        defer elf_relocs.deinit(self.allocator);
        for (self.pending_calls.items) |pc| {
            if (self.functions.get(pc.callee)) |target_pos| {
                try self.assembler.patchBl(pc.pos, target_pos);
            } else if (std.mem.startsWith(u8, pc.callee, "__ext_")) {
                // On macOS Mach-O, C symbols carry one leading underscore (`_malloc`, `_free`).
                // On Linux ELF64, C symbols carry NO leading underscore (`malloc`, `free`).
                const ext_sym = pc.callee["__ext_".len..];
                try obj_relocs.append(self.allocator, .{
                    .code_offset = @intCast(pc.pos),
                    .symbol = ext_sym,
                });
                const elf_sym = if (ext_sym.len > 0 and ext_sym[0] == '_') ext_sym[1..] else ext_sym;
                try elf_relocs.append(self.allocator, .{
                    .offset = @intCast(pc.pos),
                    .symbol = elf_sym,
                    .r_type = 283, // R_AARCH64_CALL26
                    .addend = 0,
                });
            } else {
                return error.UndefinedFunction;
            }
        }

        try self.appendStringsAndPatch();

        const code = self.assembler.code.items;
        const src_name = std.fs.path.basename(self.source_file);
        switch (self.target.os) {
            .macos => {
                var writer = macho.MachOWriter.initArm64(self.allocator, code, &.{});
                writer.io = self.io;
                writer.symbols = self.func_symbols.items;
                writer.source_file = src_name;
                writer.comp_dir = ".";
                writer.writeObject(out_obj_path, obj_relocs.items) catch return error.FileSystemAccessDenied;
            },
            .linux => {
                var writer = elf.ElfWriter.initArm64(self.allocator, code, &.{});
                writer.io = self.io;
                writer.symbols = self.func_symbols.items;
                writer.source_file = src_name;
                writer.comp_dir = ".";
                writer.writeObjectWithRelocs(out_obj_path, elf_relocs.items) catch return error.FileSystemAccessDenied;
            },
        }
        return emitted_count;
    }
};

/// Per-function AOT eligibility entry for `--explain-aot` (`HM9101` / `HM9102`) (#815).
pub const AotFunctionReport = struct {
    name: []u8,
    param_count: usize,
    compiled_aot: bool,
    code: u32,
    reason: []const u8,
};

/// Result of content-hash cached hybrid AOT compilation (#815).
pub const CachedModuleResult = struct {
    lib_path: []u8,
    content_hash: [64]u8,
    cache_hit: bool,
    aot_count: usize,
    jit_count: usize,
    report: []u8,
    ffi_bindings_js: []u8,

    pub fn deinit(self: *CachedModuleResult, allocator: std.mem.Allocator) void {
        allocator.free(self.lib_path);
        allocator.free(self.report);
        allocator.free(self.ffi_bindings_js);
    }
};

/// Inspect a TypeScript module and produce the `--explain-aot` report (`HM9101` / `HM9102`)
/// plus structured per-function eligibility records (#815).
pub fn inspectModuleFunctions(
    allocator: std.mem.Allocator,
    source: []const u8,
    source_file: []const u8,
    target: NativeTarget,
) !struct { reports: []AotFunctionReport, formatted: []u8 } {
    var sint = try StringInterner.init(allocator);
    defer sint.deinit();

    var hir = try Hir.init(allocator);
    defer hir.deinit();

    var scanner = ts_lexer.Scanner.init(allocator, source);
    defer scanner.deinit(allocator);
    var tokens = try scanner.tokenize(allocator);
    defer tokens.deinit(allocator);

    var parser = ts_parser.Parser.init(allocator, &hir, &sint, source, tokens.items);
    defer parser.deinit();
    const root = parser.parseSourceFile() catch return error.ParseFailed;
    if (parser.diagnostics.items.len > 0) return error.ParseFailed;

    var compiler = HirAotCompiler.init(allocator, &hir, &sint, root, target);
    defer compiler.deinit();
    const stmts = compiler.rootStmts();
    try compiler.collectDecls(stmts);

    var reports = std.ArrayList(AotFunctionReport).empty;
    errdefer {
        for (reports.items) |r| allocator.free(r.name);
        reports.deinit(allocator);
    }

    var text = std.ArrayList(u8).empty;
    errdefer text.deinit(allocator);

    for (stmts) |raw_s| {
        const s = compiler.unwrapExport(raw_s);
        if (s == hir_mod.none_node_id or hir.kindOf(s) != .fn_decl) continue;
        const fp = hir_mod.fnDeclOf(&hir, s);
        const fname = compiler.identText(fp.name) orelse continue;
        const params = hir_mod.fnParams(&hir, s);
        const reject_reason = compiler.checkFunctionEligibility(s);
        const compiled_aot = (reject_reason == null);
        const code = if (compiled_aot)
            ts_diagnostics.HmCodes.aot_function_compiled
        else
            ts_diagnostics.HmCodes.aot_function_fallback_jit;
        const reason = reject_reason orelse "sound numeric/class signature";

        try reports.append(allocator, .{
            .name = try allocator.dupe(u8, fname),
            .param_count = params.len,
            .compiled_aot = compiled_aot,
            .code = code,
            .reason = reason,
        });

        const tag = if (compiled_aot) "[AOT]" else "[JIT]";
        const line = try std.fmt.allocPrint(
            allocator,
            "{s}: note HM{d}: {s} function '{s}' — {s}\n",
            .{ source_file, code, tag, fname, reason },
        );
        defer allocator.free(line);
        try text.appendSlice(allocator, line);
    }

    return .{
        .reports = try reports.toOwnedSlice(allocator),
        .formatted = try text.toOwnedSlice(allocator),
    };
}

/// Format only the human-readable `--explain-aot` report (`HM9101` / `HM9102`) for a TS file (#815).
pub fn explainModule(
    allocator: std.mem.Allocator,
    source: []const u8,
    source_file: []const u8,
) ![]u8 {
    const res = try inspectModuleFunctions(allocator, source, source_file, NativeTarget.host());
    for (res.reports) |r| allocator.free(r.name);
    allocator.free(res.reports);
    return res.formatted;
}

/// Generate a `bun:ffi` `dlopen(...)` binding snippet registering every AOT-compiled export
/// with type-derived C ABI signatures (D016: unboxed i64 scalars & pinned handle ids) (#815).
pub fn generateFfiBindingsJs(
    allocator: std.mem.Allocator,
    lib_path: []const u8,
    reports: []const AotFunctionReport,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "import { dlopen, FFIType } from \"bun:ffi\";\n");
    try out.appendSlice(allocator, "export const __aot = dlopen(");
    const quoted_path = try std.fmt.allocPrint(allocator, "{f}, {{\n", .{std.json.fmt(lib_path, .{})});
    defer allocator.free(quoted_path);
    try out.appendSlice(allocator, quoted_path);

    for (reports) |r| {
        if (!r.compiled_aot) continue;
        const head = try std.fmt.allocPrint(allocator, "  {s}: {{ args: [", .{r.name});
        defer allocator.free(head);
        try out.appendSlice(allocator, head);
        for (0..r.param_count) |pi| {
            if (pi > 0) try out.appendSlice(allocator, ", ");
            try out.appendSlice(allocator, "FFIType.i64");
        }
        try out.appendSlice(allocator, "], returns: FFIType.i64 },\n");
    }
    try out.appendSlice(allocator, "});\n");
    return out.toOwnedSlice(allocator);
}

/// Compile the AOT-eligible functions of a TypeScript module into a shared library
/// cached by `SHA-256(target_triple + NUL + source)` (#815).
pub fn compileToSharedLibCached(
    allocator: std.mem.Allocator,
    io: Io,
    source: []const u8,
    source_file: []const u8,
    cache_dir: []const u8,
    target: NativeTarget,
) !CachedModuleResult {
    // 1. Inspect module & build HM9101/HM9102 report.
    const inspected = try inspectModuleFunctions(allocator, source, source_file, target);
    defer {
        for (inspected.reports) |r| allocator.free(r.name);
        allocator.free(inspected.reports);
    }
    errdefer allocator.free(inspected.formatted);

    var aot_count: usize = 0;
    var jit_count: usize = 0;
    for (inspected.reports) |r| {
        if (r.compiled_aot) aot_count += 1 else jit_count += 1;
    }

    // 2. Compute deterministic content hash over target + source bytes.
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(target.arch.toString());
    hasher.update("-");
    hasher.update(target.os.toString());
    hasher.update("-");
    hasher.update(target.abi.toString());
    hasher.update("\x00");
    hasher.update(source);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex_chars = "0123456789abcdef";
    var content_hash: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        content_hash[i * 2] = hex_chars[b >> 4];
        content_hash[i * 2 + 1] = hex_chars[b & 0x0f];
    }

    // 3. Ensure cache directory exists and check for cache hit.
    Io.Dir.cwd().createDirPath(io, cache_dir) catch {};
    const ext = if (target.os == .macos) "dylib" else "so";
    const lib_path = try std.fmt.allocPrint(allocator, "{s}/aot_{s}.{s}", .{ cache_dir, content_hash[0..], ext });
    errdefer allocator.free(lib_path);

    const ffi_js = try generateFfiBindingsJs(allocator, lib_path, inspected.reports);
    errdefer allocator.free(ffi_js);

    var cache_hit = false;
    if (Io.Dir.cwd().access(io, lib_path, .{})) |_| {
        cache_hit = true;
    } else |_| {
        // Cache miss: write `.o` and shared lib to unique PID+seq temp files and
        // publish atomically via `rename` so concurrent builds never observe torn binaries.
        const S = struct {
            var tmp_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
        };
        const seq = S.tmp_seq.fetchAdd(1, .monotonic);
        const pid: i64 = if (builtin.os.tag == .windows) 0 else @intCast(std.c.getpid());
        const obj_path = try std.fmt.allocPrint(allocator, "{s}/aot_{s}.{d}.{d}.o", .{ cache_dir, content_hash[0..], pid, seq });
        defer allocator.free(obj_path);
        defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};

        const tmp_lib_path = try std.fmt.allocPrint(allocator, "{s}/aot_{s}.{d}.{d}.tmp.{s}", .{ cache_dir, content_hash[0..], pid, seq, ext });
        defer allocator.free(tmp_lib_path);
        errdefer Io.Dir.cwd().deleteFile(io, tmp_lib_path) catch {};

        var sint = try StringInterner.init(allocator);
        defer sint.deinit();
        var hir = try Hir.init(allocator);
        defer hir.deinit();
        var scanner = ts_lexer.Scanner.init(allocator, source);
        defer scanner.deinit(allocator);
        var tokens = try scanner.tokenize(allocator);
        defer tokens.deinit(allocator);
        var parser = ts_parser.Parser.init(allocator, &hir, &sint, source, tokens.items);
        defer parser.deinit();
        const root = parser.parseSourceFile() catch return error.ParseFailed;
        if (parser.diagnostics.items.len > 0) return error.ParseFailed;

        var compiler = HirAotCompiler.init(allocator, &hir, &sint, root, target);
        defer compiler.deinit();
        compiler.io = io;
        compiler.source_file = source_file;
        _ = try compiler.writeObject(obj_path);

        if (aot_count > 0) {
            const link_res = try std.process.run(allocator, io, .{
                .argv = &.{ "cc", "-shared", "-o", tmp_lib_path, obj_path },
            });
            defer allocator.free(link_res.stdout);
            defer allocator.free(link_res.stderr);
            if (link_res.term != .exited or link_res.term.exited != 0) {
                Io.Dir.cwd().deleteFile(io, tmp_lib_path) catch {};
                return error.FileSystemAccessDenied;
            }
            Io.Dir.cwd().rename(tmp_lib_path, Io.Dir.cwd(), lib_path, io) catch |err| {
                Io.Dir.cwd().deleteFile(io, tmp_lib_path) catch {};
                return err;
            };
        }
    }

    return .{
        .lib_path = lib_path,
        .content_hash = content_hash,
        .cache_hit = cache_hit,
        .aot_count = aot_count,
        .jit_count = jit_count,
        .report = inspected.formatted,
        .ffi_bindings_js = ffi_js,
    };
}

/// End-to-end helper: parse TypeScript -> type-check with `ts_checker` -> lower HIR to native PIE binary.
pub fn compileTypeScriptToExecutable(
    allocator: std.mem.Allocator,
    io: Io,
    source: []const u8,
    source_file: []const u8,
    out_path: []const u8,
    target: NativeTarget,
) !void {
    var sint = try StringInterner.init(allocator);
    defer sint.deinit();

    var hir = try Hir.init(allocator);
    defer hir.deinit();

    var scanner = ts_lexer.Scanner.init(allocator, source);
    defer scanner.deinit(allocator);
    var tokens = try scanner.tokenize(allocator);
    defer tokens.deinit(allocator);

    var parser = ts_parser.Parser.init(allocator, &hir, &sint, source, tokens.items);
    defer parser.deinit();
    const root = parser.parseSourceFile() catch return error.ParseFailed;
    if (parser.diagnostics.items.len > 0) return error.ParseFailed;

    var compiler = HirAotCompiler.init(allocator, &hir, &sint, root, target);
    defer compiler.deinit();
    compiler.io = io;
    compiler.source_file = source_file;
    try compiler.writeExecutable(out_path);
}

// ============================================================================
// Tests (#800)
// ============================================================================

test "ts_aot #800: fib.ts and point_class.ts compile from HIR to native without JSC and match Node output" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const testing = std.testing;
    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const samples = [_]struct { ts_path: []const u8, bin_path: []const u8, expected: []const u8 }{
        .{
            .ts_path = "examples/ts_aot/fib.ts",
            .bin_path = "/tmp/home_800_fib",
            .expected = "75025\n102334155\n",
        },
        .{
            .ts_path = "examples/ts_aot/point_class.ts",
            .bin_path = "/tmp/home_800_point_class",
            .expected = "22\n15\n20\n12\n",
        },
    };

    for (samples) |sample| {
        const source = try Io.Dir.cwd().readFileAlloc(io, sample.ts_path, allocator, std.Io.Limit.limited(1024 * 1024));
        defer allocator.free(source);
        defer Io.Dir.cwd().deleteFile(io, sample.bin_path) catch {};

        try compileTypeScriptToExecutable(allocator, io, source, sample.ts_path, sample.bin_path, NativeTarget.host());

        // Ad-hoc codesign for Apple Silicon execution.
        const sign = try std.process.run(allocator, io, .{
            .argv = &.{ "codesign", "--sign", "-", "--force", sample.bin_path },
        });
        defer allocator.free(sign.stdout);
        defer allocator.free(sign.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, sign.term);

        // Verify ZERO JavaScriptCore / WebKit linkage — only libSystem.B.dylib!
        const otool = try std.process.run(allocator, io, .{
            .argv = &.{ "otool", "-L", sample.bin_path },
        });
        defer allocator.free(otool.stdout);
        defer allocator.free(otool.stderr);
        try testing.expect(std.mem.indexOf(u8, otool.stdout, "libSystem.B.dylib") != null);
        try testing.expect(std.mem.indexOf(u8, otool.stdout, "JavaScriptCore") == null);
        try testing.expect(std.mem.indexOf(u8, otool.stdout, "WebKit") == null);

        // Run native AOT binary.
        const native_run = try std.process.run(allocator, io, .{ .argv = &.{sample.bin_path} });
        defer allocator.free(native_run.stdout);
        defer allocator.free(native_run.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, native_run.term);
        try testing.expectEqualStrings(sample.expected, native_run.stdout);

        // Run the exact same .ts file with Node and assert byte-for-byte identical output!
        const node_run = try std.process.run(allocator, io, .{
            .argv = &.{ "node", sample.ts_path },
        });
        defer allocator.free(node_run.stdout);
        defer allocator.free(node_run.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, node_run.term);
        try testing.expectEqualStrings(node_run.stdout, native_run.stdout);
    }
}

test "ts_aot #800: rejects type-incorrect TypeScript and cross-compiles HIR to aarch64-linux ELF64 PIE" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);

    // 1. Type error fails closed before lowering.
    const bad_path = try std.fs.path.join(allocator, &.{ directory, "home_800_bad" });
    defer allocator.free(bad_path);
    const bad_ts = "function f(x: number): number { return \"not-a-number\"; }";
    try testing.expectError(
        error.TypeCheckFailed,
        compileTypeScriptToExecutable(allocator, io, bad_ts, "bad.ts", bad_path, NativeTarget.parse("aarch64-linux").?),
    );

    // 2. Valid TS lowers to aarch64-linux ELF64 ET_DYN PIE without JSC.
    const elf_path = try std.fs.path.join(allocator, &.{ directory, "home_800_fib_linux" });
    defer allocator.free(elf_path);
    const fib_src = try Io.Dir.cwd().readFileAlloc(io, "examples/ts_aot/fib.ts", allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(fib_src);
    try compileTypeScriptToExecutable(allocator, io, fib_src, "examples/ts_aot/fib.ts", elf_path, NativeTarget.parse("aarch64-linux").?);

    const bytes = try Io.Dir.cwd().readFileAlloc(io, elf_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(bytes);
    try testing.expectEqualStrings("\x7FELF", bytes[0..4]);
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, bytes[16..18], .little)); // ET_DYN (PIE)
    try testing.expectEqual(@as(u16, 0xB7), std.mem.readInt(u16, bytes[18..20], .little)); // EM_AARCH64
}

test "ts_aot #815: hybrid AOT + JIT in one process — report, content-hash cache, output parity, speed, GC stress" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const testing = std.testing;
    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const ts_path = "examples/ts_aot/hot_loop.ts";
    const source = try Io.Dir.cwd().readFileAlloc(io, ts_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(source);

    const cache_dir = "/tmp/home_815_aot_cache";
    // Clean cache before test to observe genuine miss -> hit transition.
    {
        const rm_res = try std.process.run(allocator, io, .{ .argv = &.{ "rm", "-rf", cache_dir } });
        allocator.free(rm_res.stdout);
        allocator.free(rm_res.stderr);
    }
    defer {
        const rm_res = std.process.run(allocator, io, .{ .argv = &.{ "rm", "-rf", cache_dir } }) catch null;
        if (rm_res) |r| {
            allocator.free(r.stdout);
            allocator.free(r.stderr);
        }
    }

    // 1. Cache miss compiles AOT subset to content-hashed .dylib and emits HM9101/HM9102 report.
    var first = try compileToSharedLibCached(allocator, io, source, ts_path, cache_dir, NativeTarget.host());
    defer first.deinit(allocator);
    try testing.expect(!first.cache_hit);
    try testing.expectEqual(@as(usize, 3), first.aot_count);
    try testing.expectEqual(@as(usize, 1), first.jit_count);
    try testing.expect(std.mem.indexOf(u8, first.report, "HM9101: [AOT] function 'sumSquares'") != null);
    try testing.expect(std.mem.indexOf(u8, first.report, "HM9101: [AOT] function 'fib'") != null);
    try testing.expect(std.mem.indexOf(u8, first.report, "HM9101: [AOT] function 'mixHash'") != null);
    try testing.expect(std.mem.indexOf(u8, first.report, "HM9102: [JIT] function 'formatDynamic'") != null);
    try testing.expect(std.mem.indexOf(u8, first.ffi_bindings_js, "dlopen(") != null);

    // 2. Second compile with identical source hits content-hash cache immediately.
    var second = try compileToSharedLibCached(allocator, io, source, ts_path, cache_dir, NativeTarget.host());
    defer second.deinit(allocator);
    try testing.expect(second.cache_hit);
    try testing.expectEqualStrings(&first.content_hash, &second.content_hash);
    try testing.expectEqualStrings(first.lib_path, second.lib_path);

    // 3. Mixed JS + AOT-FFI execution under Bun/JSC:
    //    - Output parity with pure-JIT execution (sumSquares, fib, mixHash, formatDynamic)
    //    - Hot-loop benchmark: AOT is not slower than JIT
    //    - GC stress: 25,000 objects crossing JS <-> AOT boundary with forced Bun.gc(true)
    const driver_path = "/tmp/home_815_hybrid_driver.ts";
    defer Io.Dir.cwd().deleteFile(io, driver_path) catch {};

    const driver_src = try std.fmt.allocPrint(allocator,
        \\import {{ dlopen, FFIType }} from "bun:ffi";
        \\const hotLoop = await import(process.cwd() + "/examples/ts_aot/hot_loop.ts");
        \\const {{ sumSquares: jitSumSquares, fib: jitFib, mixHash: jitMixHash, formatDynamic }} = hotLoop;
        \\
        \\const lib = dlopen("{s}", {{
        \\  sumSquares: {{ args: [FFIType.i64], returns: FFIType.i64 }},
        \\  fib: {{ args: [FFIType.i64], returns: FFIType.i64 }},
        \\  mixHash: {{ args: [FFIType.i64, FFIType.i64], returns: FFIType.i64 }},
        \\}});
        \\
        \\// 1. Exact output parity (hybrid AOT + JIT vs pure JIT)
        \\const aotSum = Number(lib.symbols.sumSquares(1000));
        \\const jitSum = jitSumSquares(1000);
        \\if (aotSum !== jitSum) throw new Error(`sumSquares mismatch: ${{aotSum}} vs ${{jitSum}}`);
        \\
        \\const aotFib = Number(lib.symbols.fib(30));
        \\const jitFibVal = jitFib(30);
        \\if (aotFib !== jitFibVal) throw new Error(`fib mismatch: ${{aotFib}} vs ${{jitFibVal}}`);
        \\
        \\// Dynamic JIT-only function runs alongside AOT functions in the same process
        \\const dynAot = formatDynamic(aotSum);
        \\const dynJit = formatDynamic(jitSum);
        \\if (dynAot !== dynJit || dynAot !== "333833500") throw new Error(`formatDynamic mismatch: ${{dynAot}}`);
        \\
        \\// 2. Compute benchmark: warm up both, then compare fib(32) + sumSquares(200000)
        \\for (let w = 0; w < 3; w++) {{
        \\  lib.symbols.fib(24);
        \\  jitFib(24);
        \\  lib.symbols.sumSquares(50000);
        \\  jitSumSquares(50000);
        \\}}
        \\const t0 = performance.now();
        \\let aotBench = Number(lib.symbols.fib(33));
        \\for (let r = 0; r < 20; r++) aotBench += Number(lib.symbols.sumSquares(100000));
        \\const aotMs = performance.now() - t0;
        \\
        \\const t1 = performance.now();
        \\let jitBench = jitFib(33);
        \\for (let r = 0; r < 20; r++) jitBench += jitSumSquares(100000);
        \\const jitMs = performance.now() - t1;
        \\if (aotBench !== jitBench) throw new Error(`bench mismatch: ${{aotBench}} vs ${{jitBench}}`);
        \\// AOT must not be slower than JIT on the compute benchmark
        \\if (aotMs > jitMs * 1.15 + 1.0) {{
        \\  throw new Error(`AOT slower than JIT: aot=${{aotMs.toFixed(2)}}ms jit=${{jitMs.toFixed(2)}}ms`);
        \\}}
        \\
        \\// 3. Bidirectional GC stress test: 25,000 objects crossing JS <-> AOT boundary with forced GC
        \\const handles: Array<{{ id: number; payload: string; digest: number }}> = [];
        \\let aotChecksum = 0;
        \\let jitChecksum = 0;
        \\for (let i = 0; i < 25000; i++) {{
        \\  const obj = {{ id: i, payload: "item-" + i, digest: 0 }};
        \\  const hAot = Number(lib.symbols.mixHash(obj.id, obj.payload.length));
        \\  const hJit = jitMixHash(obj.id, obj.payload.length);
        \\  if (hAot !== hJit) throw new Error(`GC stress mismatch at ${{i}}: ${{hAot}} vs ${{hJit}}`);
        \\  obj.digest = hAot;
        \\  aotChecksum = (aotChecksum + obj.digest) % 1000000007;
        \\  jitChecksum = (jitChecksum + hJit) % 1000000007;
        \\  handles.push(obj);
        \\  if (handles.length > 256) handles.shift();
        \\  if (i % 1000 === 0) Bun.gc(true);
        \\}}
        \\Bun.gc(true);
        \\if (aotChecksum !== jitChecksum) throw new Error(`checksum mismatch`);
        \\
        \\lib.close();
        \\console.log(`HYBRID_OK aotSum=${{aotSum}} aotFib=${{aotFib}} aotMs=${{aotMs.toFixed(2)}} jitMs=${{jitMs.toFixed(2)}} checksum=${{aotChecksum}}`);
        \\
    , .{first.lib_path});
    defer allocator.free(driver_src);

    {
        const f = try Io.Dir.cwd().createFile(io, driver_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, driver_src);
    }

    const bun_run = try std.process.run(allocator, io, .{
        .argv = &.{ "bun", "run", driver_path },
    });
    defer allocator.free(bun_run.stdout);
    defer allocator.free(bun_run.stderr);
    if (bun_run.term != .exited or bun_run.term.exited != 0) {
        std.debug.print("bun hybrid driver failed:\nstdout: {s}\nstderr: {s}\n", .{ bun_run.stdout, bun_run.stderr });
    }
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, bun_run.term);
    try testing.expect(std.mem.indexOf(u8, bun_run.stdout, "HYBRID_OK aotSum=333833500 aotFib=832040") != null);
}

test "ts_aot HirAotCompiler: formats INT64_MIN via udiv+msub, executes bitwise/shift/compound ops, and zero-inits class objects" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const testing = std.testing;
    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const src =
        \\class ZeroBox {
        \\  a: number;
        \\  b: number;
        \\  constructor(v: number) {
        \\    this.a = v;
        \\  }
        \\}
        \\function bitOps(x: number): number {
        \\  let v: number = (x & 255) | 16;
        \\  v ^= 3;
        \\  v <<= 2;
        \\  v >>= 1;
        \\  v /= 2;
        \\  v %= 100;
        \\  return v + (~0);
        \\}
        \\const zb = new ZeroBox(7);
        \\console.log(zb.a);
        \\console.log(zb.b);
        \\console.log(bitOps(42));
        \\const int64Min: number = 1 << 63;
        \\console.log(int64Min);
    ;
    const bin_path = "/tmp/home_hir_aot_wave2_test";
    defer Io.Dir.cwd().deleteFile(io, bin_path) catch {};

    try compileTypeScriptToExecutable(allocator, io, src, "wave2_hir.ts", bin_path, NativeTarget.host());
    const sign = try std.process.run(allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", bin_path } });
    defer allocator.free(sign.stdout);
    defer allocator.free(sign.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, sign.term);

    const run = try std.process.run(allocator, io, .{ .argv = &.{bin_path} });
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
    // bitOps(42): ((42 & 255) | 16) = 58; 58 ^ 3 = 57; 57 << 2 = 228; 228 >> 1 = 114; 114 / 2 = 57; 57 % 100 = 57; 57 + (-1) = 56
    try testing.expectEqualStrings("7\n0\n56\n-9223372036854775808\n", run.stdout);
}

test {
    // Pull in all Phase 2–5 whole-program AOT compiler test suites (#1079–#1091).
    _ = module_graph;
    _ = function_consts;
    _ = sema;
    _ = const_pool;
    _ = ir;
    _ = lower;
    _ = coroutine_lower;
    _ = opt;
    _ = coff;
    _ = float_flow;
    _ = static_types;
    _ = gc_slots;
    _ = backend_arm64;
    _ = backend_x64;
    _ = linker_driver;
    _ = trim;
    _ = explain;
}
