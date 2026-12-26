const std = @import("std");
const Io = std.Io;
const dwarf = @import("dwarf.zig");

/// ELF64 file format writer supporting:
/// - PIE executables (`ET_DYN`, ASLR-compatible, with `.symtab` and DWARF v4 sections)
/// - Relocatable object files (`ET_REL` for `--emit=obj`, linkable with `cc`/`ld`)
pub const ElfWriter = struct {
    allocator: std.mem.Allocator,
    code: []const u8,
    data: []const u8,
    entry_point: u64,
    io: ?Io = null,
    target_arch: Arch = .x86_64,
    /// Exported function symbols for `.symtab` and DWARF `.debug_info`.
    symbols: []const dwarf.FuncSymbol = &.{},
    /// Source-line mappings for DWARF v4 `.debug_line`.
    line_entries: []const dwarf.LineEntry = &.{},
    source_file: []const u8 = "main.home",
    comp_dir: []const u8 = ".",

    pub const Arch = enum { x86_64, aarch64 };

    const ET_REL: u16 = 1;
    const ET_DYN: u16 = 3;
    const EM_X86_64: u16 = 0x3E;
    const EM_AARCH64: u16 = 0xB7;

    const SHT_NULL: u32 = 0;
    const SHT_PROGBITS: u32 = 1;
    const SHT_SYMTAB: u32 = 2;
    const SHT_STRTAB: u32 = 3;

    const SHF_WRITE: u64 = 1;
    const SHF_ALLOC: u64 = 2;
    const SHF_EXECINSTR: u64 = 4;

    pub fn init(allocator: std.mem.Allocator, code: []const u8, data: []const u8) ElfWriter {
        return .{
            .allocator = allocator,
            .code = code,
            .data = data,
            .entry_point = 0x1000,
        };
    }

    pub fn initArm64(allocator: std.mem.Allocator, code: []const u8, data: []const u8) ElfWriter {
        return .{
            .allocator = allocator,
            .code = code,
            .data = data,
            .entry_point = 0x1000,
            .target_arch = .aarch64,
        };
    }

    fn machineCode(self: *const ElfWriter) u16 {
        return switch (self.target_arch) {
            .x86_64 => EM_X86_64,
            .aarch64 => EM_AARCH64,
        };
    }

    /// Write a PIE (`ET_DYN`) ELF64 executable with `.symtab` and DWARF v4 debug sections.
    pub fn write(self: *ElfWriter, path: []const u8) !void {
        const io_val = self.io orelse return error.FileSystemAccessDenied;
        const page_size: u64 = 0x1000;

        // Normalize legacy 0x401000 entry points to PIE relative vaddr 0x1000 + offset.
        const pie_entry: u64 = if (self.entry_point >= 0x401000)
            0x1000 + (self.entry_point - 0x401000)
        else
            self.entry_point;

        const min_inst_len: u8 = if (self.target_arch == .aarch64) 4 else 1;
        var dwarf_secs = try dwarf.emitDwarfV4(
            self.allocator,
            self.source_file,
            self.comp_dir,
            page_size,
            self.code.len,
            min_inst_len,
            self.line_entries,
            self.symbols,
        );
        defer dwarf_secs.deinit(self.allocator);

        // Build .strtab and .symtab
        var strtab = std.ArrayList(u8).empty;
        defer strtab.deinit(self.allocator);
        try strtab.append(self.allocator, 0);

        var symtab = std.ArrayList(u8).empty;
        defer symtab.deinit(self.allocator);
        try symtab.appendNTimes(self.allocator, 0, 24); // STN_UNDEF

        for (self.symbols) |sym| {
            const name_off: u32 = @intCast(strtab.items.len);
            try strtab.appendSlice(self.allocator, sym.name);
            try strtab.append(self.allocator, 0);
            try appendElf64Sym(&symtab, self.allocator, name_off, (1 << 4) | 2, 1, page_size + sym.code_offset, sym.code_size);
        }

        const shstrtab = "\x00.text\x00.data\x00.debug_line\x00.debug_abbrev\x00.debug_info\x00.symtab\x00.strtab\x00.shstrtab\x00";

        // Layout:
        //   [0x0000] ELF64 header (64B) + 2 PT_LOAD phdrs (112B)
        //   [0x1000] .text (code) + page padding + .data (matches NativeCodegen.patchStringFixups)
        const data_file_off: u64 = page_size + std.mem.alignForward(u64, @max(self.code.len, 1), page_size);
        const load_end: u64 = data_file_off + self.data.len;
        const load_filesz: u64 = std.mem.alignForward(u64, load_end - page_size, page_size);

        const dbg_line_off: u64 = page_size + load_filesz;
        const dbg_abbrev_off: u64 = dbg_line_off + dwarf_secs.debug_line.len;
        const dbg_info_off: u64 = dbg_abbrev_off + dwarf_secs.debug_abbrev.len;
        const symtab_off: u64 = std.mem.alignForward(u64, dbg_info_off + dwarf_secs.debug_info.len, 8);
        const strtab_off: u64 = symtab_off + symtab.items.len;
        const shstrtab_off: u64 = strtab_off + strtab.items.len;
        const shdr_off: u64 = std.mem.alignForward(u64, shstrtab_off + shstrtab.len, 8);

        const file = try Io.Dir.cwd().createFile(io_val, path, .{});
        defer file.close(io_val);

        // ELF64 header (e_type = ET_DYN for PIE)
        var ehdr: [64]u8 = @splat(0);
        ehdr[0] = 0x7F;
        ehdr[1] = 'E';
        ehdr[2] = 'L';
        ehdr[3] = 'F';
        ehdr[4] = 2; // 64-bit
        ehdr[5] = 1; // little-endian
        ehdr[6] = 1; // EV_CURRENT
        std.mem.writeInt(u16, ehdr[16..18], ET_DYN, .little);
        std.mem.writeInt(u16, ehdr[18..20], self.machineCode(), .little);
        std.mem.writeInt(u32, ehdr[20..24], 1, .little);
        std.mem.writeInt(u64, ehdr[24..32], pie_entry, .little);
        std.mem.writeInt(u64, ehdr[32..40], 64, .little); // e_phoff
        std.mem.writeInt(u64, ehdr[40..48], shdr_off, .little); // e_shoff
        std.mem.writeInt(u16, ehdr[52..54], 64, .little); // e_ehsize
        std.mem.writeInt(u16, ehdr[54..56], 56, .little); // e_phentsize
        std.mem.writeInt(u16, ehdr[56..58], 2, .little); // e_phnum
        std.mem.writeInt(u16, ehdr[58..60], 64, .little); // e_shentsize
        std.mem.writeInt(u16, ehdr[60..62], 9, .little); // e_shnum
        std.mem.writeInt(u16, ehdr[62..64], 8, .little); // e_shstrndx (.shstrtab)
        try file.writePositionalAll(io_val, &ehdr, 0);

        // Program header 0: PT_LOAD for ELF headers at vaddr 0x0 (RO)
        var ph0: [56]u8 = @splat(0);
        std.mem.writeInt(u32, ph0[0..4], 1, .little); // PT_LOAD
        std.mem.writeInt(u32, ph0[4..8], 4, .little); // PF_R
        std.mem.writeInt(u64, ph0[8..16], 0, .little); // p_offset
        std.mem.writeInt(u64, ph0[16..24], 0, .little); // p_vaddr
        std.mem.writeInt(u64, ph0[24..32], 0, .little); // p_paddr
        std.mem.writeInt(u64, ph0[32..40], 176, .little); // p_filesz
        std.mem.writeInt(u64, ph0[40..48], 176, .little); // p_memsz
        std.mem.writeInt(u64, ph0[48..56], page_size, .little);
        try file.writePositionalAll(io_val, &ph0, 64);

        // Program header 1: PT_LOAD for code + data at vaddr 0x1000 (RWX)
        var ph1: [56]u8 = @splat(0);
        std.mem.writeInt(u32, ph1[0..4], 1, .little); // PT_LOAD
        std.mem.writeInt(u32, ph1[4..8], if (self.data.len > 0) 7 else 5, .little);
        std.mem.writeInt(u64, ph1[8..16], page_size, .little);
        std.mem.writeInt(u64, ph1[16..24], page_size, .little);
        std.mem.writeInt(u64, ph1[24..32], page_size, .little);
        std.mem.writeInt(u64, ph1[32..40], load_filesz, .little);
        std.mem.writeInt(u64, ph1[40..48], load_filesz, .little);
        std.mem.writeInt(u64, ph1[48..56], page_size, .little);
        try file.writePositionalAll(io_val, &ph1, 120);

        // Write .text, .data, DWARF, .symtab, .strtab, .shstrtab
        try file.writePositionalAll(io_val, self.code, page_size);
        if (self.data.len > 0) {
            try file.writePositionalAll(io_val, self.data, data_file_off);
        }
        try file.writePositionalAll(io_val, dwarf_secs.debug_line, dbg_line_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_abbrev, dbg_abbrev_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_info, dbg_info_off);
        try file.writePositionalAll(io_val, symtab.items, symtab_off);
        try file.writePositionalAll(io_val, strtab.items, strtab_off);
        try file.writePositionalAll(io_val, shstrtab, shstrtab_off);

        // Section headers (9 entries)
        const shdrs = [9][64]u8{
            makeShdr(0, SHT_NULL, 0, 0, 0, 0, 0, 0, 0, 0),
            makeShdr(1, SHT_PROGBITS, SHF_ALLOC | SHF_EXECINSTR, page_size, page_size, self.code.len, 0, 0, 16, 0), // .text
            makeShdr(7, SHT_PROGBITS, SHF_ALLOC | SHF_WRITE, data_file_off, data_file_off, self.data.len, 0, 0, 8, 0), // .data
            makeShdr(13, SHT_PROGBITS, 0, 0, dbg_line_off, dwarf_secs.debug_line.len, 0, 0, 1, 0), // .debug_line
            makeShdr(25, SHT_PROGBITS, 0, 0, dbg_abbrev_off, dwarf_secs.debug_abbrev.len, 0, 0, 1, 0), // .debug_abbrev
            makeShdr(39, SHT_PROGBITS, 0, 0, dbg_info_off, dwarf_secs.debug_info.len, 0, 0, 1, 0), // .debug_info
            makeShdr(51, SHT_SYMTAB, 0, 0, symtab_off, symtab.items.len, 7, 1, 8, 24), // .symtab
            makeShdr(59, SHT_STRTAB, 0, 0, strtab_off, strtab.items.len, 0, 0, 1, 0), // .strtab
            makeShdr(67, SHT_STRTAB, 0, 0, shstrtab_off, shstrtab.len, 0, 0, 1, 0), // .shstrtab
        };
        var pos = shdr_off;
        for (&shdrs) |*sh| {
            try file.writePositionalAll(io_val, sh, pos);
            pos += 64;
        }

        // Windows files have no executable bit to set.
        if (comptime Io.File.Permissions.has_executable_bit)
            try file.setPermissions(io_val, Io.File.Permissions.fromMode(0o755));
    }

    /// External call/reference relocation for ELF64 relocatable `.o` files (`.rela.text`).
    pub const ElfReloc = struct {
        offset: u64,
        symbol: []const u8,
        /// e.g. `R_AARCH64_CALL26` (283) on aarch64, `R_X86_64_PLT32` (4) on x86_64.
        r_type: u32,
        addend: i64 = 0,
    };

    /// Write a relocatable ELF64 object file (`ET_REL`) linkable with `cc` / `ld`.
    pub fn writeObject(self: *ElfWriter, path: []const u8) !void {
        return self.writeObjectWithRelocs(path, &.{});
    }

    /// Write a relocatable ELF64 object file (`ET_REL`) with `.rela.text` external relocations.
    pub fn writeObjectWithRelocs(self: *ElfWriter, path: []const u8, relocs: []const ElfReloc) !void {
        const io_val = self.io orelse return error.FileSystemAccessDenied;
        const min_inst_len: u8 = if (self.target_arch == .aarch64) 4 else 1;

        var dwarf_secs = try dwarf.emitDwarfV4(
            self.allocator,
            self.source_file,
            self.comp_dir,
            0,
            self.code.len,
            min_inst_len,
            self.line_entries,
            self.symbols,
        );
        defer dwarf_secs.deinit(self.allocator);

        var strtab = std.ArrayList(u8).empty;
        defer strtab.deinit(self.allocator);
        try strtab.append(self.allocator, 0);

        var symtab = std.ArrayList(u8).empty;
        defer symtab.deinit(self.allocator);
        try symtab.appendNTimes(self.allocator, 0, 24); // index 0 = STN_UNDEF

        // Defined local/global function symbols in `.text` (section index 1).
        for (self.symbols) |sym| {
            const name_off: u32 = @intCast(strtab.items.len);
            try strtab.appendSlice(self.allocator, sym.name);
            try strtab.append(self.allocator, 0);
            try appendElf64Sym(&symtab, self.allocator, name_off, (1 << 4) | 2, 1, sym.code_offset, sym.code_size);
        }

        // Deduplicate external undefined symbols referenced by `relocs` (STB_GLOBAL, SHN_UNDEF=0).
        var ext_sym_indices = std.StringHashMap(u32).init(self.allocator);
        defer ext_sym_indices.deinit();
        var next_sym_idx: u32 = @intCast(1 + self.symbols.len);
        for (relocs) |r| {
            if (!ext_sym_indices.contains(r.symbol)) {
                const name_off: u32 = @intCast(strtab.items.len);
                try strtab.appendSlice(self.allocator, r.symbol);
                try strtab.append(self.allocator, 0);
                try appendElf64Sym(&symtab, self.allocator, name_off, (1 << 4) | 0, 0, 0, 0);
                try ext_sym_indices.put(r.symbol, next_sym_idx);
                next_sym_idx += 1;
            }
        }

        // Build `.rela.text` entries (24 bytes each: r_offset: u64, r_info: u64, r_addend: i64).
        var rela_text = std.ArrayList(u8).empty;
        defer rela_text.deinit(self.allocator);
        for (relocs) |r| {
            const sym_idx = ext_sym_indices.get(r.symbol) orelse continue;
            const r_info: u64 = (@as(u64, sym_idx) << 32) | @as(u64, r.r_type);
            var entry: [24]u8 = undefined;
            std.mem.writeInt(u64, entry[0..8], r.offset, .little);
            std.mem.writeInt(u64, entry[8..16], r_info, .little);
            std.mem.writeInt(i64, entry[16..24], r.addend, .little);
            try rela_text.appendSlice(self.allocator, &entry);
        }

        const has_rela = rela_text.items.len > 0;
        const shstrtab = if (has_rela)
            "\x00.text\x00.data\x00.debug_line\x00.debug_abbrev\x00.debug_info\x00.symtab\x00.strtab\x00.shstrtab\x00.rela.text\x00"
        else
            "\x00.text\x00.data\x00.debug_line\x00.debug_abbrev\x00.debug_info\x00.symtab\x00.strtab\x00.shstrtab\x00";

        const text_off: u64 = 64;
        const data_off: u64 = std.mem.alignForward(u64, text_off + self.code.len, 8);
        const dbg_line_off: u64 = data_off + self.data.len;
        const dbg_abbrev_off: u64 = dbg_line_off + dwarf_secs.debug_line.len;
        const dbg_info_off: u64 = dbg_abbrev_off + dwarf_secs.debug_abbrev.len;
        const symtab_off: u64 = std.mem.alignForward(u64, dbg_info_off + dwarf_secs.debug_info.len, 8);
        const strtab_off: u64 = symtab_off + symtab.items.len;
        const shstrtab_off: u64 = strtab_off + strtab.items.len;
        const rela_off: u64 = std.mem.alignForward(u64, shstrtab_off + shstrtab.len, 8);
        const shdr_off: u64 = std.mem.alignForward(u64, rela_off + rela_text.items.len, 8);

        const file = try Io.Dir.cwd().createFile(io_val, path, .{});
        defer file.close(io_val);

        const shnum: u16 = if (has_rela) 10 else 9;
        var ehdr: [64]u8 = @splat(0);
        ehdr[0] = 0x7F;
        ehdr[1] = 'E';
        ehdr[2] = 'L';
        ehdr[3] = 'F';
        ehdr[4] = 2;
        ehdr[5] = 1;
        ehdr[6] = 1;
        std.mem.writeInt(u16, ehdr[16..18], ET_REL, .little);
        std.mem.writeInt(u16, ehdr[18..20], self.machineCode(), .little);
        std.mem.writeInt(u32, ehdr[20..24], 1, .little);
        std.mem.writeInt(u64, ehdr[40..48], shdr_off, .little);
        std.mem.writeInt(u16, ehdr[52..54], 64, .little);
        std.mem.writeInt(u16, ehdr[58..60], 64, .little);
        std.mem.writeInt(u16, ehdr[60..62], shnum, .little);
        std.mem.writeInt(u16, ehdr[62..64], 8, .little);
        try file.writePositionalAll(io_val, &ehdr, 0);

        try file.writePositionalAll(io_val, self.code, text_off);
        if (self.data.len > 0) try file.writePositionalAll(io_val, self.data, data_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_line, dbg_line_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_abbrev, dbg_abbrev_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_info, dbg_info_off);
        try file.writePositionalAll(io_val, symtab.items, symtab_off);
        try file.writePositionalAll(io_val, strtab.items, strtab_off);
        try file.writePositionalAll(io_val, shstrtab, shstrtab_off);
        if (has_rela) try file.writePositionalAll(io_val, rela_text.items, rela_off);

        const SHT_RELA: u32 = 4;
        const shdrs = [10][64]u8{
            makeShdr(0, SHT_NULL, 0, 0, 0, 0, 0, 0, 0, 0),
            makeShdr(1, SHT_PROGBITS, SHF_ALLOC | SHF_EXECINSTR, 0, text_off, self.code.len, 0, 0, 16, 0),
            makeShdr(7, SHT_PROGBITS, SHF_ALLOC | SHF_WRITE, 0, data_off, self.data.len, 0, 0, 8, 0),
            makeShdr(13, SHT_PROGBITS, 0, 0, dbg_line_off, dwarf_secs.debug_line.len, 0, 0, 1, 0),
            makeShdr(25, SHT_PROGBITS, 0, 0, dbg_abbrev_off, dwarf_secs.debug_abbrev.len, 0, 0, 1, 0),
            makeShdr(39, SHT_PROGBITS, 0, 0, dbg_info_off, dwarf_secs.debug_info.len, 0, 0, 1, 0),
            makeShdr(51, SHT_SYMTAB, 0, 0, symtab_off, symtab.items.len, 7, 1, 8, 24),
            makeShdr(59, SHT_STRTAB, 0, 0, strtab_off, strtab.items.len, 0, 0, 1, 0),
            makeShdr(67, SHT_STRTAB, 0, 0, shstrtab_off, shstrtab.len, 0, 0, 1, 0),
            makeShdr(77, SHT_RELA, 0, 0, rela_off, rela_text.items.len, 6, 1, 8, 24),
        };
        var pos = shdr_off;
        for (shdrs[0..shnum]) |*sh| {
            try file.writePositionalAll(io_val, sh, pos);
            pos += 64;
        }
    }

    fn appendElf64Sym(
        buf: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        name_off: u32,
        info: u8,
        shndx: u16,
        value: u64,
        size: u64,
    ) !void {
        var entry: [24]u8 = @splat(0);
        std.mem.writeInt(u32, entry[0..4], name_off, .little);
        entry[4] = info;
        std.mem.writeInt(u16, entry[6..8], shndx, .little);
        std.mem.writeInt(u64, entry[8..16], value, .little);
        std.mem.writeInt(u64, entry[16..24], size, .little);
        try buf.appendSlice(allocator, &entry);
    }

    fn makeShdr(
        name: u32,
        sh_type: u32,
        flags: u64,
        addr: u64,
        offset: u64,
        size: u64,
        link: u32,
        info: u32,
        addralign: u64,
        entsize: u64,
    ) [64]u8 {
        var sh: [64]u8 = @splat(0);
        std.mem.writeInt(u32, sh[0..4], name, .little);
        std.mem.writeInt(u32, sh[4..8], sh_type, .little);
        std.mem.writeInt(u64, sh[8..16], flags, .little);
        std.mem.writeInt(u64, sh[16..24], addr, .little);
        std.mem.writeInt(u64, sh[24..32], offset, .little);
        std.mem.writeInt(u64, sh[32..40], size, .little);
        std.mem.writeInt(u32, sh[40..44], link, .little);
        std.mem.writeInt(u32, sh[44..48], info, .little);
        std.mem.writeInt(u64, sh[48..56], addralign, .little);
        std.mem.writeInt(u64, sh[56..64], entsize, .little);
        return sh;
    }
};
