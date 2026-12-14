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
const codegen = @import("codegen");
const arm64 = codegen.arm64;
const macho = codegen.macho;
const elf = codegen.elf;
const dwarf = codegen.dwarf;
const NativeTarget = codegen.NativeTarget;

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
    locals: std.StringHashMap(u32),
    local_classes: std.StringHashMap([]const u8),
    current_class: ?[]const u8 = null,
    current_return_type: ?[]const u8 = null,
    next_slot: u32 = 0,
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
            .locals = std.StringHashMap(u32).init(allocator),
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
        for (stmts) |stmt| {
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
        self.frame_size = std.mem.alignForward(u32, (total_params + body_locals) * 8, 16);
        if (self.frame_size > 4095) return error.FrameTooLarge;
        self.next_slot = 0;
        self.stack_delta = 0;

        try self.assembler.functionPrologue();
        if (self.frame_size > 0) {
            try self.assembler.subRegImm(.sp, .sp, @intCast(self.frame_size));
        }

        var reg_idx: u32 = 0;
        if (class_name) |cn| {
            try self.locals.put("this", self.next_slot);
            try self.local_classes.put("this", cn);
            try self.assembler.strRegMem(argReg(reg_idx), .sp, @intCast(self.next_slot));
            self.next_slot += 8;
            reg_idx += 1;
        }
        for (params) |pid| {
            const pp = hir_mod.parameterOf(self.hir, pid);
            const pname = self.identText(pp.name) orelse return error.UnsupportedConstruct;
            try self.locals.put(pname, self.next_slot);
            if (self.typeRefName(pp.type_annotation)) |tname| {
                if (self.classes.contains(tname)) {
                    try self.local_classes.put(pname, tname);
                }
            }
            try self.assembler.strRegMem(argReg(reg_idx), .sp, @intCast(self.next_slot));
            self.next_slot += 8;
            reg_idx += 1;
        }

        if (fp.body != hir_mod.none_node_id) {
            try self.emitStmt(fp.body);
        }

        if (is_constructor) {
            // Return `this` from constructor.
            const this_slot = self.locals.get("this").?;
            try self.assembler.ldrRegMem(.x0, .sp, @intCast(this_slot));
        } else {
            try self.assembler.movRegImm64(.x0, 0);
        }
        if (self.frame_size > 0) {
            try self.assembler.addRegImm(.sp, .sp, @intCast(self.frame_size));
        }
        try self.assembler.functionEpilogue();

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
        for (stmts) |s| {
            const k = self.hir.kindOf(s);
            if (k != .fn_decl and k != .class_decl and k != .interface_decl and k != .type_alias_decl) {
                top_locals += self.countLocalsInNode(s);
            }
        }
        self.frame_size = std.mem.alignForward(u32, top_locals * 8, 16);
        if (self.frame_size > 4095) return error.FrameTooLarge;
        self.next_slot = 0;
        self.stack_delta = 0;

        try self.assembler.functionPrologue();
        if (self.frame_size > 0) {
            try self.assembler.subRegImm(.sp, .sp, @intCast(self.frame_size));
        }

        for (stmts) |s| {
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
                const slot = self.next_slot;
                self.next_slot += 8;
                try self.locals.put(vname, slot);
                if (self.typeRefName(vp.type_annotation)) |tname| {
                    if (self.classes.contains(tname)) {
                        try self.local_classes.put(vname, tname);
                    }
                } else if (self.inferExprClass(vp.init)) |cls| {
                    try self.local_classes.put(vname, cls);
                }
                try self.assembler.strRegMem(.x0, .sp, @intCast(slot + self.stack_delta));
            },
            .if_stmt => {
                const ip = hir_mod.ifOf(self.hir, id);
                try self.emitExpr(ip.cond);
                try self.assembler.cmpRegImm(.x0, 0);
                const skip_then = self.assembler.getPosition();
                try self.assembler.bcond(.eq, 0);
                try self.emitStmt(ip.then_branch);
                if (ip.else_branch != hir_mod.none_node_id) {
                    const skip_else = self.assembler.getPosition();
                    try self.assembler.b(0);
                    try self.assembler.patchBcond(skip_then, .eq, self.assembler.getPosition());
                    try self.emitStmt(ip.else_branch);
                    try self.assembler.patchB(skip_else, self.assembler.getPosition());
                } else {
                    try self.assembler.patchBcond(skip_then, .eq, self.assembler.getPosition());
                }
            },
            .while_stmt => {
                const wp = hir_mod.whileOf(self.hir, id);
                const loop_top = self.assembler.getPosition();
                try self.emitExpr(wp.cond);
                try self.assembler.cmpRegImm(.x0, 0);
                const exit_br = self.assembler.getPosition();
                try self.assembler.bcond(.eq, 0);
                try self.emitStmt(wp.body);
                const back_pos = self.assembler.getPosition();
                const back_off: i32 = @as(i32, @intCast(loop_top)) - @as(i32, @intCast(back_pos));
                try self.assembler.b(back_off);
                try self.assembler.patchBcond(exit_br, .eq, self.assembler.getPosition());
            },
            .for_stmt => {
                const fp = hir_mod.forStmtOf(self.hir, id);
                if (fp.init != hir_mod.none_node_id) {
                    try self.emitStmt(fp.init);
                }
                const loop_top = self.assembler.getPosition();
                var exit_br: ?usize = null;
                if (fp.cond != hir_mod.none_node_id) {
                    try self.emitExpr(fp.cond);
                    try self.assembler.cmpRegImm(.x0, 0);
                    exit_br = self.assembler.getPosition();
                    try self.assembler.bcond(.eq, 0);
                }
                try self.emitStmt(fp.body);
                if (fp.update != hir_mod.none_node_id) {
                    try self.emitExpr(fp.update);
                }
                const back_pos = self.assembler.getPosition();
                const back_off: i32 = @as(i32, @intCast(loop_top)) - @as(i32, @intCast(back_pos));
                try self.assembler.b(back_off);
                if (exit_br) |eb| {
                    try self.assembler.patchBcond(eb, .eq, self.assembler.getPosition());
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
                if (self.frame_size > 0) {
                    try self.assembler.addRegImm(.sp, .sp, @intCast(self.frame_size));
                }
                try self.assembler.functionEpilogue();
            },
            .fn_decl, .class_decl, .interface_decl, .type_alias_decl => {},
            else => try self.emitExpr(id),
        }
    }

    fn emitExpr(self: *HirAotCompiler, id: NodeId) CompileError!void {
        if (id == hir_mod.none_node_id) return;
        switch (self.hir.kindOf(id)) {
            .literal_number => {
                const fval = hir_mod.literalNumberOf(self.hir, id);
                const ival: i64 = @intFromFloat(fval);
                try self.assembler.movRegImm64(.x0, ival);
            },
            .literal_bool => {
                const bval = hir_mod.literalBoolOf(self.hir, id);
                try self.assembler.movRegImm64(.x0, if (bval) 1 else 0);
            },
            .this_expr => {
                const slot = self.locals.get("this") orelse return error.UndefinedIdentifier;
                try self.assembler.ldrRegMem(.x0, .sp, @intCast(slot + self.stack_delta));
            },
            .identifier => {
                const name = self.identText(id) orelse return error.UndefinedIdentifier;
                const slot = self.locals.get(name) orelse return error.UndefinedIdentifier;
                try self.assembler.ldrRegMem(.x0, .sp, @intCast(slot + self.stack_delta));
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
                    else => return error.UnsupportedConstruct,
                }
            },
            .update_op => {
                const up = self.hir.update_payloads.items[self.hir.payloads.items[id]];
                const vname = self.identText(up.operand) orelse return error.UnsupportedConstruct;
                const slot = self.locals.get(vname) orelse return error.UndefinedIdentifier;
                try self.assembler.ldrRegMem(.x0, .sp, @intCast(slot + self.stack_delta));
                switch (up.op) {
                    .pre_inc => {
                        try self.assembler.addRegImm(.x0, .x0, 1);
                        try self.assembler.strRegMem(.x0, .sp, @intCast(slot + self.stack_delta));
                    },
                    .post_inc => {
                        try self.assembler.addRegImm(.x9, .x0, 1);
                        try self.assembler.strRegMem(.x9, .sp, @intCast(slot + self.stack_delta));
                    },
                    .pre_dec => {
                        try self.assembler.subRegImm(.x0, .x0, 1);
                        try self.assembler.strRegMem(.x0, .sp, @intCast(slot + self.stack_delta));
                    },
                    .post_dec => {
                        try self.assembler.subRegImm(.x9, .x0, 1);
                        try self.assembler.strRegMem(.x9, .sp, @intCast(slot + self.stack_delta));
                    },
                }
            },
            .binary_op => {
                const bp = hir_mod.binopOf(self.hir, id);
                try self.emitExpr(bp.lhs);
                try self.assembler.pushReg(.x0);
                self.stack_delta += 16;
                try self.emitExpr(bp.rhs);
                try self.assembler.movRegReg(.x1, .x0);
                try self.assembler.popReg(.x0);
                self.stack_delta -= 16;

                switch (bp.op) {
                    .add => try self.assembler.addRegReg(.x0, .x0, .x1),
                    .sub => try self.assembler.subRegReg(.x0, .x0, .x1),
                    .mul => try self.assembler.mulRegReg(.x0, .x0, .x1),
                    .div => try self.assembler.divRegReg(.x0, .x0, .x1),
                    .mod => {
                        // rem = x0 - (x0 / x1) * x1
                        try self.assembler.divRegReg(.x9, .x0, .x1);
                        try self.assembler.mulRegReg(.x9, .x9, .x1);
                        try self.assembler.subRegReg(.x0, .x0, .x9);
                    },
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
                        const slot = self.locals.get(vname) orelse return error.UndefinedIdentifier;
                        try self.emitExpr(ap.value);
                        if (ap.op) |op| {
                            try self.assembler.movRegReg(.x1, .x0);
                            try self.assembler.ldrRegMem(.x0, .sp, @intCast(slot + self.stack_delta));
                            switch (op) {
                                .add => try self.assembler.addRegReg(.x0, .x0, .x1),
                                .sub => try self.assembler.subRegReg(.x0, .x0, .x1),
                                .mul => try self.assembler.mulRegReg(.x0, .x0, .x1),
                                else => return error.UnsupportedConstruct,
                            }
                        }
                        try self.assembler.strRegMem(.x0, .sp, @intCast(slot + self.stack_delta));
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
                            switch (op) {
                                .add => try self.assembler.addRegReg(.x0, .x0, .x1),
                                .sub => try self.assembler.subRegReg(.x0, .x0, .x1),
                                .mul => try self.assembler.mulRegReg(.x0, .x0, .x1),
                                else => return error.UnsupportedConstruct,
                            }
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

                // Allocate object storage via platform allocator (`_malloc` on macOS, mmap on Linux).
                try self.assembler.movRegImm64(.x0, @intCast(layout.sizeBytes()));
                try self.emitAllocBytes();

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
            },
            else => return error.UnsupportedConstruct,
        }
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
        //   q = x9 / 10; r = x9 - q * 10; x10 -= 1; *x10 = r + '0'; x9 = q; if x9 != 0 loop
        const digit_loop = self.assembler.getPosition();
        try self.assembler.divRegReg(.x13, .x9, .x12); // x13 = q
        try self.assembler.mulRegReg(.x14, .x13, .x12); // x14 = q * 10
        try self.assembler.subRegReg(.x14, .x9, .x14); // x14 = rem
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

        // 1. Emit all top-level functions.
        for (stmts) |s| {
            if (self.hir.kindOf(s) == .fn_decl) {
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
};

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

    // 1. Type error fails closed before lowering.
    const bad_ts = "function f(x: number): number { return \"not-a-number\"; }";
    try testing.expectError(
        error.TypeCheckFailed,
        compileTypeScriptToExecutable(allocator, io, bad_ts, "bad.ts", "/tmp/home_800_bad", NativeTarget.parse("aarch64-linux").?),
    );

    // 2. Valid TS lowers to aarch64-linux ELF64 ET_DYN PIE without JSC.
    const elf_path = "/tmp/home_800_fib_linux";
    defer Io.Dir.cwd().deleteFile(io, elf_path) catch {};
    const fib_src = try Io.Dir.cwd().readFileAlloc(io, "examples/ts_aot/fib.ts", allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(fib_src);
    try compileTypeScriptToExecutable(allocator, io, fib_src, "examples/ts_aot/fib.ts", elf_path, NativeTarget.parse("aarch64-linux").?);

    const bytes = try Io.Dir.cwd().readFileAlloc(io, elf_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(bytes);
    try testing.expectEqualStrings("\x7FELF", bytes[0..4]);
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, bytes[16..18], .little)); // ET_DYN (PIE)
    try testing.expectEqual(@as(u16, 0xB7), std.mem.readInt(u16, bytes[18..20], .little)); // EM_AARCH64
}
