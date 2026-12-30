const std = @import("std");
const Io = std.Io;
const dwarf = @import("dwarf.zig");

/// Mach-O 64-bit file format writer for macOS supporting:
/// - PIE executables (`MH_EXECUTE | MH_PIE | MH_DYLDLINK | MH_TWOLEVEL`) on BOTH x86_64 and aarch64
/// - Dynamic `LC_DYLD_INFO_ONLY` GOT symbol bindings against `/usr/lib/libSystem.B.dylib`
/// - `LC_SYMTAB` symbol tables (`nlist_64`) and embedded `__DWARF` v4 sections
/// - Relocatable object files (`MH_OBJECT` for `--emit=obj`), linkable directly with Apple `cc`/`ld`
pub const MachOWriter = struct {
    allocator: std.mem.Allocator,
    code: []const u8,
    data: []const u8,
    entry_point: u64,
    io: ?Io = null,
    target_arch: Arch = .x86_64,
    /// C symbol names (e.g. `"_write"`, `"_exit"`, `"_pthread_create"`) dynamically bound
    /// from `/usr/lib/libSystem.B.dylib` into consecutive 8-byte GOT slots at `__DATA + 0`.
    imports: []const []const u8 = &.{},
    /// Defined Home function symbols for `LC_SYMTAB` and DWARF `__debug_info`.
    symbols: []const dwarf.FuncSymbol = &.{},
    /// Source-line mappings for DWARF v4 `__debug_line`.
    line_entries: []const dwarf.LineEntry = &.{},
    source_file: []const u8 = "main.home",
    comp_dir: []const u8 = ".",
    /// Emit `MH_SUBSECTIONS_VIA_SYMBOLS` (`0x2000`) on `MH_OBJECT` files so Apple `ld64 -dead_strip`
    /// can strip unused functions at symbol boundaries. Callers whose `__text` contains un-relocated
    /// cross-symbol PC-relative references (e.g. a trailing PIC string pool) should leave this `false`
    /// when emitting multiple symbols; single-symbol objects always enable it automatically.
    subsections_via_symbols: bool = false,

    pub const Arch = enum { x86_64, aarch64 };

    pub const ObjectReloc = struct {
        /// Byte offset within `__text` of the branch instruction (`BL` / `CALL`) or RIP-relative disp32.
        code_offset: u32,
        /// External or section symbol name (e.g., `"_write"`, `"_malloc"`, `"___home_data_base"`).
        symbol: []const u8,
        /// Optional Mach-O relocation type override (defaults to `2` = BRANCH26/BRANCH; use `1` for `X86_64_RELOC_SIGNED`).
        r_type: ?u32 = null,
    };

    const MH_MAGIC_64: u32 = 0xfeedfacf;
    const CPU_TYPE_X86_64: i32 = 0x01000007;
    const CPU_SUBTYPE_X86_64_ALL: i32 = 3;
    const CPU_TYPE_ARM64: i32 = 0x0100000c;
    const CPU_SUBTYPE_ARM64_ALL: i32 = 0;

    const MH_OBJECT: u32 = 1;
    const MH_EXECUTE: u32 = 2;
    const MH_NOUNDEFS: u32 = 1;
    const MH_DYLDLINK: u32 = 0x00000004;
    const MH_TWOLEVEL: u32 = 0x00000080;
    const MH_SUBSECTIONS_VIA_SYMBOLS: u32 = 0x00002000;
    const MH_PIE: u32 = 0x00200000;

    const LC_SEGMENT_64: u32 = 0x19;
    const LC_MAIN: u32 = 0x80000028;
    const LC_LOAD_DYLIB: u32 = 0xC;
    const LC_LOAD_DYLINKER: u32 = 0xE;
    const LC_SYMTAB: u32 = 0x2;
    const LC_DYSYMTAB: u32 = 0xB;
    const LC_BUILD_VERSION: u32 = 0x32;
    const LC_DYLD_INFO_ONLY: u32 = 0x80000022;

    const VM_PROT_READ: u32 = 1;
    const VM_PROT_WRITE: u32 = 2;
    const VM_PROT_EXECUTE: u32 = 4;

    const S_ATTR_DEBUG: u32 = 0x02000000;
    const S_ATTR_PURE_INSTRUCTIONS: u32 = 0x80000000;
    const S_ATTR_SOME_INSTRUCTIONS: u32 = 0x00000400;

    pub fn init(allocator: std.mem.Allocator, code: []const u8, data: []const u8) MachOWriter {
        return .{
            .allocator = allocator,
            .code = code,
            .data = data,
            .entry_point = 0x100000000 + 0x1000,
        };
    }

    pub fn initArm64(allocator: std.mem.Allocator, code: []const u8, data: []const u8) MachOWriter {
        return .{
            .allocator = allocator,
            .code = code,
            .data = data,
            .entry_point = 0x100000000 + 0x4000,
            .target_arch = .aarch64,
        };
    }

    fn pageSize(self: *const MachOWriter) u64 {
        return switch (self.target_arch) {
            .x86_64 => 0x1000,
            .aarch64 => 0x4000,
        };
    }

    fn cpuType(self: *const MachOWriter) i32 {
        return switch (self.target_arch) {
            .x86_64 => CPU_TYPE_X86_64,
            .aarch64 => CPU_TYPE_ARM64,
        };
    }

    fn cpuSubtype(self: *const MachOWriter) i32 {
        return switch (self.target_arch) {
            .x86_64 => CPU_SUBTYPE_X86_64_ALL,
            .aarch64 => CPU_SUBTYPE_ARM64_ALL,
        };
    }

    pub fn write(self: *MachOWriter, path: []const u8) !void {
        try self.writeWithEntryPoint(path, 0);
    }

    pub fn writeWithEntryPoint(self: *MachOWriter, path: []const u8, entry_offset: u64) !void {
        const io_val = self.io orelse return error.FileSystemAccessDenied;
        const page_size = self.pageSize();
        const text_vaddr: u64 = 0x100000000 + page_size;
        self.entry_point = text_vaddr + entry_offset;

        // 1. Build dyld bind opcodes if dynamic libSystem imports were requested.
        var bind_bytes = std.ArrayList(u8).empty;
        defer bind_bytes.deinit(self.allocator);
        if (self.imports.len > 0) {
            // Segment indices: 0=__PAGEZERO, 1=__TEXT, 2=__DATA, 3=__LINKEDIT.
            try bind_bytes.append(self.allocator, 0x11); // BIND_OPCODE_SET_DYLIB_ORDINAL_IMM | 1 (libSystem)
            try bind_bytes.append(self.allocator, 0x51); // BIND_OPCODE_SET_TYPE_IMM | BIND_TYPE_POINTER
            try bind_bytes.append(self.allocator, 0x72); // BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB | 2 (__DATA)
            try bind_bytes.append(self.allocator, 0x00); // offset = 0
            for (self.imports) |sym| {
                try bind_bytes.append(self.allocator, 0x40); // BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM | 0
                try bind_bytes.appendSlice(self.allocator, sym);
                try bind_bytes.append(self.allocator, 0x00);
                try bind_bytes.append(self.allocator, 0x90); // BIND_OPCODE_DO_BIND (advances offset by 8)
            }
            try bind_bytes.append(self.allocator, 0x00); // BIND_OPCODE_DONE
            while (bind_bytes.items.len % 8 != 0) try bind_bytes.append(self.allocator, 0x00);
        }

        // 2. Build nlist_64 symbol table + string table for defined Home functions.
        var symtab_bytes = std.ArrayList(u8).empty;
        defer symtab_bytes.deinit(self.allocator);
        var strtab_bytes = std.ArrayList(u8).empty;
        defer strtab_bytes.deinit(self.allocator);
        try strtab_bytes.append(self.allocator, 0);

        for (self.symbols) |sym| {
            const strx: u32 = @intCast(strtab_bytes.items.len);
            if (sym.name.len == 0 or sym.name[0] != '_') {
                try strtab_bytes.append(self.allocator, '_');
            }
            try strtab_bytes.appendSlice(self.allocator, sym.name);
            try strtab_bytes.append(self.allocator, 0);
            // nlist_64: n_strx(4), n_type(1)=N_SECT|N_EXT(0x0F), n_sect(1)=1(__text), n_desc(2)=0, n_value(8)
            var nl: [16]u8 = @splat(0);
            std.mem.writeInt(u32, nl[0..4], strx, .little);
            nl[4] = 0x0F; // N_SECT | N_EXT
            nl[5] = 1; // section 1 (__TEXT,__text)
            std.mem.writeInt(u64, nl[8..16], text_vaddr + sym.code_offset, .little);
            try symtab_bytes.appendSlice(self.allocator, &nl);
        }
        while (strtab_bytes.items.len % 8 != 0) try strtab_bytes.append(self.allocator, 0);

        // 3. Emit DWARF v4 debug sections when symbols or line entries exist.
        const has_dwarf = self.line_entries.len > 0 or self.symbols.len > 0;
        const min_inst_len: u8 = if (self.target_arch == .aarch64) 4 else 1;
        var dwarf_secs: ?dwarf.DwarfSections = if (has_dwarf)
            try dwarf.emitDwarfV4(
                self.allocator,
                self.source_file,
                self.comp_dir,
                text_vaddr,
                self.code.len,
                min_inst_len,
                self.line_entries,
                self.symbols,
            )
        else
            null;
        defer if (dwarf_secs) |*ds| ds.deinit(self.allocator);

        const got_size: u64 = @as(u64, self.imports.len) * 8;
        const total_data_len: u64 = got_size + self.data.len;
        const has_data = total_data_len > 0;
        const has_dyld_info = self.imports.len > 0;

        const code_size_aligned = std.mem.alignForward(u64, @max(self.code.len, 1), page_size);
        const data_size_aligned = if (has_data)
            std.mem.alignForward(u64, total_data_len, page_size)
        else
            0;

        const text_file_offset: u64 = page_size;
        const data_file_offset: u64 = text_file_offset + code_size_aligned;

        // __DWARF non-loadable segment (vmsize=0) sits cleanly between __DATA and __LINKEDIT
        // so __LINKEDIT remains the final segment (as required by macOS dyld/codesign).
        const dwarf_file_offset: u64 = data_file_offset + data_size_aligned;
        var dwarf_total_size: u64 = 0;
        var dwarf_size_aligned: u64 = 0;
        if (dwarf_secs) |ds| {
            dwarf_total_size = ds.debug_line.len + ds.debug_abbrev.len + ds.debug_info.len;
            dwarf_size_aligned = std.mem.alignForward(u64, @max(dwarf_total_size, 1), page_size);
        }

        const linkedit_offset: u64 = dwarf_file_offset + dwarf_size_aligned;
        const symoff: u64 = linkedit_offset + bind_bytes.items.len;
        const stroff: u64 = symoff + symtab_bytes.items.len;
        const linkedit_filesize: u64 = bind_bytes.items.len + symtab_bytes.items.len + strtab_bytes.items.len;

        const file = try Io.Dir.cwd().createFile(io_val, path, .{});
        defer file.close(io_val);

        // Header + load commands
        try self.writeMachHeader(io_val, file, has_data, has_dyld_info, has_dwarf);
        try self.writePageZeroSegment(io_val, file);
        try self.writeTextSegment(io_val, file, code_size_aligned);
        if (has_data) {
            try self.writeDataSegment(io_val, file, data_file_offset, data_size_aligned);
        }
        if (dwarf_secs) |ds| {
            try self.writeDwarfSegment(io_val, file, dwarf_file_offset, dwarf_total_size, ds);
        }
        try self.writeLinkedItSegment(io_val, file, linkedit_offset, linkedit_filesize);
        if (has_dyld_info) {
            try self.writeDyldInfoCommand(io_val, file, @intCast(linkedit_offset), @intCast(bind_bytes.items.len));
        }
        try self.writeLoadDylinker(io_val, file);
        try self.writeMainCommand(io_val, file, entry_offset);
        try self.writeLoadDylib(io_val, file);
        try self.writeSymtabCommand(io_val, file, symoff, @intCast(self.symbols.len), stroff, @intCast(strtab_bytes.items.len));
        try self.writeDysymtabCommand(io_val, file, @intCast(self.symbols.len));

        // Write __TEXT
        try file.writePositionalAll(io_val, self.code, text_file_offset);
        const text_pad = code_size_aligned - self.code.len;
        if (text_pad > 0) {
            const padding = try self.allocator.alloc(u8, text_pad);
            defer self.allocator.free(padding);
            @memset(padding, 0);
            try file.writePositionalAll(io_val, padding, text_file_offset + self.code.len);
        }

        // Write __DATA (zero-initialized GOT + data + padding)
        if (has_data) {
            const data_buf = try self.allocator.alloc(u8, data_size_aligned);
            defer self.allocator.free(data_buf);
            @memset(data_buf, 0);
            if (self.data.len > 0) {
                @memcpy(data_buf[got_size .. got_size + self.data.len], self.data);
            }
            try file.writePositionalAll(io_val, data_buf, data_file_offset);
        }

        // Write __DWARF sections
        if (dwarf_secs) |ds| {
            var pos = dwarf_file_offset;
            try file.writePositionalAll(io_val, ds.debug_line, pos);
            pos += ds.debug_line.len;
            try file.writePositionalAll(io_val, ds.debug_abbrev, pos);
            pos += ds.debug_abbrev.len;
            try file.writePositionalAll(io_val, ds.debug_info, pos);
            pos += ds.debug_info.len;
            const dpad = dwarf_size_aligned - dwarf_total_size;
            if (dpad > 0) {
                const padding = try self.allocator.alloc(u8, dpad);
                defer self.allocator.free(padding);
                @memset(padding, 0);
                try file.writePositionalAll(io_val, padding, pos);
            }
        }

        // Write __LINKEDIT (bind opcodes + nlist_64 symtab + strtab)
        if (bind_bytes.items.len > 0) {
            try file.writePositionalAll(io_val, bind_bytes.items, linkedit_offset);
        }
        if (symtab_bytes.items.len > 0) {
            try file.writePositionalAll(io_val, symtab_bytes.items, symoff);
        }
        try file.writePositionalAll(io_val, strtab_bytes.items, stroff);

        // Windows files have no executable bit to set.
        if (comptime Io.File.Permissions.has_executable_bit)
            try file.setPermissions(io_val, Io.File.Permissions.fromMode(0o755));
    }

    /// Write a relocatable 64-bit Mach-O object file (`MH_OBJECT`) linkable directly
    /// with Apple `cc` / `ld` (e.g., `cc home_obj.o driver.c -o app`).
    pub fn writeObject(self: *MachOWriter, path: []const u8, relocs: []const ObjectReloc) !void {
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

        // Build nlist_64 table: deduplicated defined symbols first, then undefined external symbols.
        // Map normalized symbol names (with leading `_`) to their nlist index in O(1).
        var strtab = std.ArrayList(u8).empty;
        defer strtab.deinit(self.allocator);
        try strtab.append(self.allocator, 0);

        var symtab = std.ArrayList(u8).empty;
        defer symtab.deinit(self.allocator);

        var sym_index = std.StringHashMap(u32).init(self.allocator);
        defer sym_index.deinit();
        var owned_sym_keys = std.ArrayList([]u8).empty;
        defer {
            for (owned_sym_keys.items) |k| self.allocator.free(k);
            owned_sym_keys.deinit(self.allocator);
        }

        var defined_count: u32 = 0;
        for (self.symbols) |sym| {
            const mangled = if (sym.name.len > 0 and sym.name[0] == '_')
                try self.allocator.dupe(u8, sym.name)
            else
                try std.fmt.allocPrint(self.allocator, "_{s}", .{sym.name});
            if (sym_index.contains(mangled)) {
                self.allocator.free(mangled);
                continue;
            }
            try owned_sym_keys.append(self.allocator, mangled);
            try sym_index.put(mangled, defined_count);

            const strx: u32 = @intCast(strtab.items.len);
            try strtab.appendSlice(self.allocator, mangled);
            try strtab.append(self.allocator, 0);

            var nl: [16]u8 = @splat(0);
            std.mem.writeInt(u32, nl[0..4], strx, .little);
            nl[4] = 0x0F; // N_SECT | N_EXT
            nl[5] = 1; // section 1 (__TEXT,__text)
            std.mem.writeInt(u64, nl[8..16], sym.code_offset, .little);
            try symtab.appendSlice(self.allocator, &nl);
            defined_count += 1;
        }

        const has_data = self.data.len > 0;
        const nsects: u32 = if (has_data) 5 else 4;
        const seg_cmd_size: u32 = 72 + nsects * 80;
        const build_ver_size: u32 = 24;
        const symtab_cmd_size: u32 = 24;
        const total_cmds_size: u32 = seg_cmd_size + build_ver_size + symtab_cmd_size;

        const text_off: u64 = std.mem.alignForward(u64, 32 + total_cmds_size, 16);
        const dbg_line_off: u64 = std.mem.alignForward(u64, text_off + self.code.len, 8);
        const dbg_abbrev_off: u64 = dbg_line_off + dwarf_secs.debug_line.len;
        const dbg_info_off: u64 = dbg_abbrev_off + dwarf_secs.debug_abbrev.len;
        const data_off: u64 = std.mem.alignForward(u64, dbg_info_off + dwarf_secs.debug_info.len, 8);
        const seg_file_end: u64 = if (has_data) data_off + self.data.len else dbg_info_off + dwarf_secs.debug_info.len;

        if (has_data and !sym_index.contains("___home_data_base")) {
            try sym_index.put("___home_data_base", defined_count);
            const strx: u32 = @intCast(strtab.items.len);
            try strtab.appendSlice(self.allocator, "___home_data_base");
            try strtab.append(self.allocator, 0);
            var nl: [16]u8 = @splat(0);
            std.mem.writeInt(u32, nl[0..4], strx, .little);
            nl[4] = 0x0F; // N_SECT | N_EXT
            nl[5] = 5; // section 5 (__DATA,__data)
            std.mem.writeInt(u64, nl[8..16], data_off - text_off, .little);
            try symtab.appendSlice(self.allocator, &nl);
            defined_count += 1;
        }

        var ext_count: u32 = 0;
        for (relocs) |r| {
            if (sym_index.contains(r.symbol)) continue;
            const idx = defined_count + ext_count;
            try sym_index.put(r.symbol, idx);

            const strx: u32 = @intCast(strtab.items.len);
            try strtab.appendSlice(self.allocator, r.symbol);
            try strtab.append(self.allocator, 0);

            var nl: [16]u8 = @splat(0);
            std.mem.writeInt(u32, nl[0..4], strx, .little);
            nl[4] = 0x01; // N_UNDF | N_EXT
            nl[5] = 0; // NO_SECT
            try symtab.appendSlice(self.allocator, &nl);
            ext_count += 1;
        }
        while (strtab.items.len % 8 != 0) try strtab.append(self.allocator, 0);

        // Build 8-byte Mach-O relocation_info entries for `__text` in O(1) per relocation.
        var reloc_bytes = std.ArrayList(u8).empty;
        defer reloc_bytes.deinit(self.allocator);
        const default_reloc_type: u32 = 2; // ARM64_RELOC_BRANCH26 (2) on arm64, X86_64_RELOC_BRANCH (2) on x86_64
        for (relocs) |r| {
            const sym_idx: u32 = sym_index.get(r.symbol) orelse 0;
            const r_type: u32 = r.r_type orelse default_reloc_type;
            var re: [8]u8 = @splat(0);
            std.mem.writeInt(u32, re[0..4], r.code_offset, .little);
            // bitfields: r_symbolnum:24 | r_pcrel:1(bit24) | r_length:2(bits25..26 = 2 -> 4 bytes) | r_extern:1(bit27) | r_type:4(bits28..31)
            const word1: u32 = (sym_idx & 0x00FFFFFF) | (1 << 24) | (2 << 25) | (1 << 27) | (r_type << 28);
            std.mem.writeInt(u32, re[4..8], word1, .little);
            try reloc_bytes.appendSlice(self.allocator, &re);
        }

        const reloff: u64 = std.mem.alignForward(u64, seg_file_end, 8);
        const symoff: u64 = std.mem.alignForward(u64, reloff + reloc_bytes.items.len, 8);
        const stroff: u64 = symoff + symtab.items.len;

        const file = try Io.Dir.cwd().createFile(io_val, path, .{});
        defer file.close(io_val);

        // 1. Mach-O 64-bit header (MH_OBJECT)
        var hdr: [32]u8 = @splat(0);
        std.mem.writeInt(u32, hdr[0..4], MH_MAGIC_64, .little);
        std.mem.writeInt(i32, hdr[4..8], self.cpuType(), .little);
        std.mem.writeInt(i32, hdr[8..12], self.cpuSubtype(), .little);
        std.mem.writeInt(u32, hdr[12..16], MH_OBJECT, .little);
        std.mem.writeInt(u32, hdr[16..20], 3, .little); // SEGMENT_64 + BUILD_VERSION + SYMTAB
        std.mem.writeInt(u32, hdr[20..24], total_cmds_size, .little);
        const obj_flags: u32 = if (self.subsections_via_symbols or defined_count <= 1) MH_SUBSECTIONS_VIA_SYMBOLS else 0;
        std.mem.writeInt(u32, hdr[24..28], obj_flags, .little);
        try file.writeStreamingAll(io_val, &hdr);

        // 2. LC_SEGMENT_64 (unnamed segment covering __text + __DWARF)
        var seg: [72]u8 = @splat(0);
        std.mem.writeInt(u32, seg[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, seg[4..8], seg_cmd_size, .little);
        std.mem.writeInt(u64, seg[24..32], 0, .little); // vmaddr
        std.mem.writeInt(u64, seg[32..40], seg_file_end - text_off, .little); // vmsize
        std.mem.writeInt(u64, seg[40..48], text_off, .little); // fileoff
        std.mem.writeInt(u64, seg[48..56], seg_file_end - text_off, .little); // filesize
        std.mem.writeInt(i32, seg[56..60], @intCast(VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE), .little);
        std.mem.writeInt(i32, seg[60..64], @intCast(VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE), .little);
        std.mem.writeInt(u32, seg[64..68], nsects, .little);
        try file.writeStreamingAll(io_val, &seg);

        // Section 1: __TEXT,__text
        var s_text = makeMachoSection(
            "__text",
            "__TEXT",
            0,
            self.code.len,
            @intCast(text_off),
            4,
            if (relocs.len > 0) @intCast(reloff) else 0,
            @intCast(relocs.len),
            S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS,
        );
        try file.writeStreamingAll(io_val, &s_text);

        // Sections 2..4: __DWARF
        var s_line = makeMachoSection("__debug_line", "__DWARF", dbg_line_off - text_off, dwarf_secs.debug_line.len, @intCast(dbg_line_off), 0, 0, 0, S_ATTR_DEBUG);
        var s_abbr = makeMachoSection("__debug_abbrev", "__DWARF", dbg_abbrev_off - text_off, dwarf_secs.debug_abbrev.len, @intCast(dbg_abbrev_off), 0, 0, 0, S_ATTR_DEBUG);
        var s_info = makeMachoSection("__debug_info", "__DWARF", dbg_info_off - text_off, dwarf_secs.debug_info.len, @intCast(dbg_info_off), 0, 0, 0, S_ATTR_DEBUG);
        try file.writeStreamingAll(io_val, &s_line);
        try file.writeStreamingAll(io_val, &s_abbr);
        try file.writeStreamingAll(io_val, &s_info);
        if (has_data) {
            var s_data = makeMachoSection("__data", "__DATA", data_off - text_off, self.data.len, @intCast(data_off), 3, 0, 0, 0);
            try file.writeStreamingAll(io_val, &s_data);
        }

        // 3. LC_BUILD_VERSION (PLATFORM_MACOS = 1, minos = 14.0.0, sdk = 14.0.0)
        var bv: [24]u8 = @splat(0);
        std.mem.writeInt(u32, bv[0..4], LC_BUILD_VERSION, .little);
        std.mem.writeInt(u32, bv[4..8], 24, .little);
        std.mem.writeInt(u32, bv[8..12], 1, .little); // PLATFORM_MACOS
        std.mem.writeInt(u32, bv[12..16], 0x000E0000, .little); // 14.0.0
        std.mem.writeInt(u32, bv[16..20], 0x000E0000, .little); // 14.0.0
        try file.writeStreamingAll(io_val, &bv);

        // 4. LC_SYMTAB
        const total_syms: u32 = defined_count + ext_count;
        try self.writeSymtabCommand(io_val, file, symoff, total_syms, stroff, @intCast(strtab.items.len));

        // Write section payloads + relocations + symtab + strtab
        try file.writePositionalAll(io_val, self.code, text_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_line, dbg_line_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_abbrev, dbg_abbrev_off);
        try file.writePositionalAll(io_val, dwarf_secs.debug_info, dbg_info_off);
        if (has_data) try file.writePositionalAll(io_val, self.data, data_off);
        if (reloc_bytes.items.len > 0) try file.writePositionalAll(io_val, reloc_bytes.items, reloff);
        if (symtab.items.len > 0) try file.writePositionalAll(io_val, symtab.items, symoff);
        try file.writePositionalAll(io_val, strtab.items, stroff);
    }

    fn makeMachoSection(
        sectname: []const u8,
        segname: []const u8,
        addr: u64,
        size: u64,
        offset: u32,
        align_pow2: u32,
        reloff: u32,
        nreloc: u32,
        flags: u32,
    ) [80]u8 {
        var s: [80]u8 = @splat(0);
        @memcpy(s[0..sectname.len], sectname);
        @memcpy(s[16 .. 16 + segname.len], segname);
        std.mem.writeInt(u64, s[32..40], addr, .little);
        std.mem.writeInt(u64, s[40..48], size, .little);
        std.mem.writeInt(u32, s[48..52], offset, .little);
        std.mem.writeInt(u32, s[52..56], align_pow2, .little);
        std.mem.writeInt(u32, s[56..60], reloff, .little);
        std.mem.writeInt(u32, s[60..64], nreloc, .little);
        std.mem.writeInt(u32, s[64..68], flags, .little);
        return s;
    }

    fn writeMachHeader(self: *MachOWriter, io_val: Io, file: Io.File, has_data: bool, has_dyld_info: bool, has_dwarf: bool) !void {
        var header: [32]u8 = @splat(0);
        std.mem.writeInt(u32, header[0..4], MH_MAGIC_64, .little);
        std.mem.writeInt(i32, header[4..8], self.cpuType(), .little);
        std.mem.writeInt(i32, header[8..12], self.cpuSubtype(), .little);
        std.mem.writeInt(u32, header[12..16], MH_EXECUTE, .little);

        var num_cmds: u32 = 8;
        if (has_data) num_cmds += 1;
        if (has_dyld_info) num_cmds += 1;
        if (has_dwarf) num_cmds += 1;
        std.mem.writeInt(u32, header[16..20], num_cmds, .little);

        const pagezero_size: u32 = 72;
        const text_segment_size: u32 = 152;
        const data_segment_size: u32 = 152;
        const dwarf_segment_size: u32 = 72 + 3 * 80; // __DWARF + 3 sections
        const linkedit_size: u32 = 72;
        const dyld_info_size: u32 = 48;
        const dylinker_cmd_size: u32 = 32;
        const main_cmd_size: u32 = 24;
        const dylib_cmd_size: u32 = 56;
        const symtab_size: u32 = 24;
        const dysymtab_size: u32 = 80;
        var total_cmd_size = pagezero_size + text_segment_size + linkedit_size +
            dylinker_cmd_size + main_cmd_size + dylib_cmd_size + symtab_size + dysymtab_size;
        if (has_data) total_cmd_size += data_segment_size;
        if (has_dyld_info) total_cmd_size += dyld_info_size;
        if (has_dwarf) total_cmd_size += dwarf_segment_size;
        std.mem.writeInt(u32, header[20..24], total_cmd_size, .little);

        // Emit PIE + DYLDLINK + TWOLEVEL on BOTH x86_64 and aarch64 (#796).
        const flags: u32 = MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL | MH_PIE;
        std.mem.writeInt(u32, header[24..28], flags, .little);

        try file.writeStreamingAll(io_val, &header);
    }

    fn writePageZeroSegment(self: *MachOWriter, io_val: Io, file: Io.File) !void {
        _ = self;
        var cmd: [72]u8 = @splat(0);
        std.mem.writeInt(u32, cmd[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, cmd[4..8], 72, .little);
        @memcpy(cmd[8..18], "__PAGEZERO");
        std.mem.writeInt(u64, cmd[32..40], 0x100000000, .little);
        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeTextSegment(self: *MachOWriter, io_val: Io, file: Io.File, code_size: u64) !void {
        const page_size = self.pageSize();
        var cmd: [152]u8 = @splat(0);
        std.mem.writeInt(u32, cmd[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, cmd[4..8], 152, .little);
        @memcpy(cmd[8..14], "__TEXT");
        std.mem.writeInt(u64, cmd[24..32], 0x100000000, .little);
        std.mem.writeInt(u64, cmd[32..40], code_size + page_size, .little);
        std.mem.writeInt(u64, cmd[48..56], code_size + page_size, .little);
        std.mem.writeInt(i32, cmd[56..60], @intCast(VM_PROT_READ | VM_PROT_EXECUTE), .little);
        std.mem.writeInt(i32, cmd[60..64], @intCast(VM_PROT_READ | VM_PROT_EXECUTE), .little);
        std.mem.writeInt(u32, cmd[64..68], 1, .little);

        const sec = makeMachoSection(
            "__text",
            "__TEXT",
            0x100000000 + page_size,
            code_size,
            @intCast(page_size),
            4,
            0,
            0,
            S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS,
        );
        @memcpy(cmd[72..152], &sec);
        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeDataSegment(self: *MachOWriter, io_val: Io, file: Io.File, file_offset: u64, data_size: u64) !void {
        _ = self;
        var cmd: [152]u8 = @splat(0);
        const data_vmaddr = 0x100000000 + file_offset;
        std.mem.writeInt(u32, cmd[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, cmd[4..8], 152, .little);
        @memcpy(cmd[8..14], "__DATA");
        std.mem.writeInt(u64, cmd[24..32], data_vmaddr, .little);
        std.mem.writeInt(u64, cmd[32..40], data_size, .little);
        std.mem.writeInt(u64, cmd[40..48], file_offset, .little);
        std.mem.writeInt(u64, cmd[48..56], data_size, .little);
        std.mem.writeInt(i32, cmd[56..60], @intCast(VM_PROT_READ | VM_PROT_WRITE), .little);
        std.mem.writeInt(i32, cmd[60..64], @intCast(VM_PROT_READ | VM_PROT_WRITE), .little);
        std.mem.writeInt(u32, cmd[64..68], 1, .little);

        const sec = makeMachoSection("__data", "__DATA", data_vmaddr, data_size, @intCast(file_offset), 3, 0, 0, 0);
        @memcpy(cmd[72..152], &sec);
        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeDwarfSegment(self: *MachOWriter, io_val: Io, file: Io.File, file_offset: u64, total_size: u64, ds: dwarf.DwarfSections) !void {
        const vmaddr = 0x100000000 + file_offset;
        const vmsize = std.mem.alignForward(u64, @max(total_size, 1), self.pageSize());
        var seg: [72]u8 = @splat(0);
        std.mem.writeInt(u32, seg[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, seg[4..8], 72 + 3 * 80, .little);
        @memcpy(seg[8..15], "__DWARF");
        std.mem.writeInt(u64, seg[24..32], vmaddr, .little);
        std.mem.writeInt(u64, seg[32..40], vmsize, .little);
        std.mem.writeInt(u64, seg[40..48], file_offset, .little);
        std.mem.writeInt(u64, seg[48..56], vmsize, .little);
        std.mem.writeInt(i32, seg[56..60], @intCast(VM_PROT_READ), .little);
        std.mem.writeInt(i32, seg[60..64], @intCast(VM_PROT_READ), .little);
        std.mem.writeInt(u32, seg[64..68], 3, .little);
        try file.writeStreamingAll(io_val, &seg);

        const off_line = file_offset;
        const off_abbr = off_line + ds.debug_line.len;
        const off_info = off_abbr + ds.debug_abbrev.len;
        const s1 = makeMachoSection("__debug_line", "__DWARF", 0x100000000 + off_line, ds.debug_line.len, @intCast(off_line), 0, 0, 0, S_ATTR_DEBUG);
        const s2 = makeMachoSection("__debug_abbrev", "__DWARF", 0x100000000 + off_abbr, ds.debug_abbrev.len, @intCast(off_abbr), 0, 0, 0, S_ATTR_DEBUG);
        const s3 = makeMachoSection("__debug_info", "__DWARF", 0x100000000 + off_info, ds.debug_info.len, @intCast(off_info), 0, 0, 0, S_ATTR_DEBUG);
        try file.writeStreamingAll(io_val, &s1);
        try file.writeStreamingAll(io_val, &s2);
        try file.writeStreamingAll(io_val, &s3);
    }

    fn writeLinkedItSegment(self: *MachOWriter, io_val: Io, file: Io.File, linkedit_offset: u64, filesize: u64) !void {
        var cmd: [72]u8 = @splat(0);
        const vmsize = std.mem.alignForward(u64, @max(filesize, 1), self.pageSize());
        std.mem.writeInt(u32, cmd[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, cmd[4..8], 72, .little);
        @memcpy(cmd[8..18], "__LINKEDIT");
        std.mem.writeInt(u64, cmd[24..32], 0x100000000 + linkedit_offset, .little);
        std.mem.writeInt(u64, cmd[32..40], vmsize, .little);
        std.mem.writeInt(u64, cmd[40..48], linkedit_offset, .little);
        std.mem.writeInt(u64, cmd[48..56], filesize, .little);
        std.mem.writeInt(i32, cmd[56..60], @intCast(VM_PROT_READ), .little);
        std.mem.writeInt(i32, cmd[60..64], @intCast(VM_PROT_READ), .little);
        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeDyldInfoCommand(self: *MachOWriter, io_val: Io, file: Io.File, bind_off: u32, bind_size: u32) !void {
        _ = self;
        var cmd: [48]u8 = @splat(0);
        std.mem.writeInt(u32, cmd[0..4], LC_DYLD_INFO_ONLY, .little);
        std.mem.writeInt(u32, cmd[4..8], 48, .little);
        std.mem.writeInt(u32, cmd[16..20], bind_off, .little);
        std.mem.writeInt(u32, cmd[20..24], bind_size, .little);
        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeLoadDylinker(self: *MachOWriter, io_val: Io, file: Io.File) !void {
        _ = self;
        var cmd: [32]u8 = @splat(0);
        std.mem.writeInt(u32, cmd[0..4], LC_LOAD_DYLINKER, .little);
        std.mem.writeInt(u32, cmd[4..8], 32, .little);
        std.mem.writeInt(u32, cmd[8..12], 12, .little);
        const path = "/usr/lib/dyld";
        @memcpy(cmd[12 .. 12 + path.len], path);
        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeMainCommand(self: *MachOWriter, io_val: Io, file: Io.File, entry_offset: u64) !void {
        var cmd: [24]u8 = @splat(0);
        std.mem.writeInt(u32, cmd[0..4], LC_MAIN, .little);
        std.mem.writeInt(u32, cmd[4..8], 24, .little);
        std.mem.writeInt(u64, cmd[8..16], self.pageSize() + entry_offset, .little);
        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeLoadDylib(self: *MachOWriter, io_val: Io, file: Io.File) !void {
        _ = self;
        var cmd: [56]u8 = @splat(0);
        std.mem.writeInt(u32, cmd[0..4], LC_LOAD_DYLIB, .little);
        std.mem.writeInt(u32, cmd[4..8], 56, .little);
        std.mem.writeInt(u32, cmd[8..12], 24, .little);
        std.mem.writeInt(u32, cmd[12..16], 0x00010000, .little);
        std.mem.writeInt(u32, cmd[16..20], 0x00010000, .little);
        std.mem.writeInt(u32, cmd[20..24], 0x00010000, .little);
        const dylib_path = "/usr/lib/libSystem.B.dylib";
        @memcpy(cmd[24 .. 24 + dylib_path.len], dylib_path);
        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeSymtabCommand(self: *MachOWriter, io_val: Io, file: Io.File, symoff: u64, nsyms: u32, stroff: u64, strsize: u32) !void {
        _ = self;
        var cmd: [24]u8 = @splat(0);
        std.mem.writeInt(u32, cmd[0..4], LC_SYMTAB, .little);
        std.mem.writeInt(u32, cmd[4..8], 24, .little);
        std.mem.writeInt(u32, cmd[8..12], @intCast(symoff), .little);
        std.mem.writeInt(u32, cmd[12..16], nsyms, .little);
        std.mem.writeInt(u32, cmd[16..20], @intCast(stroff), .little);
        std.mem.writeInt(u32, cmd[20..24], strsize, .little);
        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeDysymtabCommand(self: *MachOWriter, io_val: Io, file: Io.File, nextdefsym: u32) !void {
        _ = self;
        var cmd: [80]u8 = @splat(0);
        std.mem.writeInt(u32, cmd[0..4], LC_DYSYMTAB, .little);
        std.mem.writeInt(u32, cmd[4..8], 80, .little);
        std.mem.writeInt(u32, cmd[16..20], 0, .little); // iextdefsym
        std.mem.writeInt(u32, cmd[20..24], nextdefsym, .little); // nextdefsym
        std.mem.writeInt(u32, cmd[24..28], nextdefsym, .little); // iundefsym
        std.mem.writeInt(u32, cmd[28..32], 0, .little); // nundefsym
        try file.writeStreamingAll(io_val, &cmd);
    }
};

test "MachOWriter Wave 12A: MH_SUBSECTIONS_VIA_SYMBOLS and deduplicated O(1) relocations" {
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const out_path = try std.fs.path.join(testing.allocator, &.{ directory, "home_test_macho_w12a.o" });
    defer testing.allocator.free(out_path);

    const code = [_]u8{ 0xC0, 0x03, 0x5F, 0xD6, 0xC0, 0x03, 0x5F, 0xD6 };
    const syms = [_]dwarf.FuncSymbol{
        .{ .name = "main", .code_offset = 0, .code_size = 4, .decl_line = 1 },
        .{ .name = "main", .code_offset = 0, .code_size = 4, .decl_line = 1 }, // duplicate ignored
        .{ .name = "helper", .code_offset = 4, .code_size = 4, .decl_line = 2 },
    };
    const relocs = [_]MachOWriter.ObjectReloc{
        .{ .code_offset = 0, .symbol = "_ext_fn" },
        .{ .code_offset = 4, .symbol = "_helper" }, // defined locally — no duplicate N_UNDF
    };

    var writer = MachOWriter.initArm64(testing.allocator, &code, &.{});
    writer.io = io;
    writer.symbols = &syms;
    writer.subsections_via_symbols = true;
    try writer.writeObject(out_path, &relocs);

    const bytes = try Io.Dir.cwd().readFileAlloc(io, out_path, testing.allocator, std.Io.Limit.limited(64 * 1024));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(u32, 0xfeedfacf), std.mem.readInt(u32, bytes[0..4], .little));
    const flags = std.mem.readInt(u32, bytes[24..28], .little);
    try testing.expect((flags & 0x2000) != 0); // MH_SUBSECTIONS_VIA_SYMBOLS
}
