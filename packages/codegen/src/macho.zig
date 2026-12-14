const std = @import("std");
const Io = std.Io;

/// Mach-O 64-bit file format writer for macOS
pub const MachOWriter = struct {
    allocator: std.mem.Allocator,
    code: []const u8,
    data: []const u8, // Data section (for string literals, etc.)
    entry_point: u64,
    io: ?Io = null,
    target_arch: Arch = .x86_64,
    /// Optional C symbol names (e.g. `"_pthread_create"`) to dynamically bind from
    /// `/usr/lib/libSystem.B.dylib` into consecutive 8-byte GOT slots at the start
    /// of `__DATA` via `LC_DYLD_INFO_ONLY`.
    imports: []const []const u8 = &.{},

    pub const Arch = enum { x86_64, aarch64 };

    // Mach-O constants
    const MH_MAGIC_64: u32 = 0xfeedfacf;
    const CPU_TYPE_X86_64: i32 = 0x01000007;
    const CPU_SUBTYPE_X86_64_ALL: i32 = 3;
    const CPU_TYPE_ARM64: i32 = 0x0100000c;
    const CPU_SUBTYPE_ARM64_ALL: i32 = 0;
    const MH_EXECUTE: u32 = 2;
    const MH_NOUNDEFS: u32 = 1;
    const LC_SEGMENT_64: u32 = 0x19;
    const LC_MAIN: u32 = 0x80000028;
    const LC_LOAD_DYLIB: u32 = 0xC;
    const LC_LOAD_DYLINKER: u32 = 0xE;
    const LC_SYMTAB: u32 = 0x2;
    const LC_DYSYMTAB: u32 = 0xB;
    const LC_DYLD_INFO_ONLY: u32 = 0x80000022;
    const VM_PROT_READ: u32 = 1;
    const VM_PROT_WRITE: u32 = 2;
    const VM_PROT_EXECUTE: u32 = 4;

    // MH header flags
    const MH_DYLDLINK: u32 = 0x00000004;
    const MH_TWOLEVEL: u32 = 0x00000080;
    const MH_PIE: u32 = 0x00200000;

    pub fn init(allocator: std.mem.Allocator, code: []const u8, data: []const u8) MachOWriter {
        return .{
            .allocator = allocator,
            .code = code,
            .data = data,
            .entry_point = 0x100000000 + 0x1000, // Standard macOS load address + offset
        };
    }

    pub fn initArm64(allocator: std.mem.Allocator, code: []const u8, data: []const u8) MachOWriter {
        return .{
            .allocator = allocator,
            .code = code,
            .data = data,
            // Apple Silicon requires the __TEXT segment to be 16 KiB aligned;
            // file offsets and segment vmaddrs follow the same constraint.
            .entry_point = 0x100000000 + 0x4000,
            .target_arch = .aarch64,
        };
    }

    /// File and VM page size for this target. macOS-x86_64 uses 4 KiB pages;
    /// macOS-arm64 (Apple Silicon) requires 16 KiB.
    fn pageSize(self: *const MachOWriter) u64 {
        return switch (self.target_arch) {
            .x86_64 => 0x1000,
            .aarch64 => 0x4000,
        };
    }

    pub fn write(self: *MachOWriter, path: []const u8) !void {
        try self.writeWithEntryPoint(path, 0);
    }

    pub fn writeWithEntryPoint(self: *MachOWriter, path: []const u8, entry_offset: u64) !void {
        const io_val = self.io orelse return error.FileSystemAccessDenied;

        const page_size = self.pageSize();
        self.entry_point = 0x100000000 + page_size + entry_offset;

        const file = try Io.Dir.cwd().createFile(io_val, path, .{});
        defer file.close(io_val);

        // Build dyld bind opcodes if dynamic libSystem imports were requested.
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
            while (bind_bytes.items.len % 8 != 0) {
                try bind_bytes.append(self.allocator, 0x00);
            }
        }

        const got_size: u64 = @as(u64, self.imports.len) * 8;
        const total_data_len: u64 = got_size + self.data.len;
        const has_data = total_data_len > 0;
        const has_dyld_info = self.imports.len > 0;

        // Calculate sizes
        const code_size_aligned = std.mem.alignForward(u64, self.code.len, page_size);
        const data_size_aligned = if (has_data)
            std.mem.alignForward(u64, total_data_len, page_size)
        else
            0;

        // Calculate file offsets
        const text_file_offset: u64 = page_size; // __TEXT at page 1
        const data_file_offset: u64 = text_file_offset + code_size_aligned; // __DATA after __TEXT
        const linkedit_offset: u64 = data_file_offset + data_size_aligned; // __LINKEDIT after __DATA
        const strtab_offset: u64 = linkedit_offset + bind_bytes.items.len;
        const linkedit_filesize: u64 = bind_bytes.items.len + 1;

        // Write Mach-O header
        try self.writeMachHeader(io_val, file, has_data, has_dyld_info);

        // Write __PAGEZERO segment (required by modern macOS)
        try self.writePageZeroSegment(io_val, file);

        // Write segment command for __TEXT segment
        try self.writeTextSegment(io_val, file, code_size_aligned);

        // Write __DATA segment (if we have data or GOT import slots)
        if (has_data) {
            try self.writeDataSegment(io_val, file, data_file_offset, data_size_aligned);
        }

        // Write __LINKEDIT segment (for bind info + symbol tables)
        try self.writeLinkedItSegment(io_val, file, linkedit_offset, linkedit_filesize);

        // Write LC_DYLD_INFO_ONLY when importing C symbols from libSystem
        if (has_dyld_info) {
            try self.writeDyldInfoCommand(io_val, file, @intCast(linkedit_offset), @intCast(bind_bytes.items.len));
        }

        // Write LC_LOAD_DYLINKER command (required to specify dyld)
        try self.writeLoadDylinker(io_val, file);

        // Write LC_MAIN command (entry point)
        try self.writeMainCommand(io_val, file, entry_offset);

        // Write LC_LOAD_DYLIB for libSystem
        try self.writeLoadDylib(io_val, file);

        // Write symbol table command
        try self.writeSymtabCommand(io_val, file, strtab_offset);

        // Write dynamic symbol table command
        try self.writeDysymtabCommand(io_val, file);

        // Write code at page boundary
        try file.writePositionalAll(io_val, self.code, text_file_offset);

        // Pad __TEXT to page boundary
        var current_offset = text_file_offset + self.code.len;
        const text_padding_size = code_size_aligned - self.code.len;
        if (text_padding_size > 0) {
            const padding = try self.allocator.alloc(u8, text_padding_size);
            defer self.allocator.free(padding);
            @memset(padding, 0);
            try file.writePositionalAll(io_val, padding, current_offset);
            current_offset += text_padding_size;
        }

        // Write __DATA section (zero-initialized GOT slots + data + page padding)
        if (has_data) {
            const data_buf = try self.allocator.alloc(u8, data_size_aligned);
            defer self.allocator.free(data_buf);
            @memset(data_buf, 0);
            if (self.data.len > 0) {
                @memcpy(data_buf[got_size .. got_size + self.data.len], self.data);
            }
            try file.writePositionalAll(io_val, data_buf, data_file_offset);
        }

        // Write LINKEDIT data (dyld bind opcodes + minimal 1-byte string table)
        if (bind_bytes.items.len > 0) {
            try file.writePositionalAll(io_val, bind_bytes.items, linkedit_offset);
        }
        const null_byte: [1]u8 = .{0};
        try file.writePositionalAll(io_val, &null_byte, strtab_offset);

        // Make executable
        try file.setPermissions(io_val, Io.File.Permissions.fromMode(0o755));
    }

    fn writeMachHeader(self: *MachOWriter, io_val: Io, file: Io.File, has_data: bool, has_dyld_info: bool) !void {
        var header: [32]u8 = undefined;
        @memset(&header, 0);

        // magic
        std.mem.writeInt(u32, header[0..4], MH_MAGIC_64, .little);

        // cputype + cpusubtype, branched on target arch
        const cputype: i32 = switch (self.target_arch) {
            .x86_64 => CPU_TYPE_X86_64,
            .aarch64 => CPU_TYPE_ARM64,
        };
        const cpusubtype: i32 = switch (self.target_arch) {
            .x86_64 => CPU_SUBTYPE_X86_64_ALL,
            .aarch64 => CPU_SUBTYPE_ARM64_ALL,
        };
        std.mem.writeInt(i32, header[4..8], cputype, .little);
        std.mem.writeInt(i32, header[8..12], cpusubtype, .little);

        // filetype
        std.mem.writeInt(u32, header[12..16], MH_EXECUTE, .little);

        // ncmds - number of load commands
        // PAGEZERO + TEXT + [DATA] + LINKEDIT + [DYLD_INFO_ONLY] + LOAD_DYLINKER + MAIN + LOAD_DYLIB + SYMTAB + DYSYMTAB
        var num_cmds: u32 = 8;
        if (has_data) num_cmds += 1;
        if (has_dyld_info) num_cmds += 1;
        std.mem.writeInt(u32, header[16..20], num_cmds, .little);

        // sizeofcmds - total size of load commands
        const pagezero_size: u32 = 72;
        const text_segment_size: u32 = 152; // Includes __text section (72 + 80)
        const data_segment_size: u32 = 152; // Includes __data section (72 + 80)
        const linkedit_size: u32 = 72;
        const dyld_info_size: u32 = 48;
        const dylinker_cmd_size: u32 = 32; // LC_LOAD_DYLINKER for /usr/lib/dyld
        const main_cmd_size: u32 = 24;
        const dylib_cmd_size: u32 = 56; // Includes path string
        const symtab_size: u32 = 24;
        const dysymtab_size: u32 = 80;
        var total_cmd_size = pagezero_size + text_segment_size + linkedit_size +
                               dylinker_cmd_size + main_cmd_size + dylib_cmd_size + symtab_size + dysymtab_size;
        if (has_data) {
            total_cmd_size += data_segment_size;
        }
        if (has_dyld_info) {
            total_cmd_size += dyld_info_size;
        }
        std.mem.writeInt(u32, header[20..24], total_cmd_size, .little);

        // flags. Apple Silicon refuses to execute arm64 binaries that lack
        // MH_PIE (the kernel SIGKILLs them). Add MH_DYLDLINK + MH_TWOLEVEL on
        // arm64 too — clang sets all three on every Apple Silicon binary.
        const flags: u32 = switch (self.target_arch) {
            .x86_64 => MH_NOUNDEFS,
            .aarch64 => MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL | MH_PIE,
        };
        std.mem.writeInt(u32, header[24..28], flags, .little);

        // reserved
        std.mem.writeInt(u32, header[28..32], 0, .little);

        try file.writeStreamingAll(io_val, &header);
    }

    fn writePageZeroSegment(self: *MachOWriter, io_val: Io, file: Io.File) !void {
        _ = self;
        var cmd: [72]u8 = undefined;
        @memset(&cmd, 0);

        std.mem.writeInt(u32, cmd[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, cmd[4..8], 72, .little);
        @memcpy(cmd[8..18], "__PAGEZERO");
        std.mem.writeInt(u64, cmd[24..32], 0, .little); // vmaddr
        std.mem.writeInt(u64, cmd[32..40], 0x100000000, .little); // vmsize - 4GB
        std.mem.writeInt(u64, cmd[40..48], 0, .little); // fileoff
        std.mem.writeInt(u64, cmd[48..56], 0, .little); // filesize
        std.mem.writeInt(i32, cmd[56..60], 0, .little); // maxprot
        std.mem.writeInt(i32, cmd[60..64], 0, .little); // initprot

        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeTextSegment(self: *MachOWriter, io_val: Io, file: Io.File, code_size: u64) !void {
        const page_size = self.pageSize();
        // Segment command (72 bytes) + section header (80 bytes) = 152 bytes
        var cmd: [152]u8 = undefined;
        @memset(&cmd, 0);

        // Segment command
        std.mem.writeInt(u32, cmd[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, cmd[4..8], 152, .little); // cmdsize includes section
        @memcpy(cmd[8..14], "__TEXT");
        std.mem.writeInt(u64, cmd[24..32], 0x100000000, .little); // vmaddr
        std.mem.writeInt(u64, cmd[32..40], code_size + page_size, .little); // vmsize
        std.mem.writeInt(u64, cmd[40..48], 0, .little); // fileoff
        std.mem.writeInt(u64, cmd[48..56], code_size + page_size, .little); // filesize
        std.mem.writeInt(i32, cmd[56..60], @as(i32, @intCast(VM_PROT_READ | VM_PROT_EXECUTE)), .little); // maxprot (no write)
        std.mem.writeInt(i32, cmd[60..64], @as(i32, @intCast(VM_PROT_READ | VM_PROT_EXECUTE)), .little); // initprot
        std.mem.writeInt(u32, cmd[64..68], 1, .little); // nsects - 1 section (__text)
        std.mem.writeInt(u32, cmd[68..72], 0, .little); // flags

        // __text section header (80 bytes starting at offset 72)
        @memcpy(cmd[72..78], "__text"); // sectname (0-15, using 0-5)
        @memcpy(cmd[88..94], "__TEXT"); // segname (16-31, using 16-21)
        std.mem.writeInt(u64, cmd[104..112], 0x100000000 + page_size, .little); // addr (32-39)
        std.mem.writeInt(u64, cmd[112..120], code_size, .little); // size (40-47)
        std.mem.writeInt(u32, cmd[120..124], @intCast(page_size), .little); // offset in file (48-51)
        std.mem.writeInt(u32, cmd[124..128], 4, .little); // align (52-55) - 2^4 = 16 bytes
        std.mem.writeInt(u32, cmd[128..132], 0, .little); // reloff (56-59)
        std.mem.writeInt(u32, cmd[132..136], 0, .little); // nreloc (60-63)
        std.mem.writeInt(u32, cmd[136..140], 0x80000400, .little); // flags (64-67)
        std.mem.writeInt(u32, cmd[140..144], 0, .little); // reserved1 (68-71)
        std.mem.writeInt(u32, cmd[144..148], 0, .little); // reserved2 (72-75)
        std.mem.writeInt(u32, cmd[148..152], 0, .little); // reserved3 (76-79)

        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeDataSegment(self: *MachOWriter, io_val: Io, file: Io.File, file_offset: u64, data_size: u64) !void {
        _ = self;
        // Segment command (72 bytes) + section header (80 bytes) = 152 bytes
        var cmd: [152]u8 = undefined;
        @memset(&cmd, 0);

        // __DATA starts right after __TEXT in the virtual address space.
        // file_offset here equals (header_size + code_size_aligned), which
        // also happens to be the __TEXT segment's vmsize because the Mach-O
        // header is mapped as part of __TEXT. We rename for clarity.
        const text_vmsize = file_offset;
        const data_vmaddr = 0x100000000 + text_vmsize;

        // Segment command
        std.mem.writeInt(u32, cmd[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, cmd[4..8], 152, .little); // cmdsize includes section
        @memcpy(cmd[8..14], "__DATA");
        std.mem.writeInt(u64, cmd[24..32], data_vmaddr, .little); // vmaddr
        std.mem.writeInt(u64, cmd[32..40], data_size, .little); // vmsize
        std.mem.writeInt(u64, cmd[40..48], file_offset, .little); // fileoff
        std.mem.writeInt(u64, cmd[48..56], data_size, .little); // filesize
        std.mem.writeInt(i32, cmd[56..60], @as(i32, @intCast(VM_PROT_READ | VM_PROT_WRITE)), .little); // maxprot
        std.mem.writeInt(i32, cmd[60..64], @as(i32, @intCast(VM_PROT_READ | VM_PROT_WRITE)), .little); // initprot
        std.mem.writeInt(u32, cmd[64..68], 1, .little); // nsects - 1 section (__data)
        std.mem.writeInt(u32, cmd[68..72], 0, .little); // flags

        // __data section header (80 bytes starting at offset 72)
        @memcpy(cmd[72..78], "__data"); // sectname (0-15, using 0-5)
        @memcpy(cmd[88..94], "__DATA"); // segname (16-31, using 16-21)
        std.mem.writeInt(u64, cmd[104..112], data_vmaddr, .little); // addr (32-39)
        std.mem.writeInt(u64, cmd[112..120], data_size, .little); // size (40-47)
        std.mem.writeInt(u32, cmd[120..124], @intCast(file_offset), .little); // offset in file (48-51)
        std.mem.writeInt(u32, cmd[124..128], 3, .little); // align (52-55) - 2^3 = 8 bytes
        std.mem.writeInt(u32, cmd[128..132], 0, .little); // reloff (56-59)
        std.mem.writeInt(u32, cmd[132..136], 0, .little); // nreloc (60-63)
        std.mem.writeInt(u32, cmd[136..140], 0, .little); // flags (64-67)
        std.mem.writeInt(u32, cmd[140..144], 0, .little); // reserved1 (68-71)
        std.mem.writeInt(u32, cmd[144..148], 0, .little); // reserved2 (72-75)
        std.mem.writeInt(u32, cmd[148..152], 0, .little); // reserved3 (76-79)

        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeLinkedItSegment(self: *MachOWriter, io_val: Io, file: Io.File, linkedit_offset: u64, filesize: u64) !void {
        var cmd: [72]u8 = undefined;
        @memset(&cmd, 0);

        const vmsize = std.mem.alignForward(u64, @max(filesize, 1), self.pageSize());

        std.mem.writeInt(u32, cmd[0..4], LC_SEGMENT_64, .little);
        std.mem.writeInt(u32, cmd[4..8], 72, .little);
        @memcpy(cmd[8..18], "__LINKEDIT");
        std.mem.writeInt(u64, cmd[24..32], 0x100000000 + linkedit_offset, .little); // vmaddr
        std.mem.writeInt(u64, cmd[32..40], vmsize, .little); // vmsize
        std.mem.writeInt(u64, cmd[40..48], linkedit_offset, .little); // fileoff
        std.mem.writeInt(u64, cmd[48..56], filesize, .little); // filesize
        std.mem.writeInt(i32, cmd[56..60], @as(i32, @intCast(VM_PROT_READ)), .little); // maxprot
        std.mem.writeInt(i32, cmd[60..64], @as(i32, @intCast(VM_PROT_READ)), .little); // initprot

        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeDyldInfoCommand(self: *MachOWriter, io_val: Io, file: Io.File, bind_off: u32, bind_size: u32) !void {
        _ = self;
        var cmd: [48]u8 = undefined;
        @memset(&cmd, 0);

        std.mem.writeInt(u32, cmd[0..4], LC_DYLD_INFO_ONLY, .little);
        std.mem.writeInt(u32, cmd[4..8], 48, .little); // cmdsize
        // rebase_off (8..12) = 0, rebase_size (12..16) = 0
        std.mem.writeInt(u32, cmd[16..20], bind_off, .little); // bind_off
        std.mem.writeInt(u32, cmd[20..24], bind_size, .little); // bind_size
        // weak_bind, lazy_bind, export all 0

        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeLoadDylinker(self: *MachOWriter, io_val: Io, file: Io.File) !void {
        _ = self;
        var cmd: [32]u8 = undefined;
        @memset(&cmd, 0);

        // LC_LOAD_DYLINKER command
        std.mem.writeInt(u32, cmd[0..4], LC_LOAD_DYLINKER, .little);
        std.mem.writeInt(u32, cmd[4..8], 32, .little); // cmdsize

        // name offset (after the command header, at byte 12)
        std.mem.writeInt(u32, cmd[8..12], 12, .little);

        // dylinker path: "/usr/lib/dyld" (14 bytes including null terminator)
        const dylinker_path = "/usr/lib/dyld";
        @memcpy(cmd[12..12 + dylinker_path.len], dylinker_path);
        // Null terminator and padding already set by @memset

        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeMainCommand(self: *MachOWriter, io_val: Io, file: Io.File, entry_offset: u64) !void {
        var cmd: [24]u8 = undefined;
        @memset(&cmd, 0);

        // cmd
        std.mem.writeInt(u32, cmd[0..4], LC_MAIN, .little);

        // cmdsize
        std.mem.writeInt(u32, cmd[4..8], 24, .little);

        // entryoff - offset of main() from start of __TEXT segment
        std.mem.writeInt(u64, cmd[8..16], self.pageSize() + entry_offset, .little);

        // stacksize - initial stack size (0 = use default)
        std.mem.writeInt(u64, cmd[16..24], 0, .little);

        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeLoadDylib(self: *MachOWriter, io_val: Io, file: Io.File) !void {
        _ = self;
        var cmd: [56]u8 = undefined;
        @memset(&cmd, 0);

        // LC_LOAD_DYLIB command
        std.mem.writeInt(u32, cmd[0..4], LC_LOAD_DYLIB, .little);
        std.mem.writeInt(u32, cmd[4..8], 56, .little); // cmdsize

        // dylib structure
        std.mem.writeInt(u32, cmd[8..12], 24, .little); // name offset (after dylib struct)
        std.mem.writeInt(u32, cmd[12..16], 0x00010000, .little); // timestamp (ignored)
        std.mem.writeInt(u32, cmd[16..20], 0x00010000, .little); // current_version
        std.mem.writeInt(u32, cmd[20..24], 0x00010000, .little); // compatibility_version

        // dylib path: "/usr/lib/libSystem.B.dylib"
        const dylib_path = "/usr/lib/libSystem.B.dylib";
        @memcpy(cmd[24..24 + dylib_path.len], dylib_path);

        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeSymtabCommand(self: *MachOWriter, io_val: Io, file: Io.File, linkedit_offset: u64) !void {
        _ = self;
        var cmd: [24]u8 = undefined;
        @memset(&cmd, 0);

        std.mem.writeInt(u32, cmd[0..4], LC_SYMTAB, .little);
        std.mem.writeInt(u32, cmd[4..8], 24, .little); // cmdsize
        std.mem.writeInt(u32, cmd[8..12], @intCast(linkedit_offset), .little); // symoff
        std.mem.writeInt(u32, cmd[12..16], 0, .little); // nsyms - no symbols for now
        std.mem.writeInt(u32, cmd[16..20], @intCast(linkedit_offset), .little); // stroff
        std.mem.writeInt(u32, cmd[20..24], 1, .little); // strsize - just null byte

        try file.writeStreamingAll(io_val, &cmd);
    }

    fn writeDysymtabCommand(self: *MachOWriter, io_val: Io, file: Io.File) !void {
        _ = self;
        var cmd: [80]u8 = undefined;
        @memset(&cmd, 0);

        std.mem.writeInt(u32, cmd[0..4], LC_DYSYMTAB, .little);
        std.mem.writeInt(u32, cmd[4..8], 80, .little); // cmdsize
        // Rest of fields are 0 for minimal binary

        try file.writeStreamingAll(io_val, &cmd);
    }
};
