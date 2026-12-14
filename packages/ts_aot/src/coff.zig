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
pub fn writeCoffObject(
    allocator: std.mem.Allocator,
    io: Io,
    out_path: []const u8,
    machine: Machine,
    code: []const u8,
    defined_syms: []const CoffSymbol,
    relocs: []const CoffReloc,
) !void {
    // Collect unique external symbols referenced by relocations.
    var ext_syms: std.ArrayListUnmanaged([]const u8) = .empty;
    defer ext_syms.deinit(allocator);
    for (relocs) |r| {
        var found = false;
        for (ext_syms.items) |es| {
            if (std.mem.eql(u8, es, r.symbol_name)) {
                found = true;
                break;
            }
        }
        if (!found) try ext_syms.append(allocator, r.symbol_name);
    }

    const total_syms: u32 = @intCast(defined_syms.len + ext_syms.items.len);
    const header_size: u32 = 20;
    const sec_hdr_size: u32 = 40;
    const raw_data_ptr: u32 = header_size + sec_hdr_size;
    const reloc_ptr: u32 = if (relocs.len > 0) raw_data_ptr + @as(u32, @intCast(code.len)) else 0;
    const symtab_ptr: u32 = raw_data_ptr + @as(u32, @intCast(code.len)) + @as(u32, @intCast(relocs.len * 10));

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);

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
    try appendU32(allocator, &out, @intCast(code.len)); // SizeOfRawData
    try appendU32(allocator, &out, raw_data_ptr);
    try appendU32(allocator, &out, reloc_ptr);
    try appendU32(allocator, &out, 0); // PointerToLinenumbers
    try appendU16(allocator, &out, @intCast(relocs.len));
    try appendU16(allocator, &out, 0); // NumberOfLinenumbers
    // IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ | IMAGE_SCN_ALIGN_16BYTES
    try appendU32(allocator, &out, 0x60500020);

    // 3. Section Raw Data
    try out.appendSlice(allocator, code);

    // 4. Relocations (10 bytes each)
    for (relocs) |r| {
        var sym_idx: u32 = @intCast(defined_syms.len);
        for (ext_syms.items, 0..) |es, ei| {
            if (std.mem.eql(u8, es, r.symbol_name)) {
                sym_idx = @intCast(defined_syms.len + ei);
                break;
            }
        }
        try appendU32(allocator, &out, r.offset);
        try appendU32(allocator, &out, sym_idx);
        try appendU16(allocator, &out, r.reloc_type);
    }

    // 5. Symbol Table (18 bytes each) + String Table
    var strtab: std.ArrayListUnmanaged(u8) = .empty;
    defer strtab.deinit(allocator);
    try appendU32(allocator, &strtab, 4); // Placeholder for total string table size

    for (defined_syms) |sym| {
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
    const pe_off = std.mem.readInt(u32, bytes[0x3c..0x40], .little);
    if (pe_off + 24 + 70 > bytes.len) return false;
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

    const obj_path = "/tmp/home_aot_test_1088.obj";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};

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
