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
    /// Emit per-function `.text.<name>` sections in `ET_REL` objects so `--gc-sections`
    /// can strip unused functions individually. Leave `false` when `__text` contains
    /// cross-symbol PC-relative references without relocations.
    split_function_sections: bool = false,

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

    const PT_LOAD: u32 = 1;
    const PT_GNU_STACK: u32 = 0x6474e551;
    const PF_X: u32 = 1;
    const PF_W: u32 = 2;
    const PF_R: u32 = 4;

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

        var seen_syms = std.StringHashMap(void).init(self.allocator);
        defer seen_syms.deinit();
        for (self.symbols) |sym| {
            if (seen_syms.contains(sym.name)) continue;
            try seen_syms.put(sym.name, {});
            const name_off: u32 = @intCast(strtab.items.len);
            try strtab.appendSlice(self.allocator, sym.name);
            try strtab.append(self.allocator, 0);
            try appendElf64Sym(&symtab, self.allocator, name_off, (1 << 4) | 2, 1, page_size + sym.code_offset, sym.code_size);
        }

        const shstrtab = "\x00.text\x00.data\x00.debug_line\x00.debug_abbrev\x00.debug_info\x00.symtab\x00.strtab\x00.shstrtab\x00";

        // W^X Layout:
        //   [0x0000] ELF64 header (64B) + PT_LOAD(RO) + PT_LOAD(RX) + [PT_LOAD(RW)] + PT_GNU_STACK(RW)
        //   [0x1000] .text (code, PF_R|PF_X)
        //   [data_file_off] .data (writable data, PF_R|PF_W, page-aligned, matches NativeCodegen.patchStringFixups)
        const text_filesz: u64 = std.mem.alignForward(u64, @max(self.code.len, 1), page_size);
        const data_file_off: u64 = page_size + text_filesz;
        const data_filesz: u64 = if (self.data.len > 0) std.mem.alignForward(u64, self.data.len, page_size) else 0;
        const load_end_aligned: u64 = data_file_off + data_filesz;

        const dbg_line_off: u64 = load_end_aligned;
        const dbg_abbrev_off: u64 = dbg_line_off + dwarf_secs.debug_line.len;
        const dbg_info_off: u64 = dbg_abbrev_off + dwarf_secs.debug_abbrev.len;
        const symtab_off: u64 = std.mem.alignForward(u64, dbg_info_off + dwarf_secs.debug_info.len, 8);
        const strtab_off: u64 = symtab_off + symtab.items.len;
        const shstrtab_off: u64 = strtab_off + strtab.items.len;
        const shdr_off: u64 = std.mem.alignForward(u64, shstrtab_off + shstrtab.len, 8);

        const file = try Io.Dir.cwd().createFile(io_val, path, .{});
        defer file.close(io_val);

        const has_data = self.data.len > 0;
        const phnum: u16 = if (has_data) 4 else 3;
        const hdr_bytes: u64 = 64 + @as(u64, phnum) * 56;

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
        std.mem.writeInt(u16, ehdr[56..58], phnum, .little); // e_phnum
        std.mem.writeInt(u16, ehdr[58..60], 64, .little); // e_shentsize
        std.mem.writeInt(u16, ehdr[60..62], 9, .little); // e_shnum
        std.mem.writeInt(u16, ehdr[62..64], 8, .little); // e_shstrndx (.shstrtab)
        try file.writePositionalAll(io_val, &ehdr, 0);

        // Program header 0: PT_LOAD for ELF headers at vaddr 0x0 (RO)
        var ph_pos: u64 = 64;
        var ph0: [56]u8 = @splat(0);
        std.mem.writeInt(u32, ph0[0..4], PT_LOAD, .little);
        std.mem.writeInt(u32, ph0[4..8], PF_R, .little);
        std.mem.writeInt(u64, ph0[8..16], 0, .little); // p_offset
        std.mem.writeInt(u64, ph0[16..24], 0, .little); // p_vaddr
        std.mem.writeInt(u64, ph0[24..32], 0, .little); // p_paddr
        std.mem.writeInt(u64, ph0[32..40], hdr_bytes, .little); // p_filesz
        std.mem.writeInt(u64, ph0[40..48], hdr_bytes, .little); // p_memsz
        std.mem.writeInt(u64, ph0[48..56], page_size, .little);
        try file.writePositionalAll(io_val, &ph0, ph_pos);
        ph_pos += 56;

        // Program header 1: PT_LOAD for .text code at vaddr 0x1000 (RX only — W^X!)
        var ph1: [56]u8 = @splat(0);
        std.mem.writeInt(u32, ph1[0..4], PT_LOAD, .little);
        std.mem.writeInt(u32, ph1[4..8], PF_R | PF_X, .little);
        std.mem.writeInt(u64, ph1[8..16], page_size, .little);
        std.mem.writeInt(u64, ph1[16..24], page_size, .little);
        std.mem.writeInt(u64, ph1[24..32], page_size, .little);
        std.mem.writeInt(u64, ph1[32..40], text_filesz, .little);
        std.mem.writeInt(u64, ph1[40..48], text_filesz, .little);
        std.mem.writeInt(u64, ph1[48..56], page_size, .little);
        try file.writePositionalAll(io_val, &ph1, ph_pos);
        ph_pos += 56;

        // Program header 2 (optional): PT_LOAD for .data at data_file_off (RW only — W^X!)
        if (has_data) {
            var ph_data: [56]u8 = @splat(0);
            std.mem.writeInt(u32, ph_data[0..4], PT_LOAD, .little);
            std.mem.writeInt(u32, ph_data[4..8], PF_R | PF_W, .little);
            std.mem.writeInt(u64, ph_data[8..16], data_file_off, .little);
            std.mem.writeInt(u64, ph_data[16..24], data_file_off, .little);
            std.mem.writeInt(u64, ph_data[24..32], data_file_off, .little);
            std.mem.writeInt(u64, ph_data[32..40], data_filesz, .little);
            std.mem.writeInt(u64, ph_data[40..48], data_filesz, .little);
            std.mem.writeInt(u64, ph_data[48..56], page_size, .little);
            try file.writePositionalAll(io_val, &ph_data, ph_pos);
            ph_pos += 56;
        }

        // Final program header: PT_GNU_STACK (RW, non-executable stack!)
        var ph_stack: [56]u8 = @splat(0);
        std.mem.writeInt(u32, ph_stack[0..4], PT_GNU_STACK, .little);
        std.mem.writeInt(u32, ph_stack[4..8], PF_R | PF_W, .little);
        std.mem.writeInt(u64, ph_stack[48..56], 16, .little);
        try file.writePositionalAll(io_val, &ph_stack, ph_pos);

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

        // Deduplicate defined symbols and map them into `sym_indices` so relocations against
        // already-defined symbols never emit conflicting `SHN_UNDEF` duplicate entries.
        var sym_indices = std.StringHashMap(u32).init(self.allocator);
        defer sym_indices.deinit();
        var next_sym_idx: u32 = 1;

        const use_split_text = self.split_function_sections and self.symbols.len > 1;
        // Track unique defined symbols in order so split `.text.<fn>` sections map 1:1.
        var unique_syms = std.ArrayList(dwarf.FuncSymbol).empty;
        defer unique_syms.deinit(self.allocator);

        for (self.symbols) |sym| {
            if (sym_indices.contains(sym.name)) continue;
            const shndx: u16 = if (use_split_text) @intCast(10 + unique_syms.items.len) else 1;
            const sym_val: u64 = if (use_split_text) 0 else sym.code_offset;
            const name_off: u32 = @intCast(strtab.items.len);
            try strtab.appendSlice(self.allocator, sym.name);
            try strtab.append(self.allocator, 0);
            try appendElf64Sym(&symtab, self.allocator, name_off, (1 << 4) | 2, shndx, sym_val, sym.code_size);
            try sym_indices.put(sym.name, next_sym_idx);
            try unique_syms.append(self.allocator, sym);
            next_sym_idx += 1;
        }

        // Define `__home_data_base` pointing to section 2 (`.data`) when `.data` is non-empty
        // so object-mode RIP-relative data fixups can reference it cleanly via `R_X86_64_PC32`.
        if (self.data.len > 0 and !sym_indices.contains("__home_data_base")) {
            const name_off: u32 = @intCast(strtab.items.len);
            try strtab.appendSlice(self.allocator, "__home_data_base");
            try strtab.append(self.allocator, 0);
            try appendElf64Sym(&symtab, self.allocator, name_off, (1 << 4) | 1, 2, 0, self.data.len);
            try sym_indices.put("__home_data_base", next_sym_idx);
            next_sym_idx += 1;
        }

        // Deduplicate external undefined symbols referenced by `relocs` (STB_GLOBAL, SHN_UNDEF=0).
        for (relocs) |r| {
            if (!sym_indices.contains(r.symbol)) {
                const name_off: u32 = @intCast(strtab.items.len);
                try strtab.appendSlice(self.allocator, r.symbol);
                try strtab.append(self.allocator, 0);
                try appendElf64Sym(&symtab, self.allocator, name_off, (1 << 4) | 0, 0, 0, 0);
                try sym_indices.put(r.symbol, next_sym_idx);
                next_sym_idx += 1;
            }
        }

        // Build `.rela.text` entries (24 bytes each: r_offset: u64, r_info: u64, r_addend: i64).
        var rela_text = std.ArrayList(u8).empty;
        defer rela_text.deinit(self.allocator);
        if (!use_split_text) {
            for (relocs) |r| {
                const sym_idx = sym_indices.get(r.symbol) orelse continue;
                const r_info: u64 = (@as(u64, sym_idx) << 32) | @as(u64, r.r_type);
                var entry: [24]u8 = undefined;
                std.mem.writeInt(u64, entry[0..8], r.offset, .little);
                std.mem.writeInt(u64, entry[8..16], r_info, .little);
                std.mem.writeInt(i64, entry[16..24], r.addend, .little);
                try rela_text.appendSlice(self.allocator, &entry);
            }
        }

        // Dynamic `.shstrtab` including `.note.GNU-stack` (eliminates GNU ld executable-stack warning)
        // and optional per-function `.text.<fn>` / `.rela.text.<fn>` sections.
        var shstrtab = std.ArrayList(u8).empty;
        defer shstrtab.deinit(self.allocator);
        const addShName = struct {
            fn f(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, name: []const u8) !u32 {
                const off: u32 = @intCast(buf.items.len);
                try buf.appendSlice(alloc, name);
                try buf.append(alloc, 0);
                return off;
            }
        }.f;
        try shstrtab.append(self.allocator, 0);
        const sh_text = try addShName(&shstrtab, self.allocator, ".text");
        const sh_data = try addShName(&shstrtab, self.allocator, ".data");
        const sh_dbg_line = try addShName(&shstrtab, self.allocator, ".debug_line");
        const sh_dbg_abbr = try addShName(&shstrtab, self.allocator, ".debug_abbrev");
        const sh_dbg_info = try addShName(&shstrtab, self.allocator, ".debug_info");
        const sh_symtab = try addShName(&shstrtab, self.allocator, ".symtab");
        const sh_strtab = try addShName(&shstrtab, self.allocator, ".strtab");
        const sh_shstrtab = try addShName(&shstrtab, self.allocator, ".shstrtab");
        const sh_gnu_stack = try addShName(&shstrtab, self.allocator, ".note.GNU-stack");
        const has_rela = !use_split_text and rela_text.items.len > 0;
        const sh_rela_text: u32 = if (has_rela) try addShName(&shstrtab, self.allocator, ".rela.text") else 0;

        // Per-function split sections when `use_split_text` is enabled.
        const SplitSec = struct {
            name_off: u32,
            rela_name_off: u32,
            code_off: usize,
            code_size: usize,
            file_off: u64,
            rela_off: u64,
            rela_bytes: std.ArrayList(u8),
        };
        var split_secs = std.ArrayList(SplitSec).empty;
        defer {
            for (split_secs.items) |*ss| ss.rela_bytes.deinit(self.allocator);
            split_secs.deinit(self.allocator);
        }
        if (use_split_text) {
            for (unique_syms.items) |sym| {
                const sec_name = try std.fmt.allocPrint(self.allocator, ".text.{s}", .{sym.name});
                defer self.allocator.free(sec_name);
                const noff = try addShName(&shstrtab, self.allocator, sec_name);
                var rbytes = std.ArrayList(u8).empty;
                errdefer rbytes.deinit(self.allocator);
                const fn_start: usize = @intCast(sym.code_offset);
                const fn_end: usize = @min(self.code.len, fn_start + @as(usize, @intCast(sym.code_size)));
                for (relocs) |r| {
                    if (r.offset >= fn_start and r.offset < fn_end) {
                        const sym_idx = sym_indices.get(r.symbol) orelse continue;
                        const r_info: u64 = (@as(u64, sym_idx) << 32) | @as(u64, r.r_type);
                        var entry: [24]u8 = undefined;
                        std.mem.writeInt(u64, entry[0..8], r.offset - fn_start, .little);
                        std.mem.writeInt(u64, entry[8..16], r_info, .little);
                        std.mem.writeInt(i64, entry[16..24], r.addend, .little);
                        try rbytes.appendSlice(self.allocator, &entry);
                    }
                }
                const rnoff: u32 = if (rbytes.items.len > 0) blk: {
                    const rname = try std.fmt.allocPrint(self.allocator, ".rela.text.{s}", .{sym.name});
                    defer self.allocator.free(rname);
                    break :blk try addShName(&shstrtab, self.allocator, rname);
                } else 0;
                try split_secs.append(self.allocator, .{
                    .name_off = noff,
                    .rela_name_off = rnoff,
                    .code_off = fn_start,
                    .code_size = fn_end - fn_start,
                    .file_off = 0,
                    .rela_off = 0,
                    .rela_bytes = rbytes,
                });
            }
        }

        const text_off: u64 = 64;
        const base_text_len: u64 = if (use_split_text) 0 else self.code.len;
        const data_off: u64 = std.mem.alignForward(u64, text_off + base_text_len, 8);
        const dbg_line_off: u64 = data_off + self.data.len;
        const dbg_abbrev_off: u64 = dbg_line_off + dwarf_secs.debug_line.len;
        const dbg_info_off: u64 = dbg_abbrev_off + dwarf_secs.debug_abbrev.len;
        const symtab_off: u64 = std.mem.alignForward(u64, dbg_info_off + dwarf_secs.debug_info.len, 8);
        const strtab_off: u64 = symtab_off + symtab.items.len;
        const shstrtab_off: u64 = strtab_off + strtab.items.len;
        var cursor: u64 = std.mem.alignForward(u64, shstrtab_off + shstrtab.items.len, 8);
        const rela_off: u64 = cursor;
        if (has_rela) cursor = std.mem.alignForward(u64, rela_off + rela_text.items.len, 8);

        for (split_secs.items) |*ss| {
            cursor = std.mem.alignForward(u64, cursor, 16);
            ss.file_off = cursor;
            cursor += ss.code_size;
        }
        for (split_secs.items) |*ss| {
            if (ss.rela_bytes.items.len > 0) {
                cursor = std.mem.alignForward(u64, cursor, 8);
                ss.rela_off = cursor;
                cursor += ss.rela_bytes.items.len;
            }
        }
        const shdr_off: u64 = std.mem.alignForward(u64, cursor, 8);

        // Assemble section headers list:
        //   0: NULL
        //   1: .text
        //   2: .data
        //   3..5: .debug_{line,abbrev,info}
        //   6: .symtab
        //   7: .strtab
        //   8: .shstrtab
        //   9: .note.GNU-stack (non-executable stack marker)
        //   10+: optional .rela.text OR split .text.<fn> + .rela.text.<fn>
        const SHT_RELA: u32 = 4;
        var shdrs = std.ArrayList([64]u8).empty;
        defer shdrs.deinit(self.allocator);
        try shdrs.append(self.allocator, makeShdr(0, SHT_NULL, 0, 0, 0, 0, 0, 0, 0, 0));
        try shdrs.append(self.allocator, makeShdr(sh_text, SHT_PROGBITS, SHF_ALLOC | SHF_EXECINSTR, 0, text_off, base_text_len, 0, 0, 16, 0));
        try shdrs.append(self.allocator, makeShdr(sh_data, SHT_PROGBITS, SHF_ALLOC | SHF_WRITE, 0, data_off, self.data.len, 0, 0, 8, 0));
        try shdrs.append(self.allocator, makeShdr(sh_dbg_line, SHT_PROGBITS, 0, 0, dbg_line_off, dwarf_secs.debug_line.len, 0, 0, 1, 0));
        try shdrs.append(self.allocator, makeShdr(sh_dbg_abbr, SHT_PROGBITS, 0, 0, dbg_abbrev_off, dwarf_secs.debug_abbrev.len, 0, 0, 1, 0));
        try shdrs.append(self.allocator, makeShdr(sh_dbg_info, SHT_PROGBITS, 0, 0, dbg_info_off, dwarf_secs.debug_info.len, 0, 0, 1, 0));
        try shdrs.append(self.allocator, makeShdr(sh_symtab, SHT_SYMTAB, 0, 0, symtab_off, symtab.items.len, 7, 1, 8, 24));
        try shdrs.append(self.allocator, makeShdr(sh_strtab, SHT_STRTAB, 0, 0, strtab_off, strtab.items.len, 0, 0, 1, 0));
        try shdrs.append(self.allocator, makeShdr(sh_shstrtab, SHT_STRTAB, 0, 0, shstrtab_off, shstrtab.items.len, 0, 0, 1, 0));
        try shdrs.append(self.allocator, makeShdr(sh_gnu_stack, SHT_PROGBITS, 0, 0, shstrtab_off, 0, 0, 0, 1, 0));
        if (has_rela) {
            try shdrs.append(self.allocator, makeShdr(sh_rela_text, SHT_RELA, 0, 0, rela_off, rela_text.items.len, 6, 1, 8, 24));
        }
        for (split_secs.items) |ss| {
            try shdrs.append(self.allocator, makeShdr(ss.name_off, SHT_PROGBITS, SHF_ALLOC | SHF_EXECINSTR, 0, ss.file_off, ss.code_size, 0, 0, 16, 0));
        }
        for (split_secs.items, 0..) |ss, si| {
            if (ss.rela_bytes.items.len > 0) {
                try shdrs.append(self.allocator, makeShdr(ss.rela_name_off, SHT_RELA, 0, 0, ss.rela_off, ss.rela_bytes.items.len, 6, @intCast(10 + si), 8, 24));
            }
        }

        const file = try Io.Dir.cwd().createFile(io_val, path, .{});
        defer file.close(io_val);

        const shnum: u16 = @intCast(shdrs.items.len);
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

        if (!use_split_text and self.code.len > 0) try file.writePositionalAll(io_val, self.code, text_off);
        if (self.data.len > 0) try file.writePositionalAll(io_val, self.data, data_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_line, dbg_line_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_abbrev, dbg_abbrev_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_info, dbg_info_off);
        try file.writePositionalAll(io_val, symtab.items, symtab_off);
        try file.writePositionalAll(io_val, strtab.items, strtab_off);
        try file.writePositionalAll(io_val, shstrtab.items, shstrtab_off);
        if (has_rela) try file.writePositionalAll(io_val, rela_text.items, rela_off);
        for (split_secs.items) |ss| {
            if (ss.code_size > 0) {
                try file.writePositionalAll(io_val, self.code[ss.code_off .. ss.code_off + ss.code_size], ss.file_off);
            }
            if (ss.rela_bytes.items.len > 0) {
                try file.writePositionalAll(io_val, ss.rela_bytes.items, ss.rela_off);
            }
        }

        var pos = shdr_off;
        for (shdrs.items) |*sh| {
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

test "ElfWriter Wave 12A: W^X PT_LOAD, non-exec PT_GNU_STACK, .note.GNU-stack, and split .text.<fn>" {
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const exe_path = try std.fs.path.join(testing.allocator, &.{ directory, "home_test_elf_w12a_exe" });
    defer testing.allocator.free(exe_path);
    const obj_path = try std.fs.path.join(testing.allocator, &.{ directory, "home_test_elf_w12a_obj.o" });
    defer testing.allocator.free(obj_path);

    const code = [_]u8{ 0xC3, 0x90, 0x90, 0x90, 0xC3, 0x90, 0x90, 0x90 };
    const data = [_]u8{ 1, 2, 3, 4 };
    const syms = [_]dwarf.FuncSymbol{
        .{ .name = "main", .code_offset = 0, .code_size = 4, .decl_line = 1 },
        .{ .name = "unused", .code_offset = 4, .code_size = 4, .decl_line = 2 },
    };

    // 1. Executable: W^X segments (no segment has PF_W | PF_X) + PT_GNU_STACK (RW only).
    var exe_w = ElfWriter.init(testing.allocator, &code, &data);
    exe_w.io = io;
    exe_w.symbols = &syms;
    try exe_w.write(exe_path);

    const exe_bytes = try Io.Dir.cwd().readFileAlloc(io, exe_path, testing.allocator, std.Io.Limit.limited(256 * 1024));
    defer testing.allocator.free(exe_bytes);
    const phnum = std.mem.readInt(u16, exe_bytes[56..58], .little);
    try testing.expectEqual(@as(u16, 4), phnum);
    var saw_gnu_stack = false;
    for (0..phnum) |pi| {
        const off = 64 + pi * 56;
        const p_type = std.mem.readInt(u32, exe_bytes[off..][0..4], .little);
        const p_flags = std.mem.readInt(u32, exe_bytes[off + 4 ..][0..4], .little);
        // Never allow simultaneous write + execute (W^X).
        try testing.expect((p_flags & 3) != 3);
        if (p_type == 0x6474e551) {
            saw_gnu_stack = true;
            try testing.expectEqual(@as(u32, 6), p_flags); // PF_R | PF_W
        }
    }
    try testing.expect(saw_gnu_stack);

    // 2. Relocatable object with `.note.GNU-stack` and split `.text.<fn>` sections.
    var obj_w = ElfWriter.init(testing.allocator, &code, &.{});
    obj_w.io = io;
    obj_w.symbols = &syms;
    obj_w.split_function_sections = true;
    try obj_w.writeObjectWithRelocs(obj_path, &.{
        .{ .offset = 0, .symbol = "ext_call", .r_type = 4, .addend = -4 },
    });
    const obj_bytes = try Io.Dir.cwd().readFileAlloc(io, obj_path, testing.allocator, std.Io.Limit.limited(256 * 1024));
    defer testing.allocator.free(obj_bytes);
    try testing.expect(std.mem.indexOf(u8, obj_bytes, ".note.GNU-stack") != null);
    try testing.expect(std.mem.indexOf(u8, obj_bytes, ".text.main") != null);
    try testing.expect(std.mem.indexOf(u8, obj_bytes, ".text.unused") != null);
}
