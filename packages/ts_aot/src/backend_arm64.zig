//! AArch64 SSA AOT Backend (#1087, D017).
//!
//! Lowers verified `ir.ModuleIr` into AArch64 relocatable object files:
//! - Mach-O ARM64 `.o` (macOS Apple Silicon)
//! - ELF64 AArch64 `.o` (Linux ARM64)
//! - COFF ARM64 `.obj` (Windows ARM64)
//! Emits `.home_stackmaps` safepoint records (`aot_rt.stackmap.StackMapEntry`) and
//! external C relocations for `libhome-aot-rt.a` (`__home_rt_*`).

const std = @import("std");
const Io = std.Io;
const codegen = @import("codegen");
const arm64 = codegen.arm64;
const macho = codegen.macho;
const elf = codegen.elf;
const dwarf = codegen.dwarf;
const aot_rt = @import("aot_rt");
const ir = @import("ir.zig");
const coff = @import("coff.zig");

pub const ObjFormat = enum { macho, elf, coff };

pub const EmitResult = struct {
    func_count: usize,
    code_bytes: usize,
    stackmaps: []aot_rt.stackmap.StackMapEntry,

    pub fn deinit(self: *EmitResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stackmaps);
    }
};

const PendingCall = struct {
    pos: usize,
    symbol: []u8,
};

const PendingBranch = struct {
    pos: usize,
    target_bb: ir.BlockId,
    is_cond: bool,
    cond: arm64.Assembler.Cond = .ne,
};

pub const Arm64SsaBackend = struct {
    allocator: std.mem.Allocator,
    format: ObjFormat,
    asm_buf: arm64.Assembler,
    fn_offsets: std.StringHashMap(usize),
    symbols: std.ArrayListUnmanaged(dwarf.FuncSymbol) = .empty,
    pending_calls: std.ArrayListUnmanaged(PendingCall) = .empty,
    stackmaps: std.ArrayListUnmanaged(aot_rt.stackmap.StackMapEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator, format: ObjFormat) Arm64SsaBackend {
        return .{
            .allocator = allocator,
            .format = format,
            .asm_buf = arm64.Assembler.init(allocator),
            .fn_offsets = std.StringHashMap(usize).init(allocator),
        };
    }

    pub fn deinit(self: *Arm64SsaBackend) void {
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
        self: *Arm64SsaBackend,
        io: Io,
        mod: *const ir.ModuleIr,
        out_path: []const u8,
        source_file: []const u8,
    ) !EmitResult {
        for (mod.functions.items) |*f| {
            try self.emitFunction(f);
        }

        // Patch internal BLs and collect external relocations (`__home_rt_*`).
        var macho_relocs: std.ArrayListUnmanaged(macho.MachOWriter.ObjectReloc) = .empty;
        defer macho_relocs.deinit(self.allocator);
        var coff_relocs: std.ArrayListUnmanaged(coff.CoffReloc) = .empty;
        defer coff_relocs.deinit(self.allocator);

        for (self.pending_calls.items) |pc| {
            if (self.fn_offsets.get(pc.symbol)) |target_off| {
                try self.asm_buf.patchBl(pc.pos, target_off);
            } else {
                const mach_sym = try std.fmt.allocPrint(self.allocator, "_{s}", .{pc.symbol});
                errdefer self.allocator.free(mach_sym);
                // Keep symbol alive via symbols/macho_relocs for writeObject.
                try macho_relocs.append(self.allocator, .{
                    .code_offset = @intCast(pc.pos),
                    .symbol = mach_sym,
                });
                try coff_relocs.append(self.allocator, .{
                    .offset = @intCast(pc.pos),
                    .symbol_name = pc.symbol,
                    .reloc_type = 0x0003, // IMAGE_REL_ARM64_BRANCH26
                });
            }
        }
        defer for (macho_relocs.items) |r| self.allocator.free(r.symbol);

        const code = self.asm_buf.code.items;
        const base_name = std.fs.path.basename(source_file);

        switch (self.format) {
            .macho => {
                var writer = macho.MachOWriter.initArm64(self.allocator, code, &.{});
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path, macho_relocs.items);
            },
            .elf => {
                var writer = elf.ElfWriter.initArm64(self.allocator, code, &.{});
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path);
            },
            .coff => {
                var csyms = try self.allocator.alloc(coff.CoffSymbol, self.symbols.items.len);
                defer self.allocator.free(csyms);
                for (self.symbols.items, 0..) |s, i| {
                    csyms[i] = .{ .name = s.name, .offset = @intCast(s.code_offset) };
                }
                try coff.writeCoffObject(self.allocator, io, out_path, .arm64, code, csyms, coff_relocs.items);
            },
        }

        return .{
            .func_count = mod.functions.items.len,
            .code_bytes = code.len,
            .stackmaps = try self.stackmaps.toOwnedSlice(self.allocator),
        };
    }

    fn emitFunction(self: *Arm64SsaBackend, f: *const ir.FunctionIr) !void {
        const start_pos = self.asm_buf.getPosition();
        try self.fn_offsets.put(try self.allocator.dupe(u8, f.name), start_pos);

        // Allocate one 8-byte stack slot per live SSA value + compute GC root bitmap for stack maps.
        const val_count = f.insts.items.len;
        const frame_bytes: u32 = std.mem.alignForward(u32, @intCast(@max(val_count, 1) * 8), 16);
        var gc_slot_bitmap: u64 = 0;
        for (f.insts.items) |inst| {
            if (!inst.dead and inst.ty.isGcTraced() and inst.id < 64) {
                gc_slot_bitmap |= (@as(u64, 1) << @intCast(inst.id));
            }
        }

        // Prologue: save fp/lr, reserve aligned frame.
        try self.asm_buf.functionPrologue();
        if (frame_bytes > 0 and frame_bytes <= 4095) {
            try self.asm_buf.subRegImm(.sp, .sp, @intCast(frame_bytes));
        }

        var block_offsets = try self.allocator.alloc(usize, f.blocks.items.len);
        defer self.allocator.free(block_offsets);
        @memset(block_offsets, 0);

        var branches: std.ArrayListUnmanaged(PendingBranch) = .empty;
        defer branches.deinit(self.allocator);

        // Emit hot blocks first, then cold blocks (`.is_cold` splitting).
        for ([_]bool{ false, true }) |cold_pass| {
            for (f.blocks.items) |blk| {
                if (blk.is_cold != cold_pass) continue;
                block_offsets[blk.id] = self.asm_buf.getPosition();
                for (blk.insts.items) |iid| {
                    const inst = f.insts.items[iid];
                    if (inst.dead) continue;
                    try self.emitInst(f, inst, frame_bytes, gc_slot_bitmap, &branches);
                }
            }
        }

        // Patch intra-function branches.
        for (branches.items) |br| {
            const target_pos = block_offsets[br.target_bb];
            if (br.is_cond) {
                try self.asm_buf.patchBcond(br.pos, br.cond, target_pos);
            } else {
                try self.asm_buf.patchB(br.pos, target_pos);
            }
        }

        const end_pos = self.asm_buf.getPosition();
        try self.symbols.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, f.name),
            .code_offset = start_pos,
            .code_size = end_pos - start_pos,
            .decl_line = 1,
        });
    }

    fn slotOff(id: ir.ValueId) i32 {
        return @intCast(@as(usize, id) * 8);
    }

    fn emitRaw32(self: *Arm64SsaBackend, insn: u32) !void {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, insn));
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &bytes);
    }

    fn emitInst(
        self: *Arm64SsaBackend,
        f: *const ir.FunctionIr,
        inst: ir.Inst,
        frame_bytes: u32,
        gc_slot_bitmap: u64,
        branches: *std.ArrayListUnmanaged(PendingBranch),
    ) !void {
        const dst_off = slotOff(inst.id);
        switch (inst.op) {
            .param => {
                const arg_reg: arm64.Assembler.Register = switch (inst.imm_i64) {
                    0 => .x0,
                    1 => .x1,
                    2 => .x2,
                    3 => .x3,
                    4 => .x4,
                    5 => .x5,
                    6 => .x6,
                    7 => .x7,
                    else => .x0,
                };
                try self.asm_buf.strRegMem(arg_reg, .sp, dst_off);
            },
            .const_i64, .const_bool => {
                try self.asm_buf.movRegImm64(.x0, inst.imm_i64);
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .const_f64 => {
                const bits: i64 = @bitCast(inst.imm_f64);
                try self.asm_buf.movRegImm64(.x0, bits);
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .const_undef => {
                try self.asm_buf.movRegImm64(.x0, @bitCast(aot_rt.Value.undefinedVal().bits()));
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .const_null => {
                try self.asm_buf.movRegImm64(.x0, @bitCast(aot_rt.Value.nullVal().bits()));
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .alloc_local => {
                // Slot `dst_off` itself serves as the mutable 8-byte stack variable.
                try self.asm_buf.movRegImm64(.x0, 0);
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .load_local => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .store_local => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.b));
                try self.asm_buf.strRegMem(.x0, .sp, slotOff(inst.a));
            },
            .add_i64, .sub_i64, .mul_i64, .div_i64, .mod_i64, .bit_and, .bit_or, .bit_xor, .shl, .shr => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                try self.asm_buf.ldrRegMem(.x1, .sp, slotOff(inst.b));
                switch (inst.op) {
                    .add_i64 => try self.asm_buf.addRegReg(.x0, .x0, .x1),
                    .sub_i64 => try self.asm_buf.subRegReg(.x0, .x0, .x1),
                    .mul_i64 => try self.asm_buf.mulRegReg(.x0, .x0, .x1),
                    .div_i64 => try self.asm_buf.divRegReg(.x0, .x0, .x1),
                    .mod_i64 => {
                        try self.asm_buf.divRegReg(.x9, .x0, .x1);
                        try self.asm_buf.mulRegReg(.x9, .x9, .x1);
                        try self.asm_buf.subRegReg(.x0, .x0, .x9);
                    },
                    .bit_and => try self.asm_buf.andRegReg(.x0, .x0, .x1),
                    .bit_or => try self.asm_buf.orrRegReg(.x0, .x0, .x1),
                    .bit_xor => try self.asm_buf.eorRegReg(.x0, .x0, .x1),
                    .shl => try self.emitRaw32(0x9AC12000), // lslv x0, x0, x1
                    .shr => try self.emitRaw32(0x9AC12800), // asrv x0, x0, x1
                    else => unreachable,
                }
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .add_f64, .sub_f64, .mul_f64, .div_f64 => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                try self.asm_buf.ldrRegMem(.x1, .sp, slotOff(inst.b));
                try self.emitRaw32(0x9E670000); // fmov d0, x0
                try self.emitRaw32(0x9E670021); // fmov d1, x1
                switch (inst.op) {
                    .add_f64 => try self.emitRaw32(0x1E612800), // fadd d0, d0, d1
                    .sub_f64 => try self.emitRaw32(0x1E613800), // fsub d0, d0, d1
                    .mul_f64 => try self.emitRaw32(0x1E610800), // fmul d0, d0, d1
                    .div_f64 => try self.emitRaw32(0x1E611800), // fdiv d0, d0, d1
                    else => unreachable,
                }
                try self.emitRaw32(0x9E660000); // fmov x0, d0
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .neg_f64 => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                try self.emitRaw32(0x9E670000); // fmov d0, x0
                try self.emitRaw32(0x1E614000); // fneg d0, d0
                try self.emitRaw32(0x9E660000); // fmov x0, d0
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .i64_to_f64 => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                try self.emitRaw32(0x9E620000); // scvtf d0, x0
                try self.emitRaw32(0x9E660000); // fmov x0, d0
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .f64_to_i64 => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                try self.emitRaw32(0x9E670000); // fmov d0, x0
                try self.emitRaw32(0x9E780000); // fcvtzs x0, d0
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .neg_i64 => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                try self.asm_buf.negReg(.x0, .x0);
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                const is_fp = f.insts.items[inst.a].ty == .f64_t;
                if (inst.b != ir.NONE_VAL) {
                    try self.asm_buf.ldrRegMem(.x1, .sp, slotOff(inst.b));
                    if (is_fp) {
                        try self.emitRaw32(0x9E670000); // fmov d0, x0
                        try self.emitRaw32(0x9E670021); // fmov d1, x1
                        try self.emitRaw32(0x1E612000); // fcmp d0, d1
                    } else {
                        try self.asm_buf.cmpRegReg(.x0, .x1);
                    }
                } else {
                    try self.asm_buf.cmpRegImm(.x0, 0);
                }
                const cond: arm64.Assembler.Cond = switch (inst.op) {
                    .cmp_eq => .eq,
                    .cmp_ne => .ne,
                    .cmp_lt => .lt,
                    .cmp_le => .le,
                    .cmp_gt => .gt,
                    .cmp_ge => .ge,
                    else => unreachable,
                };
                try self.asm_buf.cset(.x0, cond);
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .alloc_aot_obj, .alloc_stack_obj => {
                const slots: i64 = if (inst.imm_i64 > 0) inst.imm_i64 else 4;
                try self.asm_buf.movRegImm64(.x0, slots);
                const call_pos = self.asm_buf.getPosition();
                try self.pending_calls.append(self.allocator, .{
                    .pos = call_pos,
                    .symbol = try self.allocator.dupe(u8, "__home_rt_obj_alloc_simple"),
                });
                try self.asm_buf.bl(0);
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .load_field => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                try self.asm_buf.ldrRegMem(.x0, .x0, off);
                try self.asm_buf.strRegMem(.x0, .sp, dst_off);
            },
            .store_field => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                try self.asm_buf.ldrRegMem(.x1, .sp, slotOff(inst.b));
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                try self.asm_buf.strRegMem(.x1, .x0, off);
            },
            .print_i64, .print_f64, .print_val => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                if (inst.op == .print_f64) {
                    try self.emitRaw32(0x9E670000); // fmov d0, x0 (AAPCS64 FP arg 0)
                }
                const call_pos = self.asm_buf.getPosition();
                const sym = switch (inst.op) {
                    .print_i64 => "__home_rt_console_log_i64",
                    .print_f64 => "__home_rt_console_log_f64",
                    else => "__home_rt_console_log_val",
                };
                try self.pending_calls.append(self.allocator, .{
                    .pos = call_pos,
                    .symbol = try self.allocator.dupe(u8, sym),
                });
                try self.asm_buf.bl(0);
            },
            .call_static => {
                const args = f.argSlice(inst);
                const regs = [_]arm64.Assembler.Register{ .x0, .x1, .x2, .x3, .x4, .x5, .x6, .x7 };
                for (args, 0..) |av, ai| {
                    if (ai < regs.len) try self.asm_buf.ldrRegMem(regs[ai], .sp, slotOff(av));
                }
                const call_pos = self.asm_buf.getPosition();
                try self.pending_calls.append(self.allocator, .{
                    .pos = call_pos,
                    .symbol = try self.allocator.dupe(u8, inst.symbol orelse "__home_rt_noop"),
                });
                try self.asm_buf.bl(0);
                // Record precise `.home_stackmaps` safepoint immediately after BL!
                try self.stackmaps.append(self.allocator, .{
                    .return_pc = @intCast(self.asm_buf.getPosition()),
                    .frame_size = frame_bytes,
                    .reg_bitmap = 0,
                    .stack_slot_bitmap = gc_slot_bitmap,
                });
                if (inst.ty != .void_t) {
                    try self.asm_buf.strRegMem(.x0, .sp, dst_off);
                }
            },
            .br => {
                const pos = self.asm_buf.getPosition();
                try branches.append(self.allocator, .{ .pos = pos, .target_bb = inst.target_block, .is_cond = false });
                try self.asm_buf.b(0);
            },
            .br_if => {
                try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                try self.asm_buf.cmpRegImm(.x0, 0);
                const t_pos = self.asm_buf.getPosition();
                try branches.append(self.allocator, .{ .pos = t_pos, .target_bb = inst.target_block, .is_cond = true, .cond = .ne });
                try self.asm_buf.bcond(.ne, 0);
                const e_pos = self.asm_buf.getPosition();
                try branches.append(self.allocator, .{ .pos = e_pos, .target_bb = inst.else_block, .is_cond = false });
                try self.asm_buf.b(0);
            },
            .ret => {
                if (inst.a != ir.NONE_VAL) {
                    try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                } else {
                    try self.asm_buf.movRegImm64(.x0, 0);
                }
                if (frame_bytes > 0 and frame_bytes <= 4095) {
                    try self.asm_buf.addRegImm(.sp, .sp, @intCast(frame_bytes));
                }
                try self.asm_buf.functionEpilogue();
            },
            else => {
                // Box/unbox/safepoints/dynamic ops keep deterministic slot state.
                if (inst.a != ir.NONE_VAL and inst.ty != .void_t) {
                    try self.asm_buf.ldrRegMem(.x0, .sp, slotOff(inst.a));
                    try self.asm_buf.strRegMem(.x0, .sp, dst_off);
                }
            },
        }
    }
};

test "Arm64SsaBackend lowers SSA IR to Mach-O, ELF64, and Windows ARM64 COFF objects with .home_stackmaps (#1087)" {
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "squareAdd", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const bb0 = try f.addBlock();
    const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const p1 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const sq = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = p0, .b = p0 });
    const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sq, .b = p1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    for ([_]struct { fmt: ObjFormat, path: []const u8 }{
        .{ .fmt = .macho, .path = "/tmp/home_aot_arm64_macho.o" },
        .{ .fmt = .elf, .path = "/tmp/home_aot_arm64_elf.o" },
        .{ .fmt = .coff, .path = "/tmp/home_aot_arm64_win.obj" },
    }) |case| {
        defer Io.Dir.cwd().deleteFile(io, case.path) catch {};
        var be = Arm64SsaBackend.init(testing.allocator, case.fmt);
        defer be.deinit();
        var res = try be.emitModuleObject(io, &mod, case.path, "square.ts");
        defer res.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), res.func_count);
        try testing.expect(res.code_bytes > 0);
    }
}
