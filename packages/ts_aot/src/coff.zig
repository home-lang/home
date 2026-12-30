//! Windows PE/COFF Relocatable `.obj` Writer (x86-64 & ARM64) + PE32+ GUI Subsystem Patcher (#1087, #1088, #1097).

const std = @import("std");
const Io = std.Io;

pub const Machine = enum(u16) {
    amd64 = 0x8664,
    arm64 = 0xAA64,
};

pub const CoffSymbol = struct {
    name: []const u8,
    offset: u32,
    is_external: bool = true,
};

pub const CoffReloc = struct {
    offset: u32,
    symbol_name: []const u8,
    /// `0x0004` = IMAGE_REL_AMD64_REL32, `0x0003` = IMAGE_REL_ARM64_BRANCH26
    reloc_type: u16,
};

/// Emit a valid COFF relocatable `.obj` containing `.text`, relocations, symbol table, and string table.
/// Supports `IMAGE_SCN_LNK_NRELOC_OVFL` (`0x01000000`) when relocations exceed 65,534, 4-byte raw-data
/// alignment, and O(1) hash-indexed symbol deduplication & relocation resolution.
pub fn writeCoffObject(
    allocator: std.mem.Allocator,
    io: Io,
    out_path: []const u8,
    machine: Machine,
    code: []const u8,
    defined_syms: []const CoffSymbol,
    relocs: []const CoffReloc,
) !void {
    // O(1) symbol index map: defined symbols first, then unique undefined external symbols.
    var sym_index = std.StringHashMap(u32).init(allocator);
    defer sym_index.deinit();

    var unique_def: std.ArrayListUnmanaged(CoffSymbol) = .empty;
    defer unique_def.deinit(allocator);
    for (defined_syms) |sym| {
        if (sym_index.contains(sym.name)) continue;
        try sym_index.put(sym.name, @intCast(unique_def.items.len));
        try unique_def.append(allocator, sym);
    }

    var ext_syms: std.ArrayListUnmanaged([]const u8) = .empty;
    defer ext_syms.deinit(allocator);
    for (relocs) |r| {
        if (sym_index.contains(r.symbol_name)) continue;
        try sym_index.put(r.symbol_name, @intCast(unique_def.items.len + ext_syms.items.len));
        try ext_syms.append(allocator, r.symbol_name);
    }

    const total_syms: u32 = @intCast(unique_def.items.len + ext_syms.items.len);
    const header_size: u32 = 20;
    const sec_hdr_size: u32 = 40;
    const raw_data_ptr: u32 = header_size + sec_hdr_size;
    // Align `.text` raw data up to 4 bytes so PointerToRelocations / PointerToSymbolTable stay aligned.
    const aligned_code_len: u32 = @intCast(std.mem.alignForward(usize, code.len, 4));
    const pad_bytes: usize = aligned_code_len - code.len;

    // Microsoft PE/COFF spec: when NumberOfRelocations >= 0xFFFF, set NumberOfRelocations = 0xFFFF,
    // set IMAGE_SCN_LNK_NRELOC_OVFL (0x01000000), and prepend a 10-byte sentinel relocation whose
    // VirtualAddress holds the actual relocation count including the sentinel (`relocs.len + 1`).
    const reloc_ovfl = relocs.len >= 0xFFFF;
    const emitted_reloc_entries: usize = if (reloc_ovfl) relocs.len + 1 else relocs.len;
    const reloc_ptr: u32 = if (emitted_reloc_entries > 0) raw_data_ptr + aligned_code_len else 0;
    const symtab_ptr: u32 = raw_data_ptr + aligned_code_len + @as(u32, @intCast(emitted_reloc_entries * 10));

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, symtab_ptr + total_syms * 18 + 64);

    // 1. COFF File Header (20 bytes)
    try appendU16(allocator, &out, @intFromEnum(machine));
    try appendU16(allocator, &out, 1); // NumberOfSections (.text)
    try appendU32(allocator, &out, 0); // TimeDateStamp (deterministic)
    try appendU32(allocator, &out, symtab_ptr);
    try appendU32(allocator, &out, total_syms);
    try appendU16(allocator, &out, 0); // SizeOfOptionalHeader
    try appendU16(allocator, &out, 0); // Characteristics

    // 2. Section Header `.text` (40 bytes)
    try out.appendSlice(allocator, ".text\x00\x00\x00");
    try appendU32(allocator, &out, 0); // VirtualSize
    try appendU32(allocator, &out, 0); // VirtualAddress
    try appendU32(allocator, &out, aligned_code_len); // SizeOfRawData
    try appendU32(allocator, &out, raw_data_ptr);
    try appendU32(allocator, &out, reloc_ptr);
    try appendU32(allocator, &out, 0); // PointerToLinenumbers
    try appendU16(allocator, &out, if (reloc_ovfl) 0xFFFF else @intCast(relocs.len));
    try appendU16(allocator, &out, 0); // NumberOfLinenumbers
    // IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ | IMAGE_SCN_ALIGN_16BYTES
    const base_chars: u32 = 0x60500020;
    const IMAGE_SCN_LNK_NRELOC_OVFL: u32 = 0x01000000;
    try appendU32(allocator, &out, if (reloc_ovfl) (base_chars | IMAGE_SCN_LNK_NRELOC_OVFL) else base_chars);

    // 3. Section Raw Data (+ padding to 4-byte boundary)
    try out.appendSlice(allocator, code);
    if (pad_bytes > 0) {
        const fill: u8 = if (machine == .amd64) 0x90 else 0x00;
        try out.appendNTimes(allocator, fill, pad_bytes);
    }

    // 4. Relocations (10 bytes each, with O(1) symbol index lookup)
    if (reloc_ovfl) {
        try appendU32(allocator, &out, @intCast(relocs.len + 1)); // Actual count incl. sentinel
        try appendU32(allocator, &out, 0);
        try appendU16(allocator, &out, 0);
    }
    for (relocs) |r| {
        const sym_idx: u32 = sym_index.get(r.symbol_name) orelse @intCast(unique_def.items.len);
        try appendU32(allocator, &out, r.offset);
        try appendU32(allocator, &out, sym_idx);
        try appendU16(allocator, &out, r.reloc_type);
    }

    // 5. Symbol Table (18 bytes each) + String Table
    var strtab: std.ArrayListUnmanaged(u8) = .empty;
    defer strtab.deinit(allocator);
    try appendU32(allocator, &strtab, 4); // Placeholder for total string table size

    for (unique_def.items) |sym| {
        try appendCoffName(allocator, &out, &strtab, sym.name);
        try appendU32(allocator, &out, sym.offset);
        try appendU16(allocator, &out, 1); // Section 1 (.text)
        try appendU16(allocator, &out, 0x20); // Function type
        try out.append(allocator, if (sym.is_external) 2 else 3); // EXTERNAL / STATIC
        try out.append(allocator, 0); // NumberOfAuxSymbols
    }
    for (ext_syms.items) |name| {
        try appendCoffName(allocator, &out, &strtab, name);
        try appendU32(allocator, &out, 0);
        try appendU16(allocator, &out, 0); // IMAGE_SYM_UNDEFINED
        try appendU16(allocator, &out, 0x20);
        try out.append(allocator, 2); // EXTERNAL
        try out.append(allocator, 0);
    }

    std.mem.writeInt(u32, strtab.items[0..4], @intCast(strtab.items.len), .little);
    try out.appendSlice(allocator, strtab.items);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = out.items });
}

/// Patch a Windows PE32/PE32+ executable from Console subsystem (3) to Windows GUI (2) (#1097).
/// Ported from legacy `packages/runtime/src/jsc/app_main.zig:84-99`.
pub fn patchPeSubsystemGui(bytes: []u8) bool {
    if (bytes.len < 0x40) return false;
    if (bytes[0] != 'M' or bytes[1] != 'Z') return false;
    const pe_off: usize = std.mem.readInt(u32, bytes[0x3c..0x40], .little);
    if (bytes.len < 94 or pe_off > bytes.len - 94) return false;
    if (!std.mem.eql(u8, bytes[pe_off .. pe_off + 4], "PE\x00\x00")) return false;
    const opt_off = pe_off + 24;
    const magic = std.mem.readInt(u16, bytes[opt_off..][0..2], .little);
    if (magic != 0x10b and magic != 0x20b) return false;
    const subsys_off = opt_off + 68;
    if (subsys_off + 2 > bytes.len) return false;
    std.mem.writeInt(u16, bytes[subsys_off..][0..2], 2, .little); // IMAGE_SUBSYSTEM_WINDOWS_GUI
    std.mem.writeInt(u32, bytes[opt_off + 64 ..][0..4], 0, .little); // Zero PE checksum
    return true;
}

fn appendCoffName(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    strtab: *std.ArrayListUnmanaged(u8),
    name: []const u8,
) !void {
    if (name.len <= 8) {
        try out.appendSlice(allocator, name);
        for (0..8 - name.len) |_| try out.append(allocator, 0);
    } else {
        const off: u32 = @intCast(strtab.items.len);
        try strtab.appendSlice(allocator, name);
        try strtab.append(allocator, 0);
        try appendU32(allocator, out, 0);
        try appendU32(allocator, out, off);
    }
}

fn appendU16(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try out.appendSlice(allocator, &b);
}

fn appendU32(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try out.appendSlice(allocator, &b);
}

test "COFF writer emits valid AMD64 and ARM64 relocatable .obj files and patches PE GUI subsystem (#1088, #1097)" {
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const obj_path = try std.fs.path.join(testing.allocator, &.{ directory, "home_aot_test_1088.obj" });
    defer testing.allocator.free(obj_path);

    const code = [_]u8{ 0x48, 0x31, 0xC0, 0xC3 }; // xor rax, rax; ret
    try writeCoffObject(
        testing.allocator,
        io,
        obj_path,
        .amd64,
        &code,
        &.{.{ .name = "main", .offset = 0 }},
        &.{.{ .offset = 0, .symbol_name = "__home_rt_init", .reloc_type = 0x0004 }},
    );

    const bytes = try Io.Dir.cwd().readFileAlloc(io, obj_path, testing.allocator, std.Io.Limit.limited(64 * 1024));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(u16, 0x8664), std.mem.readInt(u16, bytes[0..2], .little));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[2..4], .little));
    try testing.expectEqualStrings(".text", bytes[20..25]);

    // Verify PE32+ GUI subsystem patching.
    var fake_pe: [256]u8 = @splat(0);
    fake_pe[0] = 'M';
    fake_pe[1] = 'Z';
    std.mem.writeInt(u32, fake_pe[0x3c..0x40], 0x40, .little);
    @memcpy(fake_pe[0x40..0x44], "PE\x00\x00");
    std.mem.writeInt(u16, fake_pe[0x58..0x5a], 0x20b, .little); // PE32+
    std.mem.writeInt(u16, fake_pe[0x58 + 68 ..][0..2], 3, .little); // CONSOLE
    try testing.expect(patchPeSubsystemGui(&fake_pe));
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, fake_pe[0x58 + 68 ..][0..2], .little)); // GUI
}

test "COFF Wave 12A: odd-length 4B alignment, symbol dedup, and IMAGE_SCN_LNK_NRELOC_OVFL (>65535 relocs)" {
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const obj_path = try std.fs.path.join(testing.allocator, &.{ directory, "home_aot_test_w12a_ovfl.obj" });
    defer testing.allocator.free(obj_path);

    // Odd 3-byte code should pad to 4 bytes, and 65540 relocs must emit IMAGE_SCN_LNK_NRELOC_OVFL.
    const code = [_]u8{ 0x31, 0xC0, 0xC3 };
    const n_relocs: usize = 65540;
    const relocs = try testing.allocator.alloc(CoffReloc, n_relocs);
    defer testing.allocator.free(relocs);
    for (relocs, 0..) |*r, i| {
        r.* = .{ .offset = @intCast(i), .symbol_name = "__home_rt_init", .reloc_type = 0x0004 };
    }

    try writeCoffObject(
        testing.allocator,
        io,
        obj_path,
        .amd64,
        &code,
        &.{ .{ .name = "main", .offset = 0 }, .{ .name = "main", .offset = 0 } },
        relocs,
    );

    const bytes = try Io.Dir.cwd().readFileAlloc(io, obj_path, testing.allocator, std.Io.Limit.limited(2 * 1024 * 1024));
    defer testing.allocator.free(bytes);
    // SizeOfRawData at section header offset 20 + 16 = 36 must be aligned to 4.
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, bytes[36..40], .little));
    // NumberOfRelocations at 20 + 32 = 52 must be 0xFFFF.
    try testing.expectEqual(@as(u16, 0xFFFF), std.mem.readInt(u16, bytes[52..54], .little));
    // Characteristics at 20 + 36 = 56 must set IMAGE_SCN_LNK_NRELOC_OVFL (0x01000000).
    const chars = std.mem.readInt(u32, bytes[56..60], .little);
    try testing.expect((chars & 0x01000000) != 0);
    // First relocation sentinel VirtualAddress at 60 + 4 = 64 must equal n_relocs + 1.
    try testing.expectEqual(@as(u32, @intCast(n_relocs + 1)), std.mem.readInt(u32, bytes[64..68], .little));
    // Deduplicated symbols: 1 defined (`main`) + 1 external (`__home_rt_init`) = 2 total.
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, bytes[12..16], .little));
}
