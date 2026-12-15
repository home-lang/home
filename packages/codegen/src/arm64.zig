const std = @import("std");

/// ARM64 (AArch64) assembler for native code generation
pub const Assembler = struct {
    code: std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Assembler {
        return .{
            .code = std.ArrayList(u8).empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Assembler) void {
        self.code.deinit(self.allocator);
    }

    pub fn getCode(self: *const Assembler) []const u8 {
        return self.code.items;
    }

    pub fn getPosition(self: *const Assembler) usize {
        return self.code.items.len;
    }

    // ARM64 Registers
    pub const Register = enum(u5) {
        x0 = 0,
        x1 = 1,
        x2 = 2,
        x3 = 3,
        x4 = 4,
        x5 = 5,
        x6 = 6,
        x7 = 7,
        x8 = 8,
        x9 = 9,
        x10 = 10,
        x11 = 11,
        x12 = 12,
        x13 = 13,
        x14 = 14,
        x15 = 15,
        x16 = 16,
        x17 = 17,
        x18 = 18,
        x19 = 19,
        x20 = 20,
        x21 = 21,
        x22 = 22,
        x23 = 23,
        x24 = 24,
        x25 = 25,
        x26 = 26,
        x27 = 27,
        x28 = 28,
        x29 = 29, // Frame pointer
        x30 = 30, // Link register
        sp = 31,  // Stack pointer
    };

    /// MOV (immediate) - Move immediate to register
    /// mov xd, #imm
    pub fn movRegImm64(self: *Assembler, dest: Register, imm: i64) !void {
        const imm_u64: u64 = @bitCast(imm);
        const rd = @intFromEnum(dest);

        // Negative immediates with high 1-bits: use MOVN (64-bit: 0x92800000) so
        // values like -1..-65536 emit 1 instruction instead of 4 (MOVZ + 3x MOVK).
        if (imm < 0) {
            const inv = ~imm_u64;
            if (inv <= 0xFFFF) {
                const movn = 0x92800000 | (@as(u32, @intCast(inv)) << 5) | rd;
                try self.emitU32(movn);
                return;
            }
            // Emit MOVN for low chunk and MOVK only for chunks != 0xFFFF.
            const movn = 0x92800000 | (@as(u32, @intCast(inv & 0xFFFF)) << 5) | rd;
            try self.emitU32(movn);
            const h1: u16 = @truncate(imm_u64 >> 16);
            if (h1 != 0xFFFF) try self.emitU32(0xF2A00000 | (@as(u32, h1) << 5) | rd);
            const h2: u16 = @truncate(imm_u64 >> 32);
            if (h2 != 0xFFFF) try self.emitU32(0xF2C00000 | (@as(u32, h2) << 5) | rd);
            const h3: u16 = @truncate(imm_u64 >> 48);
            if (h3 != 0xFFFF) try self.emitU32(0xF2E00000 | (@as(u32, h3) << 5) | rd);
            return;
        }

        // MOVZ - Move with zero (lower 16 bits)
        const movz = 0xD2800000 | (@as(u32, @intCast(imm_u64 & 0xFFFF)) << 5) | rd;
        try self.emitU32(movz);

        // MOVK only for non-zero 16-bit chunks
        const h1: u16 = @truncate(imm_u64 >> 16);
        if (h1 != 0) try self.emitU32(0xF2A00000 | (@as(u32, h1) << 5) | rd);
        const h2: u16 = @truncate(imm_u64 >> 32);
        if (h2 != 0) try self.emitU32(0xF2C00000 | (@as(u32, h2) << 5) | rd);
        const h3: u16 = @truncate(imm_u64 >> 48);
        if (h3 != 0) try self.emitU32(0xF2E00000 | (@as(u32, h3) << 5) | rd);
    }

    /// MOV (register) - Move register to register
    /// mov xd, xn
    pub fn movRegReg(self: *Assembler, dest: Register, src: Register) !void {
        // ORR xd, xzr, xn (equivalent to MOV)
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src);
        const instr = 0xAA0003E0 | (@as(u32, rn) << 16) | rd;
        try self.emitU32(instr);
    }

    /// ADD (register) - Add registers
    /// add xd, xn, xm
    pub fn addRegReg(self: *Assembler, dest: Register, src1: Register, src2: Register) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src1);
        const rm = @intFromEnum(src2);
        const instr = 0x8B000000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// SUB (register) - Subtract registers
    /// sub xd, xn, xm
    pub fn subRegReg(self: *Assembler, dest: Register, src1: Register, src2: Register) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src1);
        const rm = @intFromEnum(src2);
        const instr = 0xCB000000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// MUL - Multiply registers
    /// mul xd, xn, xm
    pub fn mulRegReg(self: *Assembler, dest: Register, src1: Register, src2: Register) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src1);
        const rm = @intFromEnum(src2);
        const instr = 0x9B007C00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// SDIV - Signed divide
    /// sdiv xd, xn, xm
    pub fn divRegReg(self: *Assembler, dest: Register, src1: Register, src2: Register) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src1);
        const rm = @intFromEnum(src2);
        const instr = 0x9AC00C00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// CMP (compare) - Compare registers
    /// cmp xn, xm
    pub fn cmpRegReg(self: *Assembler, src1: Register, src2: Register) !void {
        const rn = @intFromEnum(src1);
        const rm = @intFromEnum(src2);
        // SUBS xzr, xn, xm (equivalent to CMP)
        const instr = 0xEB00001F | (@as(u32, rm) << 16) | (@as(u32, rn) << 5);
        try self.emitU32(instr);
    }

    /// B.cond - Conditional branch
    /// b.eq label
    pub fn beq(self: *Assembler, offset: i32) !void {
        const imm19 = @as(u32, @bitCast(offset >> 2)) & 0x7FFFF;
        const instr = 0x54000000 | (imm19 << 5) | 0x0; // EQ condition
        try self.emitU32(instr);
    }

    /// B - Unconditional branch
    /// b label
    pub fn b(self: *Assembler, offset: i32) !void {
        const imm26 = @as(u32, @bitCast(offset >> 2)) & 0x3FFFFFF;
        const instr = 0x14000000 | imm26;
        try self.emitU32(instr);
    }

    /// BL - Branch with link (call)
    /// bl label
    pub fn bl(self: *Assembler, offset: i32) !void {
        const imm26 = @as(u32, @bitCast(offset >> 2)) & 0x3FFFFFF;
        const instr = 0x94000000 | imm26;
        try self.emitU32(instr);
    }

    /// RET - Return from subroutine
    /// ret
    pub fn ret(self: *Assembler) !void {
        // RET x30 (link register)
        const instr = 0xD65F03C0;
        try self.emitU32(instr);
    }

    /// LDR (immediate) - Load register from memory
    /// ldr xd, [xn, #imm]
    /// Unsigned-offset encoding requires non-negative, 8-byte aligned offsets in [0, 32760].
    /// For negative offsets use LDUR (not implemented here).
    pub fn ldrRegMem(self: *Assembler, dest: Register, base: Register, offset: i32) !void {
        if (offset < 0 or @rem(offset, 8) != 0 or offset > 32760) return error.InvalidOffset;
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(base);
        const imm12 = (@as(u32, @intCast(offset)) >> 3) & 0xFFF; // Scaled by 8
        const instr = 0xF9400000 | (imm12 << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// STR (immediate) - Store register to memory
    /// str xd, [xn, #imm]
    /// Unsigned-offset encoding requires non-negative, 8-byte aligned offsets in [0, 32760].
    pub fn strRegMem(self: *Assembler, src: Register, base: Register, offset: i32) !void {
        if (offset < 0 or @rem(offset, 8) != 0 or offset > 32760) return error.InvalidOffset;
        const rt = @intFromEnum(src);
        const rn = @intFromEnum(base);
        const imm12 = (@as(u32, @intCast(offset)) >> 3) & 0xFFF; // Scaled by 8
        const instr = 0xF9000000 | (imm12 << 10) | (@as(u32, rn) << 5) | rt;
        try self.emitU32(instr);
    }

    /// STRB (immediate) - Store low byte of register to [base + offset]
    pub fn strbRegMem(self: *Assembler, src: Register, base: Register, offset: u12) !void {
        const rt = @intFromEnum(src);
        const rn = @intFromEnum(base);
        const instr = 0x39000000 | (@as(u32, offset) << 10) | (@as(u32, rn) << 5) | rt;
        try self.emitU32(instr);
    }

    /// STP - Store pair of registers
    /// stp x1, x2, [sp, #-16]!
    pub fn stpPreIndex(self: *Assembler, rt1: Register, rt2: Register, base: Register, offset: i32) !void {
        const r1 = @intFromEnum(rt1);
        const r2 = @intFromEnum(rt2);
        const rn = @intFromEnum(base);
        const imm7 = @as(u32, @bitCast(offset >> 3)) & 0x7F;
        const instr = 0xA9800000 | (imm7 << 15) | (@as(u32, r2) << 10) | (@as(u32, rn) << 5) | r1;
        try self.emitU32(instr);
    }

    /// LDP - Load pair of registers
    /// ldp x1, x2, [sp], #16
    pub fn ldpPostIndex(self: *Assembler, rt1: Register, rt2: Register, base: Register, offset: i32) !void {
        const r1 = @intFromEnum(rt1);
        const r2 = @intFromEnum(rt2);
        const rn = @intFromEnum(base);
        const imm7 = @as(u32, @bitCast(offset >> 3)) & 0x7F;
        const instr = 0xA8C00000 | (imm7 << 15) | (@as(u32, r2) << 10) | (@as(u32, rn) << 5) | r1;
        try self.emitU32(instr);
    }

    /// NOP - No operation
    pub fn nop(self: *Assembler) !void {
        const instr = 0xD503201F;
        try self.emitU32(instr);
    }

    // ─── Additional encoders (issue #5) ──────────────────────────────────────
    // Extend the original 15-instruction surface with arithmetic immediates,
    // logical ops, shifts, the full B.cond family, supervisor calls, and
    // single-register push/pop + prologue/epilogue helpers. The IR-walking
    // codegen is still hard-coded to x64 — wiring this assembler into a
    // target-abstract NativeCodegen is a separate, much larger refactor.

    /// AArch64 condition codes for B.cond (and CSEL family).
    pub const Cond = enum(u4) {
        eq = 0x0,
        ne = 0x1,
        hs = 0x2, // unsigned >=  (also CS)
        lo = 0x3, // unsigned <   (also CC)
        mi = 0x4,
        pl = 0x5,
        vs = 0x6,
        vc = 0x7,
        hi = 0x8, // unsigned >
        ls = 0x9, // unsigned <=
        ge = 0xA, // signed >=
        lt = 0xB, // signed <
        gt = 0xC, // signed >
        le = 0xD, // signed <=
        al = 0xE,
    };

    /// B.cond - Conditional branch with arbitrary condition code.
    /// `offset` is byte-relative to this instruction; must be a multiple of 4
    /// and within ±1 MiB (signed 21-bit byte range).
    pub fn bcond(self: *Assembler, cond: Cond, offset: i32) !void {
        const imm19 = @as(u32, @bitCast(offset >> 2)) & 0x7FFFF;
        const instr = 0x54000000 | (imm19 << 5) | @as(u32, @intFromEnum(cond));
        try self.emitU32(instr);
    }

    pub fn bne(self: *Assembler, offset: i32) !void {
        return self.bcond(.ne, offset);
    }
    pub fn blt(self: *Assembler, offset: i32) !void {
        return self.bcond(.lt, offset);
    }
    pub fn bgt(self: *Assembler, offset: i32) !void {
        return self.bcond(.gt, offset);
    }
    pub fn ble(self: *Assembler, offset: i32) !void {
        return self.bcond(.le, offset);
    }
    pub fn bge(self: *Assembler, offset: i32) !void {
        return self.bcond(.ge, offset);
    }

    /// ADD (immediate) - add xd, xn, #imm12 (LSL #0).
    /// `imm` must fit in 12 bits unsigned (0..4095).
    pub fn addRegImm(self: *Assembler, dest: Register, src: Register, imm: u12) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src);
        const instr = 0x91000000 | (@as(u32, imm) << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// SUB (immediate) - sub xd, xn, #imm12 (LSL #0).
    pub fn subRegImm(self: *Assembler, dest: Register, src: Register, imm: u12) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src);
        const instr = 0xD1000000 | (@as(u32, imm) << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// CMP (immediate) - cmp xn, #imm12  (alias of SUBS XZR, Xn, #imm12).
    pub fn cmpRegImm(self: *Assembler, src: Register, imm: u12) !void {
        const rn = @intFromEnum(src);
        const instr = 0xF100001F | (@as(u32, imm) << 10) | (@as(u32, rn) << 5);
        try self.emitU32(instr);
    }

    /// NEG xd, xn  (alias of SUB Xd, XZR, Xn).
    pub fn negReg(self: *Assembler, dest: Register, src: Register) !void {
        const rd = @intFromEnum(dest);
        const rm = @intFromEnum(src);
        const instr = 0xCB0003E0 | (@as(u32, rm) << 16) | rd;
        try self.emitU32(instr);
    }

    /// AND (shifted register) - and xd, xn, xm
    pub fn andRegReg(self: *Assembler, dest: Register, src1: Register, src2: Register) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src1);
        const rm = @intFromEnum(src2);
        const instr = 0x8A000000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// ORR (shifted register) - orr xd, xn, xm
    pub fn orrRegReg(self: *Assembler, dest: Register, src1: Register, src2: Register) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src1);
        const rm = @intFromEnum(src2);
        const instr = 0xAA000000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// EOR (shifted register) - eor xd, xn, xm  (the AArch64 XOR).
    pub fn eorRegReg(self: *Assembler, dest: Register, src1: Register, src2: Register) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src1);
        const rm = @intFromEnum(src2);
        const instr = 0xCA000000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// LSL (immediate) - lsl xd, xn, #shift (alias of UBFM, shift in 0..63).
    pub fn lslRegImm(self: *Assembler, dest: Register, src: Register, shift: u6) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src);
        const immr: u32 = (64 - @as(u32, shift)) & 0x3F;
        const imms: u32 = 63 - @as(u32, shift);
        const instr = 0xD3400000 | (immr << 16) | (imms << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// LSR (immediate) - lsr xd, xn, #shift (alias of UBFM).
    pub fn lsrRegImm(self: *Assembler, dest: Register, src: Register, shift: u6) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src);
        const immr: u32 = @as(u32, shift);
        const imms: u32 = 63;
        const instr = 0xD3400000 | (immr << 16) | (imms << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// ASR (immediate) - asr xd, xn, #shift (alias of SBFM).
    pub fn asrRegImm(self: *Assembler, dest: Register, src: Register, shift: u6) !void {
        const rd = @intFromEnum(dest);
        const rn = @intFromEnum(src);
        const immr: u32 = @as(u32, shift);
        const imms: u32 = 63;
        const instr = 0x93400000 | (immr << 16) | (imms << 10) | (@as(u32, rn) << 5) | rd;
        try self.emitU32(instr);
    }

    /// SVC #imm16 - Supervisor call (the AArch64 syscall instruction).
    pub fn svc(self: *Assembler, imm: u16) !void {
        const instr = 0xD4000001 | (@as(u32, imm) << 5);
        try self.emitU32(instr);
    }

    /// LDR Xd, [Xn, Xm, LSL #3] — load 64-bit from `Xn + Xm*8`.
    /// Xn may be SP. Useful for indexed access into arrays of i64.
    pub fn ldrRegRegLsl3(self: *Assembler, dest: Register, base: Register, index: Register) !void {
        const rt = @intFromEnum(dest);
        const rn = @intFromEnum(base);
        const rm = @intFromEnum(index);
        // size=11, opc=01 (load), Rm, option=011 (LSL), S=1 (scaled)
        const instr = 0xF8607800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt;
        try self.emitU32(instr);
    }

    /// STR Xs, [Xn, Xm, LSL #3] — store 64-bit at `Xn + Xm*8`.
    pub fn strRegRegLsl3(self: *Assembler, src: Register, base: Register, index: Register) !void {
        const rt = @intFromEnum(src);
        const rn = @intFromEnum(base);
        const rm = @intFromEnum(index);
        // size=11, opc=00 (store), Rm, option=011 (LSL), S=1 (scaled)
        const instr = 0xF8207800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt;
        try self.emitU32(instr);
    }

    /// ADR Xd, label - PC-relative byte address (signed 21-bit, ±1 MiB).
    /// `offset` is the byte offset from this instruction to the target.
    pub fn adr(self: *Assembler, dest: Register, offset: i32) !void {
        const imm_u: u32 = @as(u32, @bitCast(offset)) & 0x1FFFFF; // 21 bits
        const immlo: u32 = imm_u & 0x3;
        const immhi: u32 = (imm_u >> 2) & 0x7FFFF;
        const rd = @intFromEnum(dest);
        const instr = 0x10000000 | (immlo << 29) | (immhi << 5) | rd;
        try self.emitU32(instr);
    }

    /// Patch a previously-emitted ADR at `position` to point at byte
    /// offset `target` within the code buffer.
    pub fn patchAdr(self: *Assembler, position: usize, dest: Register, target: usize) !void {
        const offset: i32 = @as(i32, @intCast(target)) - @as(i32, @intCast(position));
        const imm_u: u32 = @as(u32, @bitCast(offset)) & 0x1FFFFF;
        const immlo: u32 = imm_u & 0x3;
        const immhi: u32 = (imm_u >> 2) & 0x7FFFF;
        const rd = @intFromEnum(dest);
        const instr = 0x10000000 | (immlo << 29) | (immhi << 5) | rd;
        const buf = std.mem.toBytes(instr);
        @memcpy(self.code.items[position .. position + 4], &buf);
    }

    /// ADRP Xd, #page_delta - PC-relative 4 KiB page address (signed 21-bit page delta, ±4 GiB).
    pub fn adrp(self: *Assembler, dest: Register, page_delta: i32) !void {
        const imm_u: u32 = @as(u32, @bitCast(page_delta)) & 0x1FFFFF;
        const immlo: u32 = imm_u & 0x3;
        const immhi: u32 = (imm_u >> 2) & 0x7FFFF;
        const rd = @intFromEnum(dest);
        const instr = 0x90000000 | (immlo << 29) | (immhi << 5) | rd;
        try self.emitU32(instr);
    }

    /// Patch a previously-emitted ADRP at `position` with a signed 4 KiB `page_delta`.
    pub fn patchAdrp(self: *Assembler, position: usize, dest: Register, page_delta: i32) !void {
        const imm_u: u32 = @as(u32, @bitCast(page_delta)) & 0x1FFFFF;
        const immlo: u32 = imm_u & 0x3;
        const immhi: u32 = (imm_u >> 2) & 0x7FFFF;
        const rd = @intFromEnum(dest);
        const instr = 0x90000000 | (immlo << 29) | (immhi << 5) | rd;
        const buf = std.mem.toBytes(instr);
        @memcpy(self.code.items[position .. position + 4], &buf);
    }

    /// BR Xn - Unconditional branch to register (used for PIE PLT/GOT stubs).
    pub fn br(self: *Assembler, target: Register) !void {
        const rn = @intFromEnum(target);
        const instr: u32 = 0xD61F0000 | (@as(u32, rn) << 5);
        try self.emitU32(instr);
    }

    /// BLR Xn - Indirect call to address in register.
    pub fn blr(self: *Assembler, target: Register) !void {
        const rn = @intFromEnum(target);
        const instr: u32 = 0xD63F0000 | (@as(u32, rn) << 5);
        try self.emitU32(instr);
    }

    /// CSET Xd, cond - Conditional set: writes 1 if `cond` is true after the
    /// most recent flag-setting instruction, else 0. Aliases CSINC with the
    /// low bit of the condition inverted (CSET Xd, eq → CSINC Xd, XZR, XZR, ne).
    pub fn cset(self: *Assembler, dest: Register, cond: Cond) !void {
        const rd = @intFromEnum(dest);
        const inverted_cond: u32 = @as(u32, @intFromEnum(cond)) ^ 1;
        const instr = 0x9A9F07E0 | (inverted_cond << 12) | rd;
        try self.emitU32(instr);
    }

    /// "Push" a single register: STR Xt, [SP, #-16]!
    /// Wastes 8 bytes per push but keeps SP 16-byte aligned per the AArch64 ABI.
    pub fn pushReg(self: *Assembler, src: Register) !void {
        const rt = @intFromEnum(src);
        // STR (immediate, pre-indexed), 64-bit, imm9 = -16 (0x1F0 in 9-bit two's complement).
        const imm9: u32 = 0x1F0;
        const rn_sp: u32 = 31;
        const instr = 0xF8000C00 | (imm9 << 12) | (rn_sp << 5) | rt;
        try self.emitU32(instr);
    }

    /// "Pop" a single register: LDR Xt, [SP], #16
    pub fn popReg(self: *Assembler, dest: Register) !void {
        const rt = @intFromEnum(dest);
        // LDR (immediate, post-indexed), 64-bit, imm9 = +16.
        const imm9: u32 = 16;
        const rn_sp: u32 = 31;
        const instr = 0xF8400400 | (imm9 << 12) | (rn_sp << 5) | rt;
        try self.emitU32(instr);
    }

    /// Standard AArch64 leaf-friendly prologue:
    ///     stp x29, x30, [sp, #-16]!
    ///     mov x29, sp        ; encoded as `add x29, sp, #0` because in
    ///                        ; ORR's encoding (which `movRegReg` uses)
    ///                        ; register 31 means XZR, not SP.
    pub fn functionPrologue(self: *Assembler) !void {
        try self.stpPreIndex(.x29, .x30, .sp, -16);
        try self.addRegImm(.x29, .sp, 0);
    }

    /// Standard epilogue paired with `functionPrologue`:
    ///     ldp x29, x30, [sp], #16
    ///     ret
    pub fn functionEpilogue(self: *Assembler) !void {
        try self.ldpPostIndex(.x29, .x30, .sp, 16);
        try self.ret();
    }

    /// Patch a previously-emitted B.cond at `position` to target `target`.
    pub fn patchBcond(self: *Assembler, position: usize, cond: Cond, target: usize) !void {
        const offset = @as(i32, @intCast(target)) - @as(i32, @intCast(position));
        const imm19 = @as(u32, @bitCast(offset >> 2)) & 0x7FFFF;
        const instr = 0x54000000 | (imm19 << 5) | @as(u32, @intFromEnum(cond));
        const buf = std.mem.toBytes(instr);
        @memcpy(self.code.items[position .. position + 4], &buf);
    }

    fn emitU32(self: *Assembler, value: u32) !void {
        const bytes = std.mem.toBytes(value);
        try self.code.appendSlice(self.allocator, &bytes);
    }

    pub fn patchBeq(self: *Assembler, position: usize, target: usize) !void {
        const offset = @as(i32, @intCast(target)) - @as(i32, @intCast(position));
        const imm19 = @as(u32, @bitCast(offset >> 2)) & 0x7FFFF;
        const instr = 0x54000000 | (imm19 << 5) | 0x0;

        const bytes = std.mem.toBytes(instr);
        @memcpy(self.code.items[position .. position + 4], &bytes);
    }

    pub fn patchB(self: *Assembler, position: usize, target: usize) !void {
        const offset = @as(i32, @intCast(target)) - @as(i32, @intCast(position));
        const imm26 = @as(u32, @bitCast(offset >> 2)) & 0x3FFFFFF;
        const instr = 0x14000000 | imm26;

        const bytes = std.mem.toBytes(instr);
        @memcpy(self.code.items[position .. position + 4], &bytes);
    }

    /// Patch a previously-emitted BL at `position` to call `target`.
    pub fn patchBl(self: *Assembler, position: usize, target: usize) !void {
        const offset = @as(i32, @intCast(target)) - @as(i32, @intCast(position));
        const imm26 = @as(u32, @bitCast(offset >> 2)) & 0x3FFFFFF;
        const instr = 0x94000000 | imm26;

        const bytes = std.mem.toBytes(instr);
        @memcpy(self.code.items[position .. position + 4], &bytes);
    }

    // =========================================================================
    // User-space atomic operations & memory ordering (ARMv8 LL/SC + barriers)
    // =========================================================================

    pub const AtomicOrder = enum {
        relaxed,
        acquire,
        release,
        acq_rel,
        seq_cst,

        pub fn parse(name: []const u8) ?AtomicOrder {
            if (std.mem.eql(u8, name, "relaxed") or std.mem.eql(u8, name, "monotonic")) return .relaxed;
            if (std.mem.eql(u8, name, "acquire")) return .acquire;
            if (std.mem.eql(u8, name, "release")) return .release;
            if (std.mem.eql(u8, name, "acq_rel")) return .acq_rel;
            if (std.mem.eql(u8, name, "seq_cst")) return .seq_cst;
            return null;
        }
    };

    pub const AtomicWidth = enum(u2) {
        w8 = 0b00,
        w32 = 0b10,
        w64 = 0b11,
    };

    pub const BarrierOption = enum(u4) {
        ishld = 0b1001,
        ishst = 0b1010,
        ish = 0b1011,
        sy = 0b1111,
    };

    /// DMB <option> — Data Memory Barrier.
    pub fn dmb(self: *Assembler, option: BarrierOption) !void {
        const instr: u32 = 0xD50330BF | (@as(u32, @intFromEnum(option)) << 8);
        try self.emitU32(instr);
    }

    /// DSB <option> — Data Synchronization Barrier.
    pub fn dsb(self: *Assembler, option: BarrierOption) !void {
        const instr: u32 = 0xD503309F | (@as(u32, @intFromEnum(option)) << 8);
        try self.emitU32(instr);
    }

    /// ISB — Instruction Synchronization Barrier.
    pub fn isb(self: *Assembler) !void {
        try self.emitU32(0xD5033FDF);
    }

    /// CLREX — Clear Exclusive Monitor.
    pub fn clrex(self: *Assembler) !void {
        try self.emitU32(0xD5033F5F);
    }

    /// CBNZ Wt, #offset — branch if 32-bit register is non-zero (used for STXR/STLXR status).
    pub fn cbnzW(self: *Assembler, reg: Register, offset: i32) !void {
        const imm19 = @as(u32, @bitCast(offset >> 2)) & 0x7FFFF;
        const instr: u32 = 0x35000000 | (imm19 << 5) | @intFromEnum(reg);
        try self.emitU32(instr);
    }

    /// LDAR / LDAR W / LDARB — Load-Acquire register from [addr].
    pub fn ldar(self: *Assembler, dst: Register, addr: Register, width: AtomicWidth) !void {
        const size: u32 = @intFromEnum(width);
        const instr: u32 = (size << 30) | 0x08DFFC00 | (@as(u32, @intFromEnum(addr)) << 5) | @intFromEnum(dst);
        try self.emitU32(instr);
    }

    /// STLR / STLR W / STLRB — Store-Release register to [addr].
    pub fn stlr(self: *Assembler, src: Register, addr: Register, width: AtomicWidth) !void {
        const size: u32 = @intFromEnum(width);
        const instr: u32 = (size << 30) | 0x089FFC00 | (@as(u32, @intFromEnum(addr)) << 5) | @intFromEnum(src);
        try self.emitU32(instr);
    }

    /// LDXR / LDAXR (and 32-bit / 8-bit variants) — Load-Exclusive from [addr].
    pub fn ldxr(self: *Assembler, dst: Register, addr: Register, width: AtomicWidth, acquire: bool) !void {
        const size: u32 = @intFromEnum(width);
        const acq_bit: u32 = if (acquire) 0x00008000 else 0;
        const instr: u32 = (size << 30) | 0x085F7C00 | acq_bit | (@as(u32, @intFromEnum(addr)) << 5) | @intFromEnum(dst);
        try self.emitU32(instr);
    }

    /// STXR / STLXR (and 32-bit / 8-bit variants) — Store-Exclusive src to [addr], status in Ws.
    pub fn stxr(self: *Assembler, status: Register, src: Register, addr: Register, width: AtomicWidth, release: bool) !void {
        const size: u32 = @intFromEnum(width);
        const rel_bit: u32 = if (release) 0x00008000 else 0;
        const instr: u32 = (size << 30) | 0x08007C00 | rel_bit |
            (@as(u32, @intFromEnum(status)) << 16) |
            (@as(u32, @intFromEnum(addr)) << 5) |
            @intFromEnum(src);
        try self.emitU32(instr);
    }

    /// Plain zero-offset load LDR/LDR W/LDRB dst, [addr] (for relaxed atomic load).
    fn ldrBaseZero(self: *Assembler, dst: Register, addr: Register, width: AtomicWidth) !void {
        const size: u32 = @intFromEnum(width);
        const instr: u32 = (size << 30) | 0x39400000 | (@as(u32, @intFromEnum(addr)) << 5) | @intFromEnum(dst);
        try self.emitU32(instr);
    }

    /// Plain zero-offset store STR/STR W/STRB src, [addr] (for relaxed atomic store).
    fn strBaseZero(self: *Assembler, src: Register, addr: Register, width: AtomicWidth) !void {
        const size: u32 = @intFromEnum(width);
        const instr: u32 = (size << 30) | 0x39000000 | (@as(u32, @intFromEnum(addr)) << 5) | @intFromEnum(src);
        try self.emitU32(instr);
    }

    /// Emit an atomic fence for `ordering`.
    pub fn atomicFence(self: *Assembler, ordering: AtomicOrder) !void {
        switch (ordering) {
            .relaxed => {},
            .acquire => try self.dmb(.ishld),
            .release => try self.dmb(.ishst),
            .acq_rel, .seq_cst => try self.dmb(.ish),
        }
    }

    /// Atomic load from `[addr]` into `dst` with `ordering`.
    pub fn atomicLoad(self: *Assembler, dst: Register, addr: Register, width: AtomicWidth, ordering: AtomicOrder) !void {
        switch (ordering) {
            .relaxed, .release => try self.ldrBaseZero(dst, addr, width),
            .acquire, .acq_rel, .seq_cst => try self.ldar(dst, addr, width),
        }
    }

    /// Atomic store of `src` to `[addr]` with `ordering`.
    pub fn atomicStore(self: *Assembler, src: Register, addr: Register, width: AtomicWidth, ordering: AtomicOrder) !void {
        switch (ordering) {
            .relaxed, .acquire => try self.strBaseZero(src, addr, width),
            .release, .acq_rel, .seq_cst => try self.stlr(src, addr, width),
        }
    }

    fn orderHasAcquire(ordering: AtomicOrder) bool {
        return ordering == .acquire or ordering == .acq_rel or ordering == .seq_cst;
    }

    fn orderHasRelease(ordering: AtomicOrder) bool {
        return ordering == .release or ordering == .acq_rel or ordering == .seq_cst;
    }

    /// Atomic swap: atomically writes `new_val` to `[addr]` and returns the previous
    /// value in `old_dst`. `status` is a scratch register distinct from `addr`, `new_val`, `old_dst`.
    pub fn atomicSwap(
        self: *Assembler,
        old_dst: Register,
        addr: Register,
        new_val: Register,
        status: Register,
        width: AtomicWidth,
        ordering: AtomicOrder,
    ) !void {
        const acq = orderHasAcquire(ordering);
        const rel = orderHasRelease(ordering);
        const loop_pos = self.getPosition();
        try self.ldxr(old_dst, addr, width, acq);
        try self.stxr(status, new_val, addr, width, rel);
        const back_off = @as(i32, @intCast(loop_pos)) - @as(i32, @intCast(self.getPosition()));
        try self.cbnzW(status, back_off);
    }

    /// Atomic compare-and-swap: if `[addr] == expected`, atomically stores `desired`.
    /// Returns the observed previous value in `old_dst` (equal to `expected` on success).
    pub fn atomicCas(
        self: *Assembler,
        old_dst: Register,
        addr: Register,
        expected: Register,
        desired: Register,
        status: Register,
        width: AtomicWidth,
        ordering: AtomicOrder,
    ) !void {
        const acq = orderHasAcquire(ordering);
        const rel = orderHasRelease(ordering);
        const loop_pos = self.getPosition();
        try self.ldxr(old_dst, addr, width, acq);
        switch (width) {
            .w64 => try self.cmpRegReg(old_dst, expected),
            .w32, .w8 => {
                // CMP W(old_dst), W(expected)
                const cmp_w: u32 = 0x6B00001F | (@as(u32, @intFromEnum(expected)) << 16) | (@as(u32, @intFromEnum(old_dst)) << 5);
                try self.emitU32(cmp_w);
            },
        }
        const bne_pos = self.getPosition();
        // Placeholder B.NE -> fail (clrex + done)
        try self.emitU32(0x54000001);
        try self.stxr(status, desired, addr, width, rel);
        const back_off = @as(i32, @intCast(loop_pos)) - @as(i32, @intCast(self.getPosition()));
        try self.cbnzW(status, back_off);
        const done_jmp_pos = self.getPosition();
        try self.emitU32(0x14000000); // B -> done
        const fail_pos = self.getPosition();
        try self.patchBcond(bne_pos, .ne, fail_pos);
        try self.clrex();
        const done_pos = self.getPosition();
        try self.patchB(done_jmp_pos, done_pos);
    }

    pub const AtomicRmwOp = enum {
        add,
        sub,
        bit_and,
        bit_or,
    };

    /// Atomic read-modify-write (`fetch_add`, `fetch_sub`, `fetch_and`, `fetch_or`).
    /// Atomically applies `op(old, arg)` to `[addr]` and returns the previous value in `old_dst`.
    /// `next_tmp` and `status` are scratch registers distinct from `addr`, `arg`, and `old_dst`.
    pub fn atomicFetchOp(
        self: *Assembler,
        op: AtomicRmwOp,
        old_dst: Register,
        addr: Register,
        arg: Register,
        next_tmp: Register,
        status: Register,
        width: AtomicWidth,
        ordering: AtomicOrder,
    ) !void {
        const acq = orderHasAcquire(ordering);
        const rel = orderHasRelease(ordering);
        const loop_pos = self.getPosition();
        try self.ldxr(old_dst, addr, width, acq);
        switch (op) {
            .add => try self.addRegReg(next_tmp, old_dst, arg),
            .sub => try self.subRegReg(next_tmp, old_dst, arg),
            .bit_and => try self.andRegReg(next_tmp, old_dst, arg),
            .bit_or => try self.orrRegReg(next_tmp, old_dst, arg),
        }
        try self.stxr(status, next_tmp, addr, width, rel);
        const back_off = @as(i32, @intCast(loop_pos)) - @as(i32, @intCast(self.getPosition()));
        try self.cbnzW(status, back_off);
    }

    pub fn atomicFetchAdd(self: *Assembler, old_dst: Register, addr: Register, arg: Register, next_tmp: Register, status: Register, width: AtomicWidth, ordering: AtomicOrder) !void {
        return self.atomicFetchOp(.add, old_dst, addr, arg, next_tmp, status, width, ordering);
    }

    pub fn atomicFetchSub(self: *Assembler, old_dst: Register, addr: Register, arg: Register, next_tmp: Register, status: Register, width: AtomicWidth, ordering: AtomicOrder) !void {
        return self.atomicFetchOp(.sub, old_dst, addr, arg, next_tmp, status, width, ordering);
    }

    pub fn atomicFetchAnd(self: *Assembler, old_dst: Register, addr: Register, arg: Register, next_tmp: Register, status: Register, width: AtomicWidth, ordering: AtomicOrder) !void {
        return self.atomicFetchOp(.bit_and, old_dst, addr, arg, next_tmp, status, width, ordering);
    }

    pub fn atomicFetchOr(self: *Assembler, old_dst: Register, addr: Register, arg: Register, next_tmp: Register, status: Register, width: AtomicWidth, ordering: AtomicOrder) !void {
        return self.atomicFetchOp(.bit_or, old_dst, addr, arg, next_tmp, status, width, ordering);
    }
};
