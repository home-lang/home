//! x86-64 SSA AOT Backend — SysV AMD64 (Linux/macOS) & Win64 ABI (Windows) (#1088, D017).
//!
//! Lowers verified `ir.ModuleIr` into x86-64 relocatable object files:
//! - ELF64 x86-64 `.o` (Linux SysV AMD64)
//! - Mach-O x86-64 `.o` (macOS Intel SysV AMD64)
//! - COFF x86-64 `.obj` (Windows x64 ABI with 32-byte shadow space)

const std = @import("std");
const Io = std.Io;
const codegen = @import("codegen");
const x64 = codegen.x64;
const macho = codegen.macho;
const elf = codegen.elf;
const dwarf = codegen.dwarf;
const aot_rt = @import("aot_rt");
const ir = @import("ir.zig");
const coff = @import("coff.zig");

pub const X64Abi = enum { sysv, win64 };
pub const X64ObjFormat = enum { elf, macho, coff };

pub const EmitResult = struct {
    func_count: usize,
    code_bytes: usize,
    stackmaps: []aot_rt.stackmap.StackMapEntry,

    pub fn deinit(self: *EmitResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stackmaps);
    }
};

const PendingCall = struct {
    rel32_pos: usize,
    next_ip: usize,
    symbol: []u8,
};

pub const X64SsaBackend = struct {
    allocator: std.mem.Allocator,
    abi: X64Abi,
    format: X64ObjFormat,
    asm_buf: x64.Assembler,
    fn_offsets: std.StringHashMap(usize),
    symbols: std.ArrayListUnmanaged(dwarf.FuncSymbol) = .empty,
    pending_calls: std.ArrayListUnmanaged(PendingCall) = .empty,
    stackmaps: std.ArrayListUnmanaged(aot_rt.stackmap.StackMapEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator, abi: X64Abi, format: X64ObjFormat) X64SsaBackend {
        return .{
            .allocator = allocator,
            .abi = abi,
            .format = format,
            .asm_buf = x64.Assembler.init(allocator),
            .fn_offsets = std.StringHashMap(usize).init(allocator),
        };
    }

    pub fn deinit(self: *X64SsaBackend) void {
        self.asm_buf.deinit();
        var it = self.fn_offsets.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.fn_offsets.deinit();
        for (self.symbols.items) |s| self.allocator.free(s.name);
        self.symbols.deinit(self.allocator);
        for (self.pending_calls.items) |pc| self.allocator.free(pc.symbol);
        self.pending_calls.deinit(self.allocator);
        self.stackmaps.deinit(self.allocator);
    }

    pub fn emitModuleObject(
        self: *X64SsaBackend,
        io: Io,
        mod: *const ir.ModuleIr,
        out_path: []const u8,
        source_file: []const u8,
    ) !EmitResult {
        for (mod.functions.items) |*f| {
            try self.emitFunction(f);
        }

        var coff_relocs: std.ArrayListUnmanaged(coff.CoffReloc) = .empty;
        defer coff_relocs.deinit(self.allocator);

        for (self.pending_calls.items) |pc| {
            if (self.fn_offsets.get(pc.symbol)) |target_off| {
                const delta: i32 = @intCast(@as(i64, @intCast(target_off)) - @as(i64, @intCast(pc.next_ip)));
                std.mem.writeInt(i32, self.asm_buf.code.items[pc.rel32_pos..][0..4], delta, .little);
            } else {
                try coff_relocs.append(self.allocator, .{
                    .offset = @intCast(pc.rel32_pos),
                    .symbol_name = pc.symbol,
                    .reloc_type = 0x0004, // IMAGE_REL_AMD64_REL32
                });
            }
        }

        const code = self.asm_buf.code.items;
        const base_name = std.fs.path.basename(source_file);

        switch (self.format) {
            .elf => {
                var writer = elf.ElfWriter.init(self.allocator, code, &.{});
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path);
            },
            .macho => {
                var writer = macho.MachOWriter.init(self.allocator, code, &.{});
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path, &.{});
            },
            .coff => {
                var csyms = try self.allocator.alloc(coff.CoffSymbol, self.symbols.items.len);
                defer self.allocator.free(csyms);
                for (self.symbols.items, 0..) |s, i| {
                    csyms[i] = .{ .name = s.name, .offset = @intCast(s.code_offset) };
                }
                try coff.writeCoffObject(self.allocator, io, out_path, .amd64, code, csyms, coff_relocs.items);
            },
        }

        return .{
            .func_count = mod.functions.items.len,
            .code_bytes = code.len,
            .stackmaps = try self.stackmaps.toOwnedSlice(self.allocator),
        };
    }

    fn argReg(self: *const X64SsaBackend, idx: usize) x64.Register {
        if (self.abi == .win64) {
            return switch (idx) {
                0 => .rcx,
                1 => .rdx,
                2 => .r8,
                3 => .r9,
                else => .rax,
            };
        }
        return switch (idx) {
            0 => .rdi,
            1 => .rsi,
            2 => .rdx,
            3 => .rcx,
            4 => .r8,
            5 => .r9,
            else => .rax,
        };
    }

    fn slotOff(id: ir.ValueId) i32 {
        return -@as(i32, @intCast((@as(usize, id) + 1) * 8));
    }

    fn emitFunction(self: *X64SsaBackend, f: *const ir.FunctionIr) !void {
        const start_pos = self.asm_buf.code.items.len;
        try self.fn_offsets.put(try self.allocator.dupe(u8, f.name), start_pos);

        const shadow: u32 = if (self.abi == .win64) 32 else 0;
        const locals_bytes: u32 = @intCast(@max(f.insts.items.len, 1) * 8);
        const frame_bytes: u32 = std.mem.alignForward(u32, locals_bytes + shadow, 16);

        var gc_slot_bitmap: u64 = 0;
        for (f.insts.items) |inst| {
            if (!inst.dead and inst.ty.isGcTraced() and inst.id < 64) {
                gc_slot_bitmap |= (@as(u64, 1) << @intCast(inst.id));
            }
        }

        // Standard x86-64 prologue: push rbp; mov rbp, rsp; sub rsp, frame_bytes
        try self.asm_buf.pushReg(.rbp);
        try self.asm_buf.movRegReg(.rbp, .rsp);
        if (frame_bytes > 0) {
            try self.asm_buf.subRegImm32(.rsp, @intCast(frame_bytes));
        }

        for ([_]bool{ false, true }) |cold_pass| {
            for (f.blocks.items) |blk| {
                if (blk.is_cold != cold_pass) continue;
                for (blk.insts.items) |iid| {
                    const inst = f.insts.items[iid];
                    if (inst.dead) continue;
                    try self.emitInst(f, inst, frame_bytes, gc_slot_bitmap);
                }
            }
        }

        const end_pos = self.asm_buf.code.items.len;
        try self.symbols.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, f.name),
            .code_offset = start_pos,
            .code_size = end_pos - start_pos,
            .decl_line = 1,
        });
    }

    fn emitInst(self: *X64SsaBackend, f: *const ir.FunctionIr, inst: ir.Inst, frame_bytes: u32, gc_slot_bitmap: u64) !void {
        const dst_off = slotOff(inst.id);
        switch (inst.op) {
            .param => {
                const reg = self.argReg(@intCast(inst.imm_i64));
                try self.asm_buf.movMemReg(.rbp, dst_off, reg);
            },
            .const_i64, .const_bool => {
                try self.asm_buf.movRegImm64(.rax, inst.imm_i64);
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .const_f64 => {
                const bits: i64 = @bitCast(inst.imm_f64);
                try self.asm_buf.movRegImm64(.rax, bits);
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .alloc_local => {
                try self.asm_buf.movRegImm64(.rax, 0);
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .load_local => {
                try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.a));
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .store_local => {
                try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.b));
                try self.asm_buf.movMemReg(.rbp, slotOff(inst.a), .rax);
            },
            .add_i64, .sub_i64, .mul_i64, .bit_and, .bit_or, .bit_xor => {
                try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.a));
                try self.asm_buf.movRegMem(.r10, .rbp, slotOff(inst.b));
                switch (inst.op) {
                    .add_i64 => try self.asm_buf.addRegReg(.rax, .r10),
                    .sub_i64 => try self.asm_buf.subRegReg(.rax, .r10),
                    .mul_i64 => try self.asm_buf.imulRegReg(.rax, .r10),
                    .bit_and => try self.asm_buf.andRegReg(.rax, .r10),
                    .bit_or => try self.asm_buf.orRegReg(.rax, .r10),
                    .bit_xor => try self.asm_buf.xorRegReg(.rax, .r10),
                    else => unreachable,
                }
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .add_f64, .sub_f64, .mul_f64, .div_f64 => {
                try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.a));
                try self.asm_buf.movRegMem(.r10, .rbp, slotOff(inst.b));
                // movq xmm0, rax (66 48 0F 6E C0); movq xmm1, r10 (66 49 0F 6E CA)
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0, 0x66, 0x49, 0x0F, 0x6E, 0xCA });
                switch (inst.op) {
                    .add_f64 => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x0F, 0x58, 0xC1 }), // addsd xmm0, xmm1
                    .sub_f64 => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x0F, 0x5C, 0xC1 }), // subsd xmm0, xmm1
                    .mul_f64 => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x0F, 0x59, 0xC1 }), // mulsd xmm0, xmm1
                    .div_f64 => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x0F, 0x5E, 0xC1 }), // divsd xmm0, xmm1
                    else => unreachable,
                }
                // movq rax, xmm0 (66 48 0F 7E C0)
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 });
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .i64_to_f64 => {
                try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.a));
                // cvtsi2sd xmm0, rax (F2 48 0F 2A C0); movq rax, xmm0 (66 48 0F 7E C0)
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x48, 0x0F, 0x2A, 0xC0, 0x66, 0x48, 0x0F, 0x7E, 0xC0 });
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .f64_to_i64 => {
                try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.a));
                // movq xmm0, rax (66 48 0F 6E C0); cvttsd2si rax, xmm0 (F2 48 0F 2C C0)
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0, 0xF2, 0x48, 0x0F, 0x2C, 0xC0 });
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .alloc_aot_obj, .alloc_stack_obj => {
                const slots: i64 = if (inst.imm_i64 > 0) inst.imm_i64 else 4;
                try self.asm_buf.movRegImm64(self.argReg(0), slots);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = self.asm_buf.code.items.len,
                    .symbol = try self.allocator.dupe(u8, "__home_rt_obj_alloc_simple"),
                });
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .load_field => {
                try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.a));
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                try self.asm_buf.movRegMem(.rax, .rax, off);
                try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
            },
            .store_field => {
                try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.a));
                try self.asm_buf.movRegMem(.r10, .rbp, slotOff(inst.b));
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                try self.asm_buf.movMemReg(.rax, off, .r10);
            },
            .print_i64, .print_f64, .print_val => {
                if (inst.op == .print_f64) {
                    try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.a));
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0 }); // movq xmm0, rax
                } else {
                    try self.asm_buf.movRegMem(self.argReg(0), .rbp, slotOff(inst.a));
                }
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                const next_ip = self.asm_buf.code.items.len;
                const sym = switch (inst.op) {
                    .print_i64 => "__home_rt_console_log_i64",
                    .print_f64 => "__home_rt_console_log_f64",
                    else => "__home_rt_console_log_val",
                };
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = next_ip,
                    .symbol = try self.allocator.dupe(u8, sym),
                });
            },
            .call_static => {
                const args = f.argSlice(inst);
                const max_regs: usize = if (self.abi == .win64) 4 else 6;
                for (args, 0..) |av, ai| {
                    if (ai < max_regs) try self.asm_buf.movRegMem(self.argReg(ai), .rbp, slotOff(av));
                }
                // Emit `call rel32` (0xE8 + 4-byte placeholder)
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                const next_ip = self.asm_buf.code.items.len;
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = next_ip,
                    .symbol = try self.allocator.dupe(u8, inst.symbol orelse "__home_rt_noop"),
                });
                try self.stackmaps.append(self.allocator, .{
                    .return_pc = @intCast(next_ip),
                    .frame_size = frame_bytes,
                    .reg_bitmap = 0,
                    .stack_slot_bitmap = gc_slot_bitmap,
                });
                if (inst.ty != .void_t) {
                    try self.asm_buf.movMemReg(.rbp, dst_off, .rax);
                }
            },
            .ret => {
                if (inst.a != ir.NONE_VAL) {
                    try self.asm_buf.movRegMem(.rax, .rbp, slotOff(inst.a));
                } else {
                    try self.asm_buf.movRegImm64(.rax, 0);
                }
                try self.asm_buf.movRegReg(.rsp, .rbp);
                try self.asm_buf.popReg(.rbp);
                try self.asm_buf.ret();
            },
            else => {},
        }
    }
};

test "X64SsaBackend lowers SSA IR to Linux ELF64, macOS Mach-O, and Win64 COFF objects (#1088)" {
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "addMul", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const bb0 = try f.addBlock();
    const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const p1 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const prod = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = p0, .b = p1 });
    const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = prod, .b = p0 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    for ([_]struct { abi: X64Abi, fmt: X64ObjFormat, path: []const u8 }{
        .{ .abi = .sysv, .fmt = .elf, .path = "/tmp/home_aot_x64_linux.o" },
        .{ .abi = .sysv, .fmt = .macho, .path = "/tmp/home_aot_x64_macos.o" },
        .{ .abi = .win64, .fmt = .coff, .path = "/tmp/home_aot_x64_win.obj" },
    }) |case| {
        defer Io.Dir.cwd().deleteFile(io, case.path) catch {};
        var be = X64SsaBackend.init(testing.allocator, case.abi, case.fmt);
        defer be.deinit();
        var res = try be.emitModuleObject(io, &mod, case.path, "addmul.ts");
        defer res.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), res.func_count);
        try testing.expect(res.code_bytes > 0);
    }
}
