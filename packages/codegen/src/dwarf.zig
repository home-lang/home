// Home Programming Language - DWARF v4 Debug Info & Line Table Emitter
//
// Produces standards-compliant DWARF v4 sections (`__debug_line`, `__debug_info`,
// `__debug_abbrev`) for native Mach-O and ELF binaries and relocatable `.o` files,
// enabling `lldb`, `gdb`, and `dwarfdump` to resolve Home source files, functions,
// and exact source-line breakpoints.

const std = @import("std");

pub const LineEntry = struct {
    /// Byte offset from the start of `__text` / `.text`.
    address_offset: u64,
    /// 1-based source line number.
    line: u32,
};

pub const FuncSymbol = struct {
    /// Unmangled Home function name (e.g., "main", "add").
    name: []const u8,
    /// Byte offset from start of `__text` / `.text`.
    code_offset: u64,
    /// Byte length of the function body.
    code_size: u64,
    /// 1-based declaration line number.
    decl_line: u32 = 1,
};

pub const DwarfSections = struct {
    debug_line: []u8,
    debug_abbrev: []u8,
    debug_info: []u8,

    pub fn deinit(self: *DwarfSections, allocator: std.mem.Allocator) void {
        allocator.free(self.debug_line);
        allocator.free(self.debug_abbrev);
        allocator.free(self.debug_info);
    }
};

fn appendUleb128(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    var v = value;
    while (true) {
        var byte: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        try buf.append(allocator, byte);
        if (v == 0) break;
    }
}

fn appendSleb128(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, value: i64) !void {
    var v = value;
    while (true) {
        var byte: u8 = @intCast(@as(u64, @bitCast(v)) & 0x7F);
        v >>= 7;
        const done = (v == 0 and (byte & 0x40) == 0) or (v == -1 and (byte & 0x40) != 0);
        if (!done) byte |= 0x80;
        try buf.append(allocator, byte);
        if (done) break;
    }
}

fn appendU16(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u16) !void {
    try buf.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, v)));
}

fn appendU32(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u32) !void {
    try buf.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
}

fn appendU64(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u64) !void {
    try buf.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u64, v)));
}

/// Emit DWARF v4 `.debug_line`, `.debug_abbrev`, and `.debug_info` sections.
/// `text_base_addr` is the virtual address where `__text` begins (e.g. `0x100004000`
/// for Mach-O arm64 executable, `0x100001000` for Mach-O x86_64, `0x1000` for PIE ELF,
/// or `0x0` for relocatable `.o` objects).
pub fn emitDwarfV4(
    allocator: std.mem.Allocator,
    source_file: []const u8,
    comp_dir: []const u8,
    text_base_addr: u64,
    text_size: u64,
    min_inst_len: u8,
    line_entries: []const LineEntry,
    funcs: []const FuncSymbol,
) !DwarfSections {
    const debug_line = try emitDebugLine(allocator, source_file, text_base_addr, text_size, min_inst_len, line_entries);
    errdefer allocator.free(debug_line);

    const debug_abbrev = try emitDebugAbbrev(allocator);
    errdefer allocator.free(debug_abbrev);

    const debug_info = try emitDebugInfo(allocator, source_file, comp_dir, text_base_addr, text_size, funcs);
    errdefer allocator.free(debug_info);

    return .{
        .debug_line = debug_line,
        .debug_abbrev = debug_abbrev,
        .debug_info = debug_info,
    };
}

fn emitDebugLine(
    allocator: std.mem.Allocator,
    source_file: []const u8,
    text_base_addr: u64,
    text_size: u64,
    min_inst_len: u8,
    line_entries: []const LineEntry,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    // Reserve 4 bytes for unit_length (patched at end).
    try appendU32(&out, allocator, 0);
    const body_start = out.items.len;

    // DWARF v4 line number program header.
    try appendU16(&out, allocator, 4); // version = 4
    const header_len_pos = out.items.len;
    try appendU32(&out, allocator, 0); // header_length placeholder
    const header_body_start = out.items.len;

    try out.append(allocator, min_inst_len); // minimum_instruction_length
    try out.append(allocator, 1); // maximum_operations_per_instruction
    try out.append(allocator, 1); // default_is_stmt = true
    try out.append(allocator, @bitCast(@as(i8, -5))); // line_base = -5
    try out.append(allocator, 14); // line_range = 14
    try out.append(allocator, 13); // opcode_base = 13

    // Standard opcode lengths for opcodes 1..12.
    const std_opcode_lengths = [12]u8{ 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 };
    try out.appendSlice(allocator, &std_opcode_lengths);

    // Include directories (terminated by a single NUL byte).
    try out.append(allocator, 0);

    // File name table: entry 1 = source_file, dir_index=0, mtime=0, size=0.
    const file_name = if (source_file.len > 0) source_file else "main.home";
    try out.appendSlice(allocator, file_name);
    try out.append(allocator, 0);
    try appendUleb128(&out, allocator, 0); // dir index
    try appendUleb128(&out, allocator, 0); // mtime
    try appendUleb128(&out, allocator, 0); // file size
    try out.append(allocator, 0); // end of file name table

    const header_len: u32 = @intCast(out.items.len - header_body_start);
    @memcpy(out.items[header_len_pos .. header_len_pos + 4], &std.mem.toBytes(std.mem.nativeToLittle(u32, header_len)));

    // Line number program state machine.
    // DW_LNE_set_address (extended opcode 2, 8-byte address)
    try out.append(allocator, 0); // extended opcode marker
    try appendUleb128(&out, allocator, 9); // 1 byte opcode + 8 bytes addr
    try out.append(allocator, 2); // DW_LNE_set_address
    try appendU64(&out, allocator, text_base_addr);

    var cur_pc: u64 = 0;
    var cur_line: i64 = 1;
    const step: u64 = if (min_inst_len == 0) 1 else min_inst_len;

    if (line_entries.len == 0) {
        // Emit a default row at start of text on line 1.
        try out.append(allocator, 1); // DW_LNS_copy
    } else {
        // Sort a copy by ascending `address_offset` so out-of-order entries are never dropped.
        const sorted = try allocator.dupe(LineEntry, line_entries);
        defer allocator.free(sorted);
        std.mem.sort(LineEntry, sorted, {}, struct {
            fn lessThan(_: void, a: LineEntry, b: LineEntry) bool {
                return a.address_offset < b.address_offset;
            }
        }.lessThan);

        for (sorted) |entry| {
            const pc_delta = entry.address_offset - cur_pc;
            const target_line: i64 = if (entry.line == 0) 1 else @intCast(entry.line);
            const line_delta = target_line - cur_line;

            if (pc_delta > 0) {
                const scaled = pc_delta / step;
                if (scaled > 0) {
                    try out.append(allocator, 2); // DW_LNS_advance_pc
                    try appendUleb128(&out, allocator, scaled);
                }
                const rem = pc_delta % step;
                if (rem > 0) {
                    try out.append(allocator, 9); // DW_LNS_fixed_advance_pc
                    try appendU16(&out, allocator, @intCast(rem));
                }
                cur_pc = entry.address_offset;
            }
            if (line_delta != 0) {
                try out.append(allocator, 3); // DW_LNS_advance_line
                try appendSleb128(&out, allocator, line_delta);
                cur_line = target_line;
            }
            try out.append(allocator, 1); // DW_LNS_copy
        }
    }

    // Advance PC to exact end of text before DW_LNE_end_sequence (including any non-aligned remainder).
    if (text_size > cur_pc) {
        const end_bytes = text_size - cur_pc;
        const end_delta = end_bytes / step;
        if (end_delta > 0) {
            try out.append(allocator, 2); // DW_LNS_advance_pc
            try appendUleb128(&out, allocator, end_delta);
        }
        const end_rem = end_bytes % step;
        if (end_rem > 0) {
            try out.append(allocator, 9); // DW_LNS_fixed_advance_pc
            try appendU16(&out, allocator, @intCast(end_rem));
        }
    }
    // DW_LNE_end_sequence (extended opcode 1)
    try out.append(allocator, 0);
    try appendUleb128(&out, allocator, 1);
    try out.append(allocator, 1);

    const unit_len: u32 = @intCast(out.items.len - body_start);
    @memcpy(out.items[0..4], &std.mem.toBytes(std.mem.nativeToLittle(u32, unit_len)));
    return out.toOwnedSlice(allocator);
}

fn emitDebugAbbrev(allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    // Abbrev 1: DW_TAG_compile_unit (0x11), DW_CHILDREN_yes (1)
    try appendUleb128(&out, allocator, 1);
    try appendUleb128(&out, allocator, 0x11); // DW_TAG_compile_unit
    try out.append(allocator, 1); // DW_CHILDREN_yes
    // DW_AT_producer (0x25) : DW_FORM_string (0x08)
    try appendUleb128(&out, allocator, 0x25);
    try appendUleb128(&out, allocator, 0x08);
    // DW_AT_language (0x13) : DW_FORM_data2 (0x05)
    try appendUleb128(&out, allocator, 0x13);
    try appendUleb128(&out, allocator, 0x05);
    // DW_AT_name (0x03) : DW_FORM_string (0x08)
    try appendUleb128(&out, allocator, 0x03);
    try appendUleb128(&out, allocator, 0x08);
    // DW_AT_comp_dir (0x1b) : DW_FORM_string (0x08)
    try appendUleb128(&out, allocator, 0x1b);
    try appendUleb128(&out, allocator, 0x08);
    // DW_AT_low_pc (0x11) : DW_FORM_addr (0x01)
    try appendUleb128(&out, allocator, 0x11);
    try appendUleb128(&out, allocator, 0x01);
    // DW_AT_high_pc (0x12) : DW_FORM_data8 (0x07, offset from low_pc in DWARF v4)
    try appendUleb128(&out, allocator, 0x12);
    try appendUleb128(&out, allocator, 0x07);
    // DW_AT_stmt_list (0x10) : DW_FORM_sec_offset (0x17)
    try appendUleb128(&out, allocator, 0x10);
    try appendUleb128(&out, allocator, 0x17);
    // End of attributes for Abbrev 1
    try out.append(allocator, 0);
    try out.append(allocator, 0);

    // Abbrev 2: DW_TAG_subprogram (0x2e), DW_CHILDREN_no (0)
    try appendUleb128(&out, allocator, 2);
    try appendUleb128(&out, allocator, 0x2e); // DW_TAG_subprogram
    try out.append(allocator, 0); // DW_CHILDREN_no
    // DW_AT_name (0x03) : DW_FORM_string (0x08)
    try appendUleb128(&out, allocator, 0x03);
    try appendUleb128(&out, allocator, 0x08);
    // DW_AT_decl_file (0x3a) : DW_FORM_data1 (0x0b)
    try appendUleb128(&out, allocator, 0x3a);
    try appendUleb128(&out, allocator, 0x0b);
    // DW_AT_decl_line (0x3b) : DW_FORM_data4 (0x06)
    try appendUleb128(&out, allocator, 0x3b);
    try appendUleb128(&out, allocator, 0x06);
    // DW_AT_low_pc (0x11) : DW_FORM_addr (0x01)
    try appendUleb128(&out, allocator, 0x11);
    try appendUleb128(&out, allocator, 0x01);
    // DW_AT_high_pc (0x12) : DW_FORM_data8 (0x07)
    try appendUleb128(&out, allocator, 0x12);
    try appendUleb128(&out, allocator, 0x07);
    // DW_AT_external (0x3f) : DW_FORM_flag_present (0x19)
    try appendUleb128(&out, allocator, 0x3f);
    try appendUleb128(&out, allocator, 0x19);
    // End of attributes for Abbrev 2
    try out.append(allocator, 0);
    try out.append(allocator, 0);

    // End of abbrev table
    try out.append(allocator, 0);
    return out.toOwnedSlice(allocator);
}

fn emitDebugInfo(
    allocator: std.mem.Allocator,
    source_file: []const u8,
    comp_dir: []const u8,
    text_base_addr: u64,
    text_size: u64,
    funcs: []const FuncSymbol,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    // Reserve 4 bytes for unit_length.
    try appendU32(&out, allocator, 0);
    const body_start = out.items.len;

    try appendU16(&out, allocator, 4); // DWARF version 4
    try appendU32(&out, allocator, 0); // debug_abbrev_offset = 0
    try out.append(allocator, 8); // address_size = 8 (64-bit)

    // DIE 1: DW_TAG_compile_unit (Abbrev 1)
    try appendUleb128(&out, allocator, 1);
    try out.appendSlice(allocator, "home-lang native compiler");
    try out.append(allocator, 0);
    try appendU16(&out, allocator, 0x001c); // DW_LANG_Rust / systems language compatible with lldb
    const fname = if (source_file.len > 0) source_file else "main.home";
    try out.appendSlice(allocator, fname);
    try out.append(allocator, 0);
    const dir = if (comp_dir.len > 0) comp_dir else ".";
    try out.appendSlice(allocator, dir);
    try out.append(allocator, 0);
    try appendU64(&out, allocator, text_base_addr); // low_pc
    try appendU64(&out, allocator, @max(text_size, 1)); // high_pc (length in DWARF v4)
    try appendU32(&out, allocator, 0); // stmt_list = offset 0 in __debug_line

    // Child DIEs: DW_TAG_subprogram (Abbrev 2) for every emitted function
    for (funcs) |f| {
        try appendUleb128(&out, allocator, 2);
        try out.appendSlice(allocator, f.name);
        try out.append(allocator, 0);
        try out.append(allocator, 1); // decl_file = 1
        try appendU32(&out, allocator, if (f.decl_line == 0) 1 else f.decl_line);
        try appendU64(&out, allocator, text_base_addr + f.code_offset);
        try appendU64(&out, allocator, @max(f.code_size, 4));
    }

    // End of compile unit children
    try out.append(allocator, 0);

    const unit_len: u32 = @intCast(out.items.len - body_start);
    @memcpy(out.items[0..4], &std.mem.toBytes(std.mem.nativeToLittle(u32, unit_len)));
    return out.toOwnedSlice(allocator);
}

test "dwarf #796: emits valid DWARF v4 line table, abbrev, and compile unit info" {
    const testing = std.testing;
    const lines = [_]LineEntry{
        .{ .address_offset = 0, .line = 2 },
        .{ .address_offset = 16, .line = 3 },
        .{ .address_offset = 32, .line = 5 },
    };
    const funcs = [_]FuncSymbol{
        .{ .name = "main", .code_offset = 0, .code_size = 48, .decl_line = 1 },
    };
    var sections = try emitDwarfV4(
        testing.allocator,
        "hello.home",
        "/tmp",
        0x100004000,
        48,
        4,
        &lines,
        &funcs,
    );
    defer sections.deinit(testing.allocator);

    // Check DWARF v4 version field at offset 4..6 in both debug_line and debug_info.
    try testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, sections.debug_line[4..6], .little));
    try testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, sections.debug_info[4..6], .little));
    // Check unit_length matches total length - 4.
    try testing.expectEqual(@as(u32, @intCast(sections.debug_line.len - 4)), std.mem.readInt(u32, sections.debug_line[0..4], .little));
    try testing.expectEqual(@as(u32, @intCast(sections.debug_info.len - 4)), std.mem.readInt(u32, sections.debug_info[0..4], .little));
    try testing.expect(std.mem.indexOf(u8, sections.debug_line, "hello.home") != null);
    try testing.expect(std.mem.indexOf(u8, sections.debug_info, "main") != null);
}
