// Home WebAssembly (wasm32-wasi) Binary & WAT Code Generator
// Pure Zig (zero OS/FS dependencies) so the compiler itself can run inside
// wasm32-freestanding in the browser playground as well as natively via CLI.

const std = @import("std");
const ast = @import("ast");

pub const WasmError = error{
    OutOfMemory,
    UndefinedVariable,
    UndefinedFunction,
    UnsupportedExpression,
    UnsupportedStatement,
    BreakOutsideLoop,
    ContinueOutsideLoop,
    ArityMismatch,
};

pub const CompileResult = struct {
    wasm: []u8,
    wat: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CompileResult) void {
        self.allocator.free(self.wasm);
        self.allocator.free(self.wat);
    }
};

const ValKind = enum {
    int,
    bool_val,
    str,
    void_val,
};

const ValType = struct {
    pub const t_i32: u8 = 0x7F;
    pub const t_i64: u8 = 0x7E;
    pub const t_f64: u8 = 0x7C;
    pub const void_block: u8 = 0x40;
};

const Section = struct {
    pub const type_sec: u8 = 1;
    pub const import_sec: u8 = 2;
    pub const func_sec: u8 = 3;
    pub const memory_sec: u8 = 5;
    pub const export_sec: u8 = 7;
    pub const code_sec: u8 = 10;
    pub const data_sec: u8 = 11;
};

const Op = struct {
    pub const unreachable_op: u8 = 0x00;
    pub const block: u8 = 0x02;
    pub const loop: u8 = 0x03;
    pub const if_op: u8 = 0x04;
    pub const else_op: u8 = 0x05;
    pub const end: u8 = 0x0B;
    pub const br: u8 = 0x0C;
    pub const br_if: u8 = 0x0D;
    pub const return_op: u8 = 0x0F;
    pub const call: u8 = 0x10;
    pub const drop: u8 = 0x1A;

    pub const local_get: u8 = 0x20;
    pub const local_set: u8 = 0x21;
    pub const local_tee: u8 = 0x22;

    pub const i32_store: u8 = 0x36;
    pub const i32_store8: u8 = 0x3A;

    pub const i32_const: u8 = 0x41;
    pub const i64_const: u8 = 0x42;

    pub const i32_eqz: u8 = 0x45;
    pub const i32_lt_s: u8 = 0x48;

    pub const i64_eqz: u8 = 0x50;
    pub const i64_eq: u8 = 0x51;
    pub const i64_ne: u8 = 0x52;
    pub const i64_lt_s: u8 = 0x53;
    pub const i64_gt_s: u8 = 0x55;
    pub const i64_le_s: u8 = 0x57;
    pub const i64_ge_s: u8 = 0x59;

    pub const i32_add: u8 = 0x6A;
    pub const i32_sub: u8 = 0x6B;

    pub const i64_add: u8 = 0x7C;
    pub const i64_sub: u8 = 0x7D;
    pub const i64_mul: u8 = 0x7E;
    pub const i64_div_s: u8 = 0x7F;
    pub const i64_div_u: u8 = 0x80;
    pub const i64_rem_s: u8 = 0x81;
    pub const i64_rem_u: u8 = 0x82;
    pub const i64_and: u8 = 0x83;
    pub const i64_or: u8 = 0x84;
    pub const i64_xor: u8 = 0x85;
    pub const i64_shl: u8 = 0x86;
    pub const i64_shr_s: u8 = 0x87;
    pub const i64_shr_u: u8 = 0x88;

    pub const i32_wrap_i64: u8 = 0xA7;
    pub const i64_extend_i32_u: u8 = 0xAD;
};

// Fixed runtime function indices:
// 0: wasi_snapshot_preview1.fd_write(i32, i32, i32, i32) -> i32
// 1: $__write_bytes(ptr: i32, len: i32) -> ()
// 2: $__print_i64(val: i64) -> ()
// 3: $__print_bool(val: i64) -> ()
// 4: $__write_packed_str(packed: i64) -> ()
const FN_FD_WRITE: u32 = 0;
const FN_WRITE_BYTES: u32 = 1;
const FN_PRINT_I64: u32 = 2;
const FN_PRINT_BOOL: u32 = 3;
const FN_WRITE_PACKED_STR: u32 = 4;
const FIRST_USER_FUNC: u32 = 5;

const DATA_BASE_OFFSET: u32 = 64;
const OFFSET_TRUE: u32 = DATA_BASE_OFFSET; // "true" (len 4)
const OFFSET_FALSE: u32 = DATA_BASE_OFFSET + 4; // "false" (len 5)
const OFFSET_NEWLINE: u32 = DATA_BASE_OFFSET + 9; // "\n" (len 1)
const OFFSET_SPACE: u32 = DATA_BASE_OFFSET + 10; // " " (len 1)

const FuncTypeSig = struct {
    params: []const u8,
    results: []const u8,
};

const FuncInfo = struct {
    name: []const u8,
    func_index: u32,
    type_index: u32,
    param_count: u32,
    param_kinds: []ValKind,
    ret_kind: ValKind,
    decl: ?*const ast.FnDecl,
};

const LocalInfo = struct {
    index: u32,
    kind: ValKind,
};

const LoopContext = struct {
    break_depth: u32,
    continue_depth: u32,
};

pub const WasmCodegen = struct {
    allocator: std.mem.Allocator,
    types: std.ArrayList(FuncTypeSig),
    funcs: std.ArrayList(FuncInfo),
    func_map: std.StringHashMap(usize),
    data: std.ArrayList(u8),
    bodies: std.ArrayList([]u8),

    pub fn init(allocator: std.mem.Allocator) WasmCodegen {
        return .{
            .allocator = allocator,
            .types = .empty,
            .funcs = .empty,
            .func_map = std.StringHashMap(usize).init(allocator),
            .data = .empty,
            .bodies = .empty,
        };
    }

    pub fn deinit(self: *WasmCodegen) void {
        for (self.types.items) |sig| {
            self.allocator.free(sig.params);
            self.allocator.free(sig.results);
        }
        self.types.deinit(self.allocator);
        for (self.funcs.items) |f| {
            self.allocator.free(f.param_kinds);
        }
        self.funcs.deinit(self.allocator);
        self.func_map.deinit();
        self.data.deinit(self.allocator);
        for (self.bodies.items) |b| {
            self.allocator.free(b);
        }
        self.bodies.deinit(self.allocator);
    }

    fn internType(self: *WasmCodegen, params: []const u8, results: []const u8) !u32 {
        for (self.types.items, 0..) |sig, i| {
            if (std.mem.eql(u8, sig.params, params) and std.mem.eql(u8, sig.results, results)) {
                return @intCast(i);
            }
        }
        const p_copy = try self.allocator.dupe(u8, params);
        errdefer self.allocator.free(p_copy);
        const r_copy = try self.allocator.dupe(u8, results);
        errdefer self.allocator.free(r_copy);
        const idx: u32 = @intCast(self.types.items.len);
        try self.types.append(self.allocator, .{ .params = p_copy, .results = r_copy });
        return idx;
    }

    fn internString(self: *WasmCodegen, raw: []const u8) !struct { offset: u32, len: u32 } {
        const offset: u32 = DATA_BASE_OFFSET + @as(u32, @intCast(self.data.items.len));
        // Unescape common escape sequences (\n, \t, \r, \\, \")
        var i: usize = 0;
        var written: u32 = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '\\' and i + 1 < raw.len) {
                i += 1;
                const ch: u8 = switch (raw[i]) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '\\' => '\\',
                    '"' => '"',
                    '0' => 0,
                    else => raw[i],
                };
                try self.data.append(self.allocator, ch);
                written += 1;
            } else {
                try self.data.append(self.allocator, raw[i]);
                written += 1;
            }
        }
        return .{ .offset = offset, .len = written };
    }

    fn parseTypeKind(type_name: ?[]const u8) ValKind {
        const name = type_name orelse return .void_val;
        if (std.mem.eql(u8, name, "void") or std.mem.eql(u8, name, "()")) return .void_val;
        if (std.mem.eql(u8, name, "bool")) return .bool_val;
        if (std.mem.eql(u8, name, "string") or std.mem.eql(u8, name, "str") or std.mem.eql(u8, name, "&str")) return .str;
        return .int;
    }

    fn stripStringQuotes(raw: []const u8) []const u8 {
        if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') {
            return raw[1 .. raw.len - 1];
        }
        return raw;
    }

    pub fn compile(self: *WasmCodegen, program: *const ast.Program) !CompileResult {
        // Seed static data with runtime strings.
        try self.data.appendSlice(self.allocator, "true");
        try self.data.appendSlice(self.allocator, "false");
        try self.data.appendSlice(self.allocator, "\n");
        try self.data.appendSlice(self.allocator, " ");

        // Register fixed runtime function types:
        const ty_fd_write = try self.internType(&.{ ValType.t_i32, ValType.t_i32, ValType.t_i32, ValType.t_i32 }, &.{ValType.t_i32});
        const ty_write_bytes = try self.internType(&.{ ValType.t_i32, ValType.t_i32 }, &.{});
        const ty_i64_void = try self.internType(&.{ValType.t_i64}, &.{});
        _ = ty_fd_write;

        // First pass: collect top-level functions and top-level executable statements.
        var top_level_stmts: std.ArrayList(ast.Stmt) = .empty;
        defer top_level_stmts.deinit(self.allocator);

        var has_main = false;
        for (program.statements) |stmt| {
            switch (stmt) {
                .FnDecl => |fn_decl| {
                    if (fn_decl.is_forward_decl) continue;
                    const param_count: u32 = @intCast(fn_decl.params.len);
                    var wasm_params = try self.allocator.alloc(u8, param_count);
                    defer self.allocator.free(wasm_params);
                    var param_kinds = try self.allocator.alloc(ValKind, param_count);
                    errdefer self.allocator.free(param_kinds);

                    for (fn_decl.params, 0..) |p, idx| {
                        wasm_params[idx] = ValType.t_i64;
                        param_kinds[idx] = if (p.type_name.len == 0) .int else parseTypeKind(p.type_name);
                    }

                    const ret_kind = parseTypeKind(fn_decl.return_type);
                    const wasm_results: []const u8 = if (ret_kind == .void_val) &.{} else &.{ValType.t_i64};
                    const type_index = try self.internType(wasm_params, wasm_results);
                    const func_index: u32 = FIRST_USER_FUNC + @as(u32, @intCast(self.funcs.items.len));

                    const slot = self.funcs.items.len;
                    try self.funcs.append(self.allocator, .{
                        .name = fn_decl.name,
                        .func_index = func_index,
                        .type_index = type_index,
                        .param_count = param_count,
                        .param_kinds = param_kinds,
                        .ret_kind = ret_kind,
                        .decl = fn_decl,
                    });
                    try self.func_map.put(fn_decl.name, slot);
                    if (std.mem.eql(u8, fn_decl.name, "main")) {
                        has_main = true;
                    }
                },
                else => {
                    try top_level_stmts.append(self.allocator, stmt);
                },
            }
        }

        // If user wrote top-level statements without `fn main()`, synthesize `main`.
        var synth_main_idx: ?u32 = null;
        if (!has_main and top_level_stmts.items.len > 0) {
            const ty_void_void = try self.internType(&.{}, &.{});
            const func_index: u32 = FIRST_USER_FUNC + @as(u32, @intCast(self.funcs.items.len));
            synth_main_idx = func_index;
            const slot = self.funcs.items.len;
            try self.funcs.append(self.allocator, .{
                .name = "main",
                .func_index = func_index,
                .type_index = ty_void_void,
                .param_count = 0,
                .param_kinds = try self.allocator.alloc(ValKind, 0),
                .ret_kind = .void_val,
                .decl = null,
            });
            try self.func_map.put("main", slot);
            has_main = true;
        }

        // Optional `_start` WASI wrapper if `main` exists and returns a value or is void.
        var start_func_idx: ?u32 = null;
        var start_type_idx: u32 = 0;
        var main_func_info: ?FuncInfo = null;
        if (has_main) {
            if (self.func_map.get("main")) |main_slot| {
                main_func_info = self.funcs.items[main_slot];
                start_type_idx = try self.internType(&.{}, &.{});
                start_func_idx = FIRST_USER_FUNC + @as(u32, @intCast(self.funcs.items.len));
            }
        }

        // Emit runtime helper bodies (indices 1..4).
        try self.bodies.append(self.allocator, try self.buildWriteBytesBody());
        try self.bodies.append(self.allocator, try self.buildPrintI64Body());
        try self.bodies.append(self.allocator, try self.buildPrintBoolBody());
        try self.bodies.append(self.allocator, try self.buildWritePackedStrBody());

        // Emit user function bodies.
        for (self.funcs.items) |func_info| {
            if (func_info.decl) |decl| {
                const body = try self.compileFunction(func_info, decl.body.statements);
                try self.bodies.append(self.allocator, body);
            } else {
                const body = try self.compileFunction(func_info, top_level_stmts.items);
                try self.bodies.append(self.allocator, body);
            }
        }

        // Emit `_start` wrapper calling `main`.
        if (main_func_info) |main_fn| {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(self.allocator);
            // 0 local declarations
            try buf.append(self.allocator, 0x00);
            var p: u32 = 0;
            while (p < main_fn.param_count) : (p += 1) {
                try buf.append(self.allocator, Op.i64_const);
                try writeSleb128(&buf, self.allocator, 0);
            }
            try buf.append(self.allocator, Op.call);
            try writeUleb128(&buf, self.allocator, main_fn.func_index);
            if (main_fn.ret_kind != .void_val) {
                try buf.append(self.allocator, Op.drop);
            }
            try buf.append(self.allocator, Op.end);
            try self.bodies.append(self.allocator, try buf.toOwnedSlice(self.allocator));
        }

        // Assemble final WASM binary.
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        // Magic + version 1
        try out.appendSlice(self.allocator, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

        // 1. Type section
        {
            var sec: std.ArrayList(u8) = .empty;
            defer sec.deinit(self.allocator);
            try writeUleb128(&sec, self.allocator, @intCast(self.types.items.len));
            for (self.types.items) |sig| {
                try sec.append(self.allocator, 0x60); // func type
                try writeUleb128(&sec, self.allocator, @intCast(sig.params.len));
                try sec.appendSlice(self.allocator, sig.params);
                try writeUleb128(&sec, self.allocator, @intCast(sig.results.len));
                try sec.appendSlice(self.allocator, sig.results);
            }
            try writeSection(&out, self.allocator, Section.type_sec, sec.items);
        }

        // 2. Import section: wasi_snapshot_preview1.fd_write
        {
            var sec: std.ArrayList(u8) = .empty;
            defer sec.deinit(self.allocator);
            try writeUleb128(&sec, self.allocator, 1);
            try writeName(&sec, self.allocator, "wasi_snapshot_preview1");
            try writeName(&sec, self.allocator, "fd_write");
            try sec.append(self.allocator, 0x00); // func import
            try writeUleb128(&sec, self.allocator, 0); // type index 0
            try writeSection(&out, self.allocator, Section.import_sec, sec.items);
        }

        // 3. Function section (declared non-imported functions)
        {
            var sec: std.ArrayList(u8) = .empty;
            defer sec.deinit(self.allocator);
            const defined_count: u32 = 4 + @as(u32, @intCast(self.funcs.items.len)) + @as(u32, if (start_func_idx != null) 1 else 0);
            try writeUleb128(&sec, self.allocator, defined_count);
            // Runtime helper types:
            try writeUleb128(&sec, self.allocator, ty_write_bytes); // 1: $__write_bytes
            try writeUleb128(&sec, self.allocator, ty_i64_void); // 2: $__print_i64
            try writeUleb128(&sec, self.allocator, ty_i64_void); // 3: $__print_bool
            try writeUleb128(&sec, self.allocator, ty_i64_void); // 4: $__write_packed_str
            for (self.funcs.items) |f| {
                try writeUleb128(&sec, self.allocator, f.type_index);
            }
            if (start_func_idx != null) {
                try writeUleb128(&sec, self.allocator, start_type_idx);
            }
            try writeSection(&out, self.allocator, Section.func_sec, sec.items);
        }

        // 5. Memory section: size dynamically to fit `DATA_BASE_OFFSET + data.len` (64 KiB pages)
        {
            var sec: std.ArrayList(u8) = .empty;
            defer sec.deinit(self.allocator);
            const needed_bytes: usize = @as(usize, DATA_BASE_OFFSET) + self.data.items.len;
            const pages: u32 = @intCast(@max(@as(usize, 1), (needed_bytes + 65535) / 65536));
            try writeUleb128(&sec, self.allocator, 1);
            try sec.append(self.allocator, 0x00); // min only
            try writeUleb128(&sec, self.allocator, pages);
            try writeSection(&out, self.allocator, Section.memory_sec, sec.items);
        }

        // 7. Export section: memory + all user functions + _start
        {
            var sec: std.ArrayList(u8) = .empty;
            defer sec.deinit(self.allocator);
            const export_count: u32 = 1 + @as(u32, @intCast(self.funcs.items.len)) + @as(u32, if (start_func_idx != null) 1 else 0);
            try writeUleb128(&sec, self.allocator, export_count);
            // Export memory
            try writeName(&sec, self.allocator, "memory");
            try sec.append(self.allocator, 0x02);
            try writeUleb128(&sec, self.allocator, 0);
            // Export user functions
            for (self.funcs.items) |f| {
                try writeName(&sec, self.allocator, f.name);
                try sec.append(self.allocator, 0x00);
                try writeUleb128(&sec, self.allocator, f.func_index);
            }
            if (start_func_idx) |sidx| {
                try writeName(&sec, self.allocator, "_start");
                try sec.append(self.allocator, 0x00);
                try writeUleb128(&sec, self.allocator, sidx);
            }
            try writeSection(&out, self.allocator, Section.export_sec, sec.items);
        }

        // 10. Code section
        {
            var sec: std.ArrayList(u8) = .empty;
            defer sec.deinit(self.allocator);
            try writeUleb128(&sec, self.allocator, @intCast(self.bodies.items.len));
            for (self.bodies.items) |body| {
                try writeUleb128(&sec, self.allocator, @intCast(body.len));
                try sec.appendSlice(self.allocator, body);
            }
            try writeSection(&out, self.allocator, Section.code_sec, sec.items);
        }

        // 11. Data section (active segment at DATA_BASE_OFFSET)
        if (self.data.items.len > 0) {
            var sec: std.ArrayList(u8) = .empty;
            defer sec.deinit(self.allocator);
            try writeUleb128(&sec, self.allocator, 1); // 1 segment
            try sec.append(self.allocator, 0x00); // active, memory 0
            try sec.append(self.allocator, Op.i32_const);
            try writeSleb128(&sec, self.allocator, DATA_BASE_OFFSET);
            try sec.append(self.allocator, Op.end);
            try writeUleb128(&sec, self.allocator, @intCast(self.data.items.len));
            try sec.appendSlice(self.allocator, self.data.items);
            try writeSection(&out, self.allocator, Section.data_sec, sec.items);
        }

        const wat = try self.generateWat(start_func_idx != null);
        errdefer self.allocator.free(wat);

        return .{
            .wasm = try out.toOwnedSlice(self.allocator),
            .wat = wat,
            .allocator = self.allocator,
        };
    }

    fn buildWriteBytesBody(self: *WasmCodegen) ![]u8 {
        var b: std.ArrayList(u8) = .empty;
        errdefer b.deinit(self.allocator);
        try b.append(self.allocator, 0x00); // 0 locals
        // iov.buf = local 0 at addr 0
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 0);
        try b.appendSlice(self.allocator, &.{ Op.i32_store, 0x02, 0x00 });
        // iov.len = local 1 at addr 4
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 4);
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 1);
        try b.appendSlice(self.allocator, &.{ Op.i32_store, 0x02, 0x00 });
        // fd_write(1, 0, 1, 8)
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 8);
        try b.append(self.allocator, Op.call);
        try writeUleb128(&b, self.allocator, FN_FD_WRITE);
        try b.append(self.allocator, Op.drop);
        try b.append(self.allocator, Op.end);
        return b.toOwnedSlice(self.allocator);
    }

    fn buildPrintI64Body(self: *WasmCodegen) ![]u8 {
        // param 0: val (i64)
        // local 1: pos (i32) = 48
        // local 2: is_neg (i32) = 0
        // local 3: uval (i64)
        var b: std.ArrayList(u8) = .empty;
        errdefer b.deinit(self.allocator);
        // 2 local groups: (2 x i32), (1 x i64)
        try writeUleb128(&b, self.allocator, 2);
        try writeUleb128(&b, self.allocator, 2);
        try b.append(self.allocator, ValType.t_i32);
        try writeUleb128(&b, self.allocator, 1);
        try b.append(self.allocator, ValType.t_i64);

        // pos = 48
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 48);
        try b.append(self.allocator, Op.local_set);
        try writeUleb128(&b, self.allocator, 1);

        // if val == 0: write '0' at [47], write_bytes(47, 1), return
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.i64_eqz);
        try b.appendSlice(self.allocator, &.{ Op.if_op, ValType.void_block });
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 47);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, '0');
        try b.appendSlice(self.allocator, &.{ Op.i32_store8, 0x00, 0x00 });
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 47);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.call);
        try writeUleb128(&b, self.allocator, FN_WRITE_BYTES);
        try b.append(self.allocator, Op.return_op);
        try b.append(self.allocator, Op.end);

        // if val < 0: is_neg = 1; uval = 0 - val else uval = val
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.i64_const);
        try writeSleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.i64_lt_s);
        try b.appendSlice(self.allocator, &.{ Op.if_op, ValType.void_block });
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.local_set);
        try writeUleb128(&b, self.allocator, 2);
        try b.append(self.allocator, Op.i64_const);
        try writeSleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.i64_sub);
        try b.append(self.allocator, Op.local_set);
        try writeUleb128(&b, self.allocator, 3);
        try b.append(self.allocator, Op.else_op);
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.local_set);
        try writeUleb128(&b, self.allocator, 3);
        try b.append(self.allocator, Op.end);

        // loop while uval != 0
        try b.appendSlice(self.allocator, &.{ Op.block, ValType.void_block });
        try b.appendSlice(self.allocator, &.{ Op.loop, ValType.void_block });
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 3);
        try b.append(self.allocator, Op.i64_eqz);
        try b.append(self.allocator, Op.br_if);
        try writeUleb128(&b, self.allocator, 1);

        // pos = pos - 1
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.i32_sub);
        try b.append(self.allocator, Op.local_tee);
        try writeUleb128(&b, self.allocator, 1);

        // mem[pos] = '0' + (uval % 10)
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 3);
        try b.append(self.allocator, Op.i64_const);
        try writeSleb128(&b, self.allocator, 10);
        try b.append(self.allocator, Op.i64_rem_u);
        try b.append(self.allocator, Op.i32_wrap_i64);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, '0');
        try b.append(self.allocator, Op.i32_add);
        try b.appendSlice(self.allocator, &.{ Op.i32_store8, 0x00, 0x00 });

        // uval = uval / 10
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 3);
        try b.append(self.allocator, Op.i64_const);
        try writeSleb128(&b, self.allocator, 10);
        try b.append(self.allocator, Op.i64_div_u);
        try b.append(self.allocator, Op.local_set);
        try writeUleb128(&b, self.allocator, 3);

        try b.append(self.allocator, Op.br);
        try writeUleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.end); // end loop
        try b.append(self.allocator, Op.end); // end block

        // if is_neg: pos -= 1; mem[pos] = '-'
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 2);
        try b.appendSlice(self.allocator, &.{ Op.if_op, ValType.void_block });
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.i32_sub);
        try b.append(self.allocator, Op.local_tee);
        try writeUleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, '-');
        try b.appendSlice(self.allocator, &.{ Op.i32_store8, 0x00, 0x00 });
        try b.append(self.allocator, Op.end);

        // write_bytes(pos, 48 - pos)
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 48);
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 1);
        try b.append(self.allocator, Op.i32_sub);
        try b.append(self.allocator, Op.call);
        try writeUleb128(&b, self.allocator, FN_WRITE_BYTES);
        try b.append(self.allocator, Op.end);

        return b.toOwnedSlice(self.allocator);
    }

    fn buildPrintBoolBody(self: *WasmCodegen) ![]u8 {
        var b: std.ArrayList(u8) = .empty;
        errdefer b.deinit(self.allocator);
        try b.append(self.allocator, 0x00); // 0 locals
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.i64_eqz);
        try b.appendSlice(self.allocator, &.{ Op.if_op, ValType.void_block });
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, OFFSET_FALSE);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 5);
        try b.append(self.allocator, Op.call);
        try writeUleb128(&b, self.allocator, FN_WRITE_BYTES);
        try b.append(self.allocator, Op.else_op);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, OFFSET_TRUE);
        try b.append(self.allocator, Op.i32_const);
        try writeSleb128(&b, self.allocator, 4);
        try b.append(self.allocator, Op.call);
        try writeUleb128(&b, self.allocator, FN_WRITE_BYTES);
        try b.append(self.allocator, Op.end);
        try b.append(self.allocator, Op.end);
        return b.toOwnedSlice(self.allocator);
    }

    fn buildWritePackedStrBody(self: *WasmCodegen) ![]u8 {
        // packed i64: high 32 bits = ptr, low 32 bits = len
        var b: std.ArrayList(u8) = .empty;
        errdefer b.deinit(self.allocator);
        try b.append(self.allocator, 0x00); // 0 locals
        // ptr = i32.wrap_i64(local 0 >> 32)
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.i64_const);
        try writeSleb128(&b, self.allocator, 32);
        try b.append(self.allocator, Op.i64_shr_u);
        try b.append(self.allocator, Op.i32_wrap_i64);
        // len = i32.wrap_i64(local 0)
        try b.append(self.allocator, Op.local_get);
        try writeUleb128(&b, self.allocator, 0);
        try b.append(self.allocator, Op.i32_wrap_i64);
        try b.append(self.allocator, Op.call);
        try writeUleb128(&b, self.allocator, FN_WRITE_BYTES);
        try b.append(self.allocator, Op.end);
        return b.toOwnedSlice(self.allocator);
    }

    const FuncCompiler = struct {
        cg: *WasmCodegen,
        func_info: FuncInfo,
        locals: std.StringHashMap(LocalInfo),
        extra_i64_locals: u32,
        code: std.ArrayList(u8),
        block_depth: u32,
        loops: std.ArrayList(LoopContext),

        fn init(cg: *WasmCodegen, func_info: FuncInfo) !FuncCompiler {
            var fc = FuncCompiler{
                .cg = cg,
                .func_info = func_info,
                .locals = std.StringHashMap(LocalInfo).init(cg.allocator),
                .extra_i64_locals = 0,
                .code = .empty,
                .block_depth = 0,
                .loops = .empty,
            };
            if (func_info.decl) |decl| {
                for (decl.params, 0..) |p, idx| {
                    try fc.locals.put(p.name, .{
                        .index = @intCast(idx),
                        .kind = func_info.param_kinds[idx],
                    });
                }
            }
            return fc;
        }

        fn deinit(self: *FuncCompiler) void {
            self.locals.deinit();
            self.code.deinit(self.cg.allocator);
            self.loops.deinit(self.cg.allocator);
        }

        fn allocTempLocal(self: *FuncCompiler) u32 {
            const idx = self.func_info.param_count + self.extra_i64_locals;
            self.extra_i64_locals += 1;
            return idx;
        }

        fn allocNamedLocal(self: *FuncCompiler, name: []const u8, kind: ValKind) !u32 {
            // Always allocate a fresh WASM local slot so inner-block shadowing
            // never clobbers an outer lexical binding's slot.
            const idx = self.allocTempLocal();
            try self.locals.put(name, .{ .index = idx, .kind = kind });
            return idx;
        }

        fn emitScopedStmts(self: *FuncCompiler, stmts: []const ast.Stmt) WasmError!void {
            const saved = try self.locals.clone();
            defer {
                self.locals.deinit();
                self.locals = saved;
            }
            try self.emitStmts(stmts);
        }

        fn emitStmts(self: *FuncCompiler, stmts: []const ast.Stmt) WasmError!void {
            for (stmts) |stmt| {
                try self.emitStmt(stmt);
            }
        }

        fn emitStmt(self: *FuncCompiler, stmt: ast.Stmt) WasmError!void {
            switch (stmt) {
                .LetDecl => |decl| {
                    var kind: ValKind = if (decl.type_name) |tn| parseTypeKind(tn) else .int;
                    if (decl.value) |val_expr| {
                        const inferred = try self.emitExpr(val_expr);
                        if (decl.type_name == null and inferred != .void_val) {
                            kind = inferred;
                        }
                        if (inferred == .void_val) {
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                        }
                    } else {
                        try self.code.append(self.cg.allocator, Op.i64_const);
                        try writeSleb128(&self.code, self.cg.allocator, 0);
                    }
                    const idx = try self.allocNamedLocal(decl.name, kind);
                    try self.code.append(self.cg.allocator, Op.local_set);
                    try writeUleb128(&self.code, self.cg.allocator, idx);
                },
                .ReturnStmt => |ret| {
                    if (ret.value) |val_expr| {
                        const k = try self.emitExpr(val_expr);
                        if (self.func_info.ret_kind == .void_val and k != .void_val) {
                            try self.code.append(self.cg.allocator, Op.drop);
                        } else if (self.func_info.ret_kind != .void_val and k == .void_val) {
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                        }
                    } else if (self.func_info.ret_kind != .void_val) {
                        try self.code.append(self.cg.allocator, Op.i64_const);
                        try writeSleb128(&self.code, self.cg.allocator, 0);
                    }
                    try self.code.append(self.cg.allocator, Op.return_op);
                },
                .IfStmt => |if_stmt| {
                    _ = try self.emitExpr(if_stmt.condition);
                    // Convert i64 condition != 0 to i32
                    try self.code.append(self.cg.allocator, Op.i64_const);
                    try writeSleb128(&self.code, self.cg.allocator, 0);
                    try self.code.append(self.cg.allocator, Op.i64_ne);
                    try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.void_block });
                    self.block_depth += 1;
                    try self.emitScopedStmts(if_stmt.then_block.statements);
                    if (if_stmt.else_block) |eb| {
                        try self.code.append(self.cg.allocator, Op.else_op);
                        try self.emitScopedStmts(eb.statements);
                    }
                    try self.code.append(self.cg.allocator, Op.end);
                    self.block_depth -= 1;
                },
                .WhileStmt => |ws| {
                    // block $break { loop $loop { if (!cond) br $break; block $continue { body }; continue_expr; br $loop } }
                    try self.code.appendSlice(self.cg.allocator, &.{ Op.block, ValType.void_block });
                    self.block_depth += 1;
                    const break_depth = self.block_depth;
                    try self.code.appendSlice(self.cg.allocator, &.{ Op.loop, ValType.void_block });
                    self.block_depth += 1;
                    const loop_depth = self.block_depth;

                    _ = try self.emitExpr(ws.condition);
                    try self.code.append(self.cg.allocator, Op.i64_eqz);
                    try self.code.append(self.cg.allocator, Op.br_if);
                    try writeUleb128(&self.code, self.cg.allocator, self.block_depth - break_depth);

                    try self.code.appendSlice(self.cg.allocator, &.{ Op.block, ValType.void_block });
                    self.block_depth += 1;
                    const continue_depth = self.block_depth;

                    try self.loops.append(self.cg.allocator, .{
                        .break_depth = break_depth,
                        .continue_depth = continue_depth,
                    });
                    defer _ = self.loops.pop();

                    try self.emitScopedStmts(ws.body.statements);

                    try self.code.append(self.cg.allocator, Op.end); // end $continue
                    self.block_depth -= 1;

                    if (ws.continue_expr) |ce| {
                        const ck = try self.emitExpr(ce);
                        if (ck != .void_val) try self.code.append(self.cg.allocator, Op.drop);
                    }

                    try self.code.append(self.cg.allocator, Op.br);
                    try writeUleb128(&self.code, self.cg.allocator, self.block_depth - loop_depth);
                    try self.code.append(self.cg.allocator, Op.end); // end $loop
                    self.block_depth -= 1;
                    try self.code.append(self.cg.allocator, Op.end); // end $break
                    self.block_depth -= 1;
                },
                .ForStmt => |fs| {
                    switch (fs.iterable.*) {
                        .RangeExpr => |rng| {
                            const saved_for_locals = try self.locals.clone();
                            defer {
                                self.locals.deinit();
                                self.locals = saved_for_locals;
                            }
                            const iter_idx = try self.allocNamedLocal(fs.iterator, .int);
                            const end_idx = self.allocTempLocal();
                            const step_idx = self.allocTempLocal();

                            _ = try self.emitExpr(rng.start);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, iter_idx);

                            _ = try self.emitExpr(rng.end);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, end_idx);

                            if (rng.step) |st| {
                                _ = try self.emitExpr(st);
                            } else {
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, 1);
                            }
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, step_idx);

                            try self.code.appendSlice(self.cg.allocator, &.{ Op.block, ValType.void_block });
                            self.block_depth += 1;
                            const break_depth = self.block_depth;
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.loop, ValType.void_block });
                            self.block_depth += 1;
                            const loop_depth = self.block_depth;

                            // Step == 0 exits immediately to avoid an infinite loop.
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, step_idx);
                            try self.code.append(self.cg.allocator, Op.i64_eqz);
                            try self.code.append(self.cg.allocator, Op.br_if);
                            try writeUleb128(&self.code, self.cg.allocator, self.block_depth - break_depth);

                            // Direction-aware exit condition:
                            //   step > 0: exit when iter > end (inclusive) or iter >= end (exclusive)
                            //   step < 0: exit when iter < end (inclusive) or iter <= end (exclusive)
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, step_idx);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                            try self.code.append(self.cg.allocator, Op.i64_gt_s);
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i32 });
                            self.block_depth += 1;
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, iter_idx);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, end_idx);
                            try self.code.append(self.cg.allocator, if (rng.inclusive) Op.i64_gt_s else Op.i64_ge_s);
                            try self.code.append(self.cg.allocator, Op.else_op);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, iter_idx);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, end_idx);
                            try self.code.append(self.cg.allocator, if (rng.inclusive) Op.i64_lt_s else Op.i64_le_s);
                            try self.code.append(self.cg.allocator, Op.end);
                            self.block_depth -= 1;
                            try self.code.append(self.cg.allocator, Op.br_if);
                            try writeUleb128(&self.code, self.cg.allocator, self.block_depth - break_depth);

                            // Inner $continue block so `continue` runs `iter += step` before looping!
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.block, ValType.void_block });
                            self.block_depth += 1;
                            const continue_depth = self.block_depth;

                            try self.loops.append(self.cg.allocator, .{
                                .break_depth = break_depth,
                                .continue_depth = continue_depth,
                            });
                            defer _ = self.loops.pop();

                            try self.emitScopedStmts(fs.body.statements);

                            try self.code.append(self.cg.allocator, Op.end); // end $continue
                            self.block_depth -= 1;

                            // For inclusive ranges, break before incrementing when `iter == end`
                            // (or when `iter + step` would overflow past `INT64_MAX`/`INT64_MIN`).
                            if (rng.inclusive) {
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, iter_idx);
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, end_idx);
                                try self.code.append(self.cg.allocator, Op.i64_eq);
                                try self.code.append(self.cg.allocator, Op.br_if);
                                try writeUleb128(&self.code, self.cg.allocator, self.block_depth - break_depth);
                            }

                            // Guard signed overflow on `iter + step` before updating `iter`.
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, step_idx);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                            try self.code.append(self.cg.allocator, Op.i64_gt_s);
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i32 });
                            self.block_depth += 1;
                            // step > 0: overflow if iter > maxInt(i64) - step
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, iter_idx);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, std.math.maxInt(i64));
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, step_idx);
                            try self.code.append(self.cg.allocator, Op.i64_sub);
                            try self.code.append(self.cg.allocator, Op.i64_gt_s);
                            try self.code.append(self.cg.allocator, Op.else_op);
                            // step < 0: overflow if iter < minInt(i64) - step
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, iter_idx);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, std.math.minInt(i64));
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, step_idx);
                            try self.code.append(self.cg.allocator, Op.i64_sub);
                            try self.code.append(self.cg.allocator, Op.i64_lt_s);
                            try self.code.append(self.cg.allocator, Op.end);
                            self.block_depth -= 1;
                            try self.code.append(self.cg.allocator, Op.br_if);
                            try writeUleb128(&self.code, self.cg.allocator, self.block_depth - break_depth);

                            // iter = iter + step
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, iter_idx);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, step_idx);
                            try self.code.append(self.cg.allocator, Op.i64_add);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, iter_idx);

                            try self.code.append(self.cg.allocator, Op.br);
                            try writeUleb128(&self.code, self.cg.allocator, self.block_depth - loop_depth);
                            try self.code.append(self.cg.allocator, Op.end);
                            self.block_depth -= 1;
                            try self.code.append(self.cg.allocator, Op.end);
                            self.block_depth -= 1;
                        },
                        else => return WasmError.UnsupportedStatement,
                    }
                },
                .BreakStmt => {
                    if (self.loops.items.len == 0) return WasmError.BreakOutsideLoop;
                    const top = self.loops.items[self.loops.items.len - 1];
                    try self.code.append(self.cg.allocator, Op.br);
                    try writeUleb128(&self.code, self.cg.allocator, self.block_depth - top.break_depth);
                },
                .ContinueStmt => {
                    if (self.loops.items.len == 0) return WasmError.ContinueOutsideLoop;
                    const top = self.loops.items[self.loops.items.len - 1];
                    try self.code.append(self.cg.allocator, Op.br);
                    try writeUleb128(&self.code, self.cg.allocator, self.block_depth - top.continue_depth);
                },
                .BlockStmt => |blk| {
                    try self.emitScopedStmts(blk.statements);
                },
                .ExprStmt => |expr| {
                    const kind = try self.emitExpr(expr);
                    if (kind != .void_val) {
                        try self.code.append(self.cg.allocator, Op.drop);
                    }
                },
                .AssertStmt => |asrt| {
                    _ = try self.emitExpr(asrt.condition);
                    try self.code.append(self.cg.allocator, Op.i64_eqz);
                    try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.void_block });
                    try self.code.append(self.cg.allocator, Op.unreachable_op);
                    try self.code.append(self.cg.allocator, Op.end);
                },
                .ImportDecl, .FnDecl, .StructDecl, .EnumDecl, .TypeAliasDecl => {},
                else => return WasmError.UnsupportedStatement,
            }
        }

        fn emitPrintValue(self: *FuncCompiler, expr: *const ast.Expr) WasmError!void {
            switch (expr.*) {
                .StringLiteral => |sl| {
                    const raw = stripStringQuotes(sl.value);
                    const s = try self.cg.internString(raw);
                    try self.code.append(self.cg.allocator, Op.i32_const);
                    try writeSleb128(&self.code, self.cg.allocator, s.offset);
                    try self.code.append(self.cg.allocator, Op.i32_const);
                    try writeSleb128(&self.code, self.cg.allocator, s.len);
                    try self.code.append(self.cg.allocator, Op.call);
                    try writeUleb128(&self.code, self.cg.allocator, FN_WRITE_BYTES);
                },
                .InterpolatedString => |istr| {
                    for (istr.parts, 0..) |part, i| {
                        if (part.len > 0) {
                            const s = try self.cg.internString(part);
                            try self.code.append(self.cg.allocator, Op.i32_const);
                            try writeSleb128(&self.code, self.cg.allocator, s.offset);
                            try self.code.append(self.cg.allocator, Op.i32_const);
                            try writeSleb128(&self.code, self.cg.allocator, s.len);
                            try self.code.append(self.cg.allocator, Op.call);
                            try writeUleb128(&self.code, self.cg.allocator, FN_WRITE_BYTES);
                        }
                        if (i < istr.expressions.len) {
                            try self.emitPrintValue(&istr.expressions[i]);
                        }
                    }
                },
                else => {
                    const kind = try self.emitExpr(expr);
                    switch (kind) {
                        .str => {
                            try self.code.append(self.cg.allocator, Op.call);
                            try writeUleb128(&self.code, self.cg.allocator, FN_WRITE_PACKED_STR);
                        },
                        .bool_val => {
                            try self.code.append(self.cg.allocator, Op.call);
                            try writeUleb128(&self.code, self.cg.allocator, FN_PRINT_BOOL);
                        },
                        .int => {
                            try self.code.append(self.cg.allocator, Op.call);
                            try writeUleb128(&self.code, self.cg.allocator, FN_PRINT_I64);
                        },
                        .void_val => {},
                    }
                },
            }
        }

        fn emitExpr(self: *FuncCompiler, expr: *const ast.Expr) WasmError!ValKind {
            switch (expr.*) {
                .IntegerLiteral => |lit| {
                    if (lit.value < std.math.minInt(i64) or lit.value > std.math.maxInt(u64)) {
                        return WasmError.UnsupportedExpression;
                    }
                    const val_i64: i64 = if (lit.value > std.math.maxInt(i64))
                        @bitCast(@as(u64, @intCast(lit.value)))
                    else
                        @intCast(lit.value);
                    try self.code.append(self.cg.allocator, Op.i64_const);
                    try writeSleb128(&self.code, self.cg.allocator, val_i64);
                    return .int;
                },
                .BooleanLiteral => |lit| {
                    try self.code.append(self.cg.allocator, Op.i64_const);
                    try writeSleb128(&self.code, self.cg.allocator, if (lit.value) 1 else 0);
                    return .bool_val;
                },
                .StringLiteral => |sl| {
                    const raw = stripStringQuotes(sl.value);
                    const s = try self.cg.internString(raw);
                    const packed_val: i64 = @bitCast((@as(u64, s.offset) << 32) | @as(u64, s.len));
                    try self.code.append(self.cg.allocator, Op.i64_const);
                    try writeSleb128(&self.code, self.cg.allocator, packed_val);
                    return .str;
                },
                .Identifier => |id| {
                    const info = self.locals.get(id.name) orelse return WasmError.UndefinedVariable;
                    try self.code.append(self.cg.allocator, Op.local_get);
                    try writeUleb128(&self.code, self.cg.allocator, info.index);
                    return info.kind;
                },
                .UnaryExpr => |un| {
                    const k = try self.emitExpr(un.operand);
                    if (k == .void_val) return WasmError.UnsupportedExpression;
                    switch (un.op) {
                        .Neg => {
                            // 0 - x: swap via temp local
                            const tmp = self.allocTempLocal();
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, tmp);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, tmp);
                            try self.code.append(self.cg.allocator, Op.i64_sub);
                            return .int;
                        },
                        .Not => {
                            try self.code.append(self.cg.allocator, Op.i64_eqz);
                            try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                            return .bool_val;
                        },
                        .BitNot => {
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, -1);
                            try self.code.append(self.cg.allocator, Op.i64_xor);
                            return .int;
                        },
                        else => return k,
                    }
                },
                .AssignmentExpr => |asgn| {
                    switch (asgn.target.*) {
                        .Identifier => |id| {
                            const info = self.locals.get(id.name) orelse return WasmError.UndefinedVariable;
                            const vk = try self.emitExpr(asgn.value);
                            if (vk == .void_val) return WasmError.UnsupportedExpression;
                            try self.code.append(self.cg.allocator, Op.local_tee);
                            try writeUleb128(&self.code, self.cg.allocator, info.index);
                            return vk;
                        },
                        else => return WasmError.UnsupportedExpression,
                    }
                },
                .BinaryExpr => |bin| {
                    if (bin.op == .Assign) {
                        switch (bin.left.*) {
                            .Identifier => |id| {
                                const info = self.locals.get(id.name) orelse return WasmError.UndefinedVariable;
                                const vk = try self.emitExpr(bin.right);
                                if (vk == .void_val) return WasmError.UnsupportedExpression;
                                try self.code.append(self.cg.allocator, Op.local_tee);
                                try writeUleb128(&self.code, self.cg.allocator, info.index);
                                return vk;
                            },
                            else => return WasmError.UnsupportedExpression,
                        }
                    }

                    // Short-circuiting logical `&&` and `||` with boolean normalization (`1 && 2 == 1`).
                    if (bin.op == .And) {
                        if ((try self.emitExpr(bin.left)) == .void_val) return WasmError.UnsupportedExpression;
                        try self.code.append(self.cg.allocator, Op.i64_const);
                        try writeSleb128(&self.code, self.cg.allocator, 0);
                        try self.code.append(self.cg.allocator, Op.i64_ne);
                        try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                        self.block_depth += 1;
                        if ((try self.emitExpr(bin.right)) == .void_val) return WasmError.UnsupportedExpression;
                        try self.code.append(self.cg.allocator, Op.i64_const);
                        try writeSleb128(&self.code, self.cg.allocator, 0);
                        try self.code.append(self.cg.allocator, Op.i64_ne);
                        try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                        try self.code.append(self.cg.allocator, Op.else_op);
                        try self.code.append(self.cg.allocator, Op.i64_const);
                        try writeSleb128(&self.code, self.cg.allocator, 0);
                        try self.code.append(self.cg.allocator, Op.end);
                        self.block_depth -= 1;
                        return .bool_val;
                    }
                    if (bin.op == .Or) {
                        if ((try self.emitExpr(bin.left)) == .void_val) return WasmError.UnsupportedExpression;
                        try self.code.append(self.cg.allocator, Op.i64_const);
                        try writeSleb128(&self.code, self.cg.allocator, 0);
                        try self.code.append(self.cg.allocator, Op.i64_ne);
                        try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                        self.block_depth += 1;
                        try self.code.append(self.cg.allocator, Op.i64_const);
                        try writeSleb128(&self.code, self.cg.allocator, 1);
                        try self.code.append(self.cg.allocator, Op.else_op);
                        if ((try self.emitExpr(bin.right)) == .void_val) return WasmError.UnsupportedExpression;
                        try self.code.append(self.cg.allocator, Op.i64_const);
                        try writeSleb128(&self.code, self.cg.allocator, 0);
                        try self.code.append(self.cg.allocator, Op.i64_ne);
                        try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                        try self.code.append(self.cg.allocator, Op.end);
                        self.block_depth -= 1;
                        return .bool_val;
                    }

                    if ((try self.emitExpr(bin.left)) == .void_val) return WasmError.UnsupportedExpression;
                    if ((try self.emitExpr(bin.right)) == .void_val) return WasmError.UnsupportedExpression;

                    switch (bin.op) {
                        .Add => {
                            try self.code.append(self.cg.allocator, Op.i64_add);
                            return .int;
                        },
                        .CheckedAdd, .SaturatingAdd, .ClampAdd => {
                            const lhs_tmp = self.allocTempLocal();
                            const rhs_tmp = self.allocTempLocal();
                            const res_tmp = self.allocTempLocal();
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_add);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            // Overflow iff ((res ^ lhs) & (res ^ rhs)) < 0
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_xor);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_xor);
                            try self.code.append(self.cg.allocator, Op.i64_and);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                            try self.code.append(self.cg.allocator, Op.i64_lt_s);
                            if (bin.op == .CheckedAdd) {
                                try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.void_block, Op.unreachable_op, Op.end });
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            } else {
                                try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, 0);
                                try self.code.append(self.cg.allocator, Op.i64_lt_s);
                                try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, std.math.minInt(i64));
                                try self.code.append(self.cg.allocator, Op.else_op);
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, std.math.maxInt(i64));
                                try self.code.append(self.cg.allocator, Op.end);
                                try self.code.append(self.cg.allocator, Op.else_op);
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                                try self.code.append(self.cg.allocator, Op.end);
                            }
                            return .int;
                        },
                        .Sub => {
                            try self.code.append(self.cg.allocator, Op.i64_sub);
                            return .int;
                        },
                        .CheckedSub, .SaturatingSub, .ClampSub => {
                            const lhs_tmp = self.allocTempLocal();
                            const rhs_tmp = self.allocTempLocal();
                            const res_tmp = self.allocTempLocal();
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_sub);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            // Overflow iff ((lhs ^ rhs) & (lhs ^ res)) < 0
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_xor);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_xor);
                            try self.code.append(self.cg.allocator, Op.i64_and);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                            try self.code.append(self.cg.allocator, Op.i64_lt_s);
                            if (bin.op == .CheckedSub) {
                                try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.void_block, Op.unreachable_op, Op.end });
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            } else {
                                try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, 0);
                                try self.code.append(self.cg.allocator, Op.i64_lt_s);
                                try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, std.math.maxInt(i64));
                                try self.code.append(self.cg.allocator, Op.else_op);
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, std.math.minInt(i64));
                                try self.code.append(self.cg.allocator, Op.end);
                                try self.code.append(self.cg.allocator, Op.else_op);
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                                try self.code.append(self.cg.allocator, Op.end);
                            }
                            return .int;
                        },
                        .Mul => {
                            try self.code.append(self.cg.allocator, Op.i64_mul);
                            return .int;
                        },
                        .CheckedMul, .SaturatingMul, .ClampMul => {
                            const lhs_tmp = self.allocTempLocal();
                            const rhs_tmp = self.allocTempLocal();
                            const res_tmp = self.allocTempLocal();
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_mul);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            // Overflow if rhs != 0 && ((lhs == MIN && rhs == -1) || res / rhs != lhs)
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                            try self.code.append(self.cg.allocator, Op.i64_ne);
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                            // Check MIN * -1 first so i64.div_s never traps on MIN / -1
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, std.math.minInt(i64));
                            try self.code.append(self.cg.allocator, Op.i64_eq);
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 1);
                            try self.code.append(self.cg.allocator, Op.i64_ne);
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                            if (bin.op == .CheckedMul) {
                                try self.code.append(self.cg.allocator, Op.unreachable_op);
                            } else {
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, 0);
                                try self.code.append(self.cg.allocator, Op.i64_lt_s);
                                try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, std.math.maxInt(i64));
                                try self.code.append(self.cg.allocator, Op.else_op);
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, std.math.minInt(i64));
                                try self.code.append(self.cg.allocator, Op.end);
                            }
                            try self.code.append(self.cg.allocator, Op.else_op);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            try self.code.append(self.cg.allocator, Op.end);
                            try self.code.append(self.cg.allocator, Op.else_op);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_div_s);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_ne);
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                            if (bin.op == .CheckedMul) {
                                try self.code.append(self.cg.allocator, Op.unreachable_op);
                            } else {
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                                try self.code.append(self.cg.allocator, Op.local_get);
                                try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                                try self.code.append(self.cg.allocator, Op.i64_xor);
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, 0);
                                try self.code.append(self.cg.allocator, Op.i64_lt_s);
                                try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, std.math.minInt(i64));
                                try self.code.append(self.cg.allocator, Op.else_op);
                                try self.code.append(self.cg.allocator, Op.i64_const);
                                try writeSleb128(&self.code, self.cg.allocator, std.math.maxInt(i64));
                                try self.code.append(self.cg.allocator, Op.end);
                            }
                            try self.code.append(self.cg.allocator, Op.else_op);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            try self.code.append(self.cg.allocator, Op.end);
                            try self.code.append(self.cg.allocator, Op.end);
                            try self.code.append(self.cg.allocator, Op.else_op);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, res_tmp);
                            try self.code.append(self.cg.allocator, Op.end);
                            return .int;
                        },
                        .Div, .IntDiv, .CheckedDiv => {
                            try self.code.append(self.cg.allocator, Op.i64_div_s);
                            return .int;
                        },
                        .SaturatingDiv => {
                            // Saturate `i64::MIN / -1` to `i64::MAX` instead of trapping!
                            const lhs_tmp = self.allocTempLocal();
                            const rhs_tmp = self.allocTempLocal();
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_set);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, std.math.minInt(i64));
                            try self.code.append(self.cg.allocator, Op.i64_eq);
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, -1);
                            try self.code.append(self.cg.allocator, Op.i64_eq);
                            try self.code.appendSlice(self.cg.allocator, &.{ Op.if_op, ValType.t_i64 });
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, std.math.maxInt(i64));
                            try self.code.append(self.cg.allocator, Op.else_op);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_div_s);
                            try self.code.append(self.cg.allocator, Op.end);
                            try self.code.append(self.cg.allocator, Op.else_op);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, lhs_tmp);
                            try self.code.append(self.cg.allocator, Op.local_get);
                            try writeUleb128(&self.code, self.cg.allocator, rhs_tmp);
                            try self.code.append(self.cg.allocator, Op.i64_div_s);
                            try self.code.append(self.cg.allocator, Op.end);
                            return .int;
                        },
                        .Mod => {
                            try self.code.append(self.cg.allocator, Op.i64_rem_s);
                            return .int;
                        },
                        .BitAnd => {
                            try self.code.append(self.cg.allocator, Op.i64_and);
                            return .int;
                        },
                        .BitOr => {
                            try self.code.append(self.cg.allocator, Op.i64_or);
                            return .int;
                        },
                        .BitXor => {
                            try self.code.append(self.cg.allocator, Op.i64_xor);
                            return .int;
                        },
                        .LeftShift => {
                            try self.code.append(self.cg.allocator, Op.i64_shl);
                            return .int;
                        },
                        .RightShift => {
                            try self.code.append(self.cg.allocator, Op.i64_shr_s);
                            return .int;
                        },
                        .Equal => {
                            try self.code.append(self.cg.allocator, Op.i64_eq);
                            try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                            return .bool_val;
                        },
                        .NotEqual => {
                            try self.code.append(self.cg.allocator, Op.i64_ne);
                            try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                            return .bool_val;
                        },
                        .Less => {
                            try self.code.append(self.cg.allocator, Op.i64_lt_s);
                            try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                            return .bool_val;
                        },
                        .LessEq => {
                            try self.code.append(self.cg.allocator, Op.i64_le_s);
                            try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                            return .bool_val;
                        },
                        .Greater => {
                            try self.code.append(self.cg.allocator, Op.i64_gt_s);
                            try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                            return .bool_val;
                        },
                        .GreaterEq => {
                            try self.code.append(self.cg.allocator, Op.i64_ge_s);
                            try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                            return .bool_val;
                        },
                        .And => {
                            // (a != 0) & (b != 0)
                            try self.code.append(self.cg.allocator, Op.i64_and);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                            try self.code.append(self.cg.allocator, Op.i64_ne);
                            try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                            return .bool_val;
                        },
                        .Or => {
                            try self.code.append(self.cg.allocator, Op.i64_or);
                            try self.code.append(self.cg.allocator, Op.i64_const);
                            try writeSleb128(&self.code, self.cg.allocator, 0);
                            try self.code.append(self.cg.allocator, Op.i64_ne);
                            try self.code.append(self.cg.allocator, Op.i64_extend_i32_u);
                            return .bool_val;
                        },
                        else => return WasmError.UnsupportedExpression,
                    }
                },
                .CallExpr => |call_expr| {
                    const callee_name = switch (call_expr.callee.*) {
                        .Identifier => |id| id.name,
                        else => return WasmError.UnsupportedExpression,
                    };

                    // Builtin print / println
                    if (std.mem.eql(u8, callee_name, "print") or std.mem.eql(u8, callee_name, "println")) {
                        for (call_expr.args, 0..) |arg, idx| {
                            if (idx > 0) {
                                try self.code.append(self.cg.allocator, Op.i32_const);
                                try writeSleb128(&self.code, self.cg.allocator, OFFSET_SPACE);
                                try self.code.append(self.cg.allocator, Op.i32_const);
                                try writeSleb128(&self.code, self.cg.allocator, 1);
                                try self.code.append(self.cg.allocator, Op.call);
                                try writeUleb128(&self.code, self.cg.allocator, FN_WRITE_BYTES);
                            }
                            try self.emitPrintValue(arg);
                        }
                        if (std.mem.eql(u8, callee_name, "println")) {
                            try self.code.append(self.cg.allocator, Op.i32_const);
                            try writeSleb128(&self.code, self.cg.allocator, OFFSET_NEWLINE);
                            try self.code.append(self.cg.allocator, Op.i32_const);
                            try writeSleb128(&self.code, self.cg.allocator, 1);
                            try self.code.append(self.cg.allocator, Op.call);
                            try writeUleb128(&self.code, self.cg.allocator, FN_WRITE_BYTES);
                        }
                        return .void_val;
                    }

                    const slot = self.cg.func_map.get(callee_name) orelse return WasmError.UndefinedFunction;
                    const target_fn = self.cg.funcs.items[slot];
                    if (call_expr.args.len != target_fn.param_count) {
                        return WasmError.ArityMismatch;
                    }
                    for (call_expr.args) |arg| {
                        _ = try self.emitExpr(arg);
                    }
                    try self.code.append(self.cg.allocator, Op.call);
                    try writeUleb128(&self.code, self.cg.allocator, target_fn.func_index);
                    return target_fn.ret_kind;
                },
                else => return WasmError.UnsupportedExpression,
            }
        }
    };

    fn compileFunction(self: *WasmCodegen, func_info: FuncInfo, stmts: []const ast.Stmt) ![]u8 {
        var fc = try FuncCompiler.init(self, func_info);
        defer fc.deinit();

        try fc.emitStmts(stmts);

        // Ensure non-void functions fall through with a default i64 0 value so
        // WASM stack validation succeeds even when all branches return.
        if (func_info.ret_kind != .void_val) {
            try fc.code.append(self.allocator, Op.i64_const);
            try writeSleb128(&fc.code, self.allocator, 0);
        }
        try fc.code.append(self.allocator, Op.end);

        // Prepend local declarations header.
        var body: std.ArrayList(u8) = .empty;
        errdefer body.deinit(self.allocator);
        if (fc.extra_i64_locals > 0) {
            try writeUleb128(&body, self.allocator, 1);
            try writeUleb128(&body, self.allocator, fc.extra_i64_locals);
            try body.append(self.allocator, ValType.t_i64);
        } else {
            try body.append(self.allocator, 0x00);
        }
        try body.appendSlice(self.allocator, fc.code.items);
        return body.toOwnedSlice(self.allocator);
    }

    fn generateWat(self: *WasmCodegen, has_start: bool) ![]u8 {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer buf.deinit();
        const w = &buf.writer;

        try w.writeAll("(module\n");
        try w.writeAll("  (import \"wasi_snapshot_preview1\" \"fd_write\" (func $fd_write (param i32 i32 i32 i32) (result i32)))\n");
        try w.writeAll("  (memory (export \"memory\") 1)\n");
        try w.print("  (data (i32.const {d}) \"...{d} bytes...\")\n", .{ DATA_BASE_OFFSET, self.data.items.len });
        try w.writeAll("  ;; Runtime helpers: $__write_bytes, $__print_i64, $__print_bool, $__write_packed_str\n");
        for (self.funcs.items) |f| {
            try w.print("  (func ${s} (export \"{s}\")", .{ f.name, f.name });
            var i: u32 = 0;
            while (i < f.param_count) : (i += 1) {
                try w.writeAll(" (param i64)");
            }
            if (f.ret_kind != .void_val) {
                try w.writeAll(" (result i64)");
            }
            const body_idx = f.func_index - 1;
            const body_len = if (body_idx < self.bodies.items.len) self.bodies.items[body_idx].len else 0;
            try w.print(" ;; {d} bytes\n  )\n", .{body_len});
        }
        if (has_start) {
            try w.writeAll("  (func $_start (export \"_start\") (call $main))\n");
        }
        try w.writeAll(")\n");
        return buf.toOwnedSlice();
    }
};

fn writeSection(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: u8, payload: []const u8) !void {
    try out.append(allocator, id);
    try writeUleb128(out, allocator, @intCast(payload.len));
    try out.appendSlice(allocator, payload);
}

fn writeName(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    try writeUleb128(out, allocator, @intCast(name.len));
    try out.appendSlice(allocator, name);
}

fn writeUleb128(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value_in: u32) !void {
    var value = value_in;
    while (true) {
        var byte: u8 = @intCast(value & 0x7F);
        value >>= 7;
        if (value != 0) byte |= 0x80;
        try out.append(allocator, byte);
        if (value == 0) break;
    }
}

fn writeSleb128(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value_in: i64) !void {
    var value = value_in;
    while (true) {
        var byte: u8 = @intCast(value & 0x7F);
        value >>= 7;
        const done = (value == 0 and (byte & 0x40) == 0) or (value == -1 and (byte & 0x40) != 0);
        if (!done) byte |= 0x80;
        try out.append(allocator, byte);
        if (done) break;
    }
}

test "wasm_codegen emits valid wasm header and exports" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const loc = ast.SourceLocation{ .line = 1, .column = 1 };
    const lit = try allocator.create(ast.Expr);
    defer allocator.destroy(lit);
    lit.* = .{ .IntegerLiteral = ast.IntegerLiteral.init(42, loc) };

    const ret = try ast.ReturnStmt.init(allocator, lit, loc);
    defer allocator.destroy(ret);

    const body_stmts = try allocator.alloc(ast.Stmt, 1);
    defer allocator.free(body_stmts);
    body_stmts[0] = .{ .ReturnStmt = ret };

    const blk = try ast.BlockStmt.init(allocator, body_stmts, loc);
    defer allocator.destroy(blk);

    const fn_decl = try ast.FnDecl.init(allocator, "answer", &.{}, "int", blk, false, &.{}, false, loc);
    defer allocator.destroy(fn_decl);

    const prog_stmts = try allocator.alloc(ast.Stmt, 1);
    defer allocator.free(prog_stmts);
    prog_stmts[0] = .{ .FnDecl = fn_decl };

    var prog = ast.Program{ .statements = prog_stmts };

    var cg = WasmCodegen.init(allocator);
    defer cg.deinit();

    var res = try cg.compile(&prog);
    defer res.deinit();

    try testing.expect(res.wasm.len > 16);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 }, res.wasm[0..8]);
    try testing.expect(std.mem.indexOf(u8, res.wat, "(func $answer (export \"answer\") (result i64)") != null);
}
