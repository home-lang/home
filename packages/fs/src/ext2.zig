// Home Programming Language - ext2 Filesystem Driver
// Second Extended Filesystem (Linux)

const Basics = @import("basics");
const vfs = @import("vfs.zig");
const block = @import("block.zig");

// ============================================================================
// ext2 Superblock
// ============================================================================

pub const Ext2Superblock = extern struct {
    s_inodes_count: u32,
    s_blocks_count: u32,
    s_r_blocks_count: u32,
    s_free_blocks_count: u32,
    s_free_inodes_count: u32,
    s_first_data_block: u32,
    s_log_block_size: u32,
    s_log_frag_size: u32,
    s_blocks_per_group: u32,
    s_frags_per_group: u32,
    s_inodes_per_group: u32,
    s_mtime: u32,
    s_wtime: u32,
    s_mnt_count: u16,
    s_max_mnt_count: u16,
    s_magic: u16,
    s_state: u16,
    s_errors: u16,
    s_minor_rev_level: u16,
    s_lastcheck: u32,
    s_checkinterval: u32,
    s_creator_os: u32,
    s_rev_level: u32,
    s_def_resuid: u16,
    s_def_resgid: u16,

    // Extended superblock fields (rev_level >= 1)
    s_first_ino: u32,
    s_inode_size: u16,
    s_block_group_nr: u16,
    s_feature_compat: u32,
    s_feature_incompat: u32,
    s_feature_ro_compat: u32,
    s_uuid: [16]u8,
    s_volume_name: [16]u8,
    s_last_mounted: [64]u8,
    s_algo_bitmap: u32,

    pub const EXT2_SUPER_MAGIC = 0xEF53;
    pub const EXT2_GOOD_OLD_REV = 0;
    pub const EXT2_DYNAMIC_REV = 1;

    pub fn isValid(self: *const Ext2Superblock) bool {
        return self.s_magic == EXT2_SUPER_MAGIC;
    }

    pub fn getBlockSize(self: *const Ext2Superblock) u32 {
        return @as(u32, 1024) << @intCast(self.s_log_block_size);
    }

    pub fn getInodeSize(self: *const Ext2Superblock) u32 {
        if (self.s_rev_level >= EXT2_DYNAMIC_REV) {
            return self.s_inode_size;
        }
        return 128; // Old revision
    }

    pub fn getGroupCount(self: *const Ext2Superblock) u32 {
        return (self.s_blocks_count + self.s_blocks_per_group - 1) / self.s_blocks_per_group;
    }
};

// ============================================================================
// ext2 Block Group Descriptor
// ============================================================================

pub const Ext2BlockGroupDescriptor = extern struct {
    bg_block_bitmap: u32,
    bg_inode_bitmap: u32,
    bg_inode_table: u32,
    bg_free_blocks_count: u16,
    bg_free_inodes_count: u16,
    bg_used_dirs_count: u16,
    bg_pad: u16,
    bg_reserved: [12]u8,
};

// ============================================================================
// ext2 Inode
// ============================================================================

pub const Ext2Inode = extern struct {
    i_mode: u16,
    i_uid: u16,
    i_size: u32,
    i_atime: u32,
    i_ctime: u32,
    i_mtime: u32,
    i_dtime: u32,
    i_gid: u16,
    i_links_count: u16,
    i_blocks: u32,
    i_flags: u32,
    i_osd1: u32,
    i_block: [15]u32,
    i_generation: u32,
    i_file_acl: u32,
    i_dir_acl: u32,
    i_faddr: u32,
    i_osd2: [12]u8,

    // Inode mode bits
    pub const S_IFMT = 0xF000;
    pub const S_IFSOCK = 0xC000;
    pub const S_IFLNK = 0xA000;
    pub const S_IFREG = 0x8000;
    pub const S_IFBLK = 0x6000;
    pub const S_IFDIR = 0x4000;
    pub const S_IFCHR = 0x2000;
    pub const S_IFIFO = 0x1000;

    pub fn isDirectory(self: *const Ext2Inode) bool {
        return (self.i_mode & S_IFMT) == S_IFDIR;
    }

    pub fn isRegularFile(self: *const Ext2Inode) bool {
        return (self.i_mode & S_IFMT) == S_IFREG;
    }

    pub fn isSymlink(self: *const Ext2Inode) bool {
        return (self.i_mode & S_IFMT) == S_IFLNK;
    }

    pub fn getSize(self: *const Ext2Inode) u64 {
        return self.i_size;
    }
};

// ============================================================================
// ext2 Directory Entry
// ============================================================================

pub const Ext2DirEntry = extern struct {
    inode: u32,
    rec_len: u16,
    name_len: u8,
    file_type: u8,
    // name follows

    pub const FT_UNKNOWN = 0;
    pub const FT_REG_FILE = 1;
    pub const FT_DIR = 2;
    pub const FT_CHRDEV = 3;
    pub const FT_BLKDEV = 4;
    pub const FT_FIFO = 5;
    pub const FT_SOCK = 6;
    pub const FT_SYMLINK = 7;

    pub fn getName(self: *const Ext2DirEntry) []const u8 {
        if (self.rec_len < @sizeOf(Ext2DirEntry)) return &.{};
        if (@sizeOf(Ext2DirEntry) + @as(usize, self.name_len) > self.rec_len) return &.{};
        const name_ptr = @as([*]const u8, @ptrCast(self)) + @sizeOf(Ext2DirEntry);
        return name_ptr[0..self.name_len];
    }

    pub fn getNameChecked(self: *const Ext2DirEntry, max_bytes: usize) ?[]const u8 {
        if (self.rec_len < @sizeOf(Ext2DirEntry)) return null;
        if ((self.rec_len & 3) != 0) return null;
        if (self.rec_len > max_bytes) return null;
        if (@sizeOf(Ext2DirEntry) + @as(usize, self.name_len) > self.rec_len) return null;
        const name_ptr = @as([*]const u8, @ptrCast(self)) + @sizeOf(Ext2DirEntry);
        return name_ptr[0..self.name_len];
    }
};

// ============================================================================
// ext2 Filesystem
// ============================================================================

pub const Ext2Filesystem = struct {
    block_device: *block.BlockDevice,
    superblock: Ext2Superblock,
    block_size: u32,
    block_groups: []Ext2BlockGroupDescriptor,
    bgd_raw_buffer: []u8,
    allocator: Basics.Allocator,

    pub fn init(allocator: Basics.Allocator, device: *block.BlockDevice) !*Ext2Filesystem {
        const fs = try allocator.create(Ext2Filesystem);
        errdefer allocator.destroy(fs);

        // Read superblock (at offset 1024)
        var sb_buffer: [1024]u8 = undefined;
        const bytes_read = try device.read(2, &sb_buffer); // Block 2 (512-byte blocks)
        if (bytes_read < @sizeOf(Ext2Superblock)) {
            return error.InvalidSuperblock;
        }

        const superblock = @as(*const Ext2Superblock, @ptrCast(@alignCast(&sb_buffer))).*;

        if (!superblock.isValid() or superblock.s_log_block_size > 2 or superblock.s_blocks_per_group == 0 or superblock.s_inodes_per_group == 0) {
            return error.InvalidMagic;
        }

        const block_size = superblock.getBlockSize();
        const group_count = superblock.getGroupCount();

        // Read block group descriptors
        const bgd_blocks = (group_count * @sizeOf(Ext2BlockGroupDescriptor) + block_size - 1) / block_size;
        const bgd_buffer = try allocator.alloc(u8, bgd_blocks * block_size);
        errdefer allocator.free(bgd_buffer);

        const bgd_start_block = if (block_size == 1024) 2 else 1;
        _ = try device.read(bgd_start_block * (block_size / 512), bgd_buffer);

        const bgd_array = @as([*]Ext2BlockGroupDescriptor, @ptrCast(@alignCast(bgd_buffer.ptr)))[0..group_count];

        fs.* = .{
            .block_device = device,
            .superblock = superblock,
            .block_size = block_size,
            .block_groups = bgd_array,
            .bgd_raw_buffer = bgd_buffer,
            .allocator = allocator,
        };

        return fs;
    }

    pub fn deinit(self: *Ext2Filesystem) void {
        self.allocator.free(self.bgd_raw_buffer);
        self.allocator.destroy(self);
    }

    pub fn readInode(self: *Ext2Filesystem, inode_num: u32) !Ext2Inode {
        if (inode_num == 0 or inode_num > self.superblock.s_inodes_count) {
            return error.InvalidInode;
        }

        // Calculate inode location
        const group = (inode_num - 1) / self.superblock.s_inodes_per_group;
        if (group >= self.block_groups.len) return error.InvalidInode;
        const index = (inode_num - 1) % self.superblock.s_inodes_per_group;
        const inode_size = self.superblock.getInodeSize();
        if (inode_size < @sizeOf(Ext2Inode) or self.block_size > 4096) return error.InvalidSuperblock;

        const bgd = &self.block_groups[group];
        const inode_table_block = bgd.bg_inode_table;
        const inode_offset = index * inode_size;
        const block_offset = inode_offset / self.block_size;
        const offset_in_block = inode_offset % self.block_size;
        if (offset_in_block + @sizeOf(Ext2Inode) > self.block_size) return error.InvalidInode;

        // Read full filesystem block (up to 4096B) instead of 512B stack buffer
        var buffer: [4096]u8 = undefined;
        try self.readBlock(inode_table_block + block_offset, &buffer);

        const inode = @as(*const Ext2Inode, @ptrCast(@alignCast(buffer[offset_in_block..].ptr))).*;
        return inode;
    }

    pub fn readBlock(self: *Ext2Filesystem, block_num: u32, buffer: []u8) !void {
        if (buffer.len < self.block_size) {
            return error.BufferTooSmall;
        }

        const lba = block_num * (self.block_size / 512);
        _ = try self.block_device.read(lba, buffer[0..self.block_size]);
    }

    pub fn readInodeData(self: *Ext2Filesystem, inode: *const Ext2Inode, offset: u64, buffer: []u8) !usize {
        const file_size = inode.getSize();
        if (offset >= file_size) {
            return 0;
        }

        const to_read = Basics.math.min(buffer.len, @as(usize, @intCast(file_size - offset)));
        var bytes_read: usize = 0;

        var current_offset = offset;
        while (bytes_read < to_read) {
            const block_index = current_offset / self.block_size;
            const offset_in_block = current_offset % self.block_size;
            const bytes_in_block = Basics.math.min(self.block_size - @as(u32, @intCast(offset_in_block)), @as(u32, @intCast(to_read - bytes_read)));

            const block_num = try self.getInodeBlock(inode, @intCast(block_index));
            if (block_num == 0) break; // Sparse file

            var block_buffer: [4096]u8 = undefined;
            try self.readBlock(block_num, &block_buffer);

            @memcpy(buffer[bytes_read .. bytes_read + bytes_in_block], block_buffer[offset_in_block .. offset_in_block + bytes_in_block]);

            bytes_read += bytes_in_block;
            current_offset += bytes_in_block;
        }

        return bytes_read;
    }

    fn getInodeBlock(self: *Ext2Filesystem, inode: *const Ext2Inode, block_index: u32) !u32 {
        // Direct blocks (0-11)
        if (block_index < 12) {
            return inode.i_block[block_index];
        }

        const blocks_per_indirect = self.block_size / 4;

        // Single indirect (12)
        if (block_index < 12 + blocks_per_indirect) {
            const indirect_block = inode.i_block[12];
            if (indirect_block == 0) return 0;

            var indirect_buffer: [4096]u8 = undefined;
            try self.readBlock(indirect_block, &indirect_buffer);

            const indirect_table = @as([*]const u32, @ptrCast(@alignCast(&indirect_buffer)));
            return indirect_table[block_index - 12];
        }

        // Double indirect (13)
        if (block_index < 12 + blocks_per_indirect + blocks_per_indirect * blocks_per_indirect) {
            const double_indirect_block = inode.i_block[13];
            if (double_indirect_block == 0) return 0;

            var indirect_buffer: [4096]u8 = undefined;
            try self.readBlock(double_indirect_block, &indirect_buffer);

            const adjusted_index = block_index - 12 - blocks_per_indirect;
            const indirect_index = adjusted_index / blocks_per_indirect;
            const block_in_indirect = adjusted_index % blocks_per_indirect;

            const indirect_table = @as([*]const u32, @ptrCast(@alignCast(&indirect_buffer)));
            const indirect_block = indirect_table[indirect_index];
            if (indirect_block == 0) return 0;

            try self.readBlock(indirect_block, &indirect_buffer);
            const block_table = @as([*]const u32, @ptrCast(@alignCast(&indirect_buffer)));
            return block_table[block_in_indirect];
        }

        // Triple indirect not implemented
        return error.BlockIndexTooLarge;
    }

    pub fn readDirectory(self: *Ext2Filesystem, inode: *const Ext2Inode, allocator: Basics.Allocator) ![]Ext2DirEntry {
        if (!inode.isDirectory()) {
            return error.NotADirectory;
        }

        const dir_size = inode.getSize();
        const dir_data = try allocator.alloc(u8, @intCast(dir_size));
        defer allocator.free(dir_data);

        const read_len = try self.readInodeData(inode, 0, dir_data);

        var entries = Basics.ArrayList(Ext2DirEntry).init(allocator);
        errdefer entries.deinit();
        var offset: usize = 0;

        while (offset + @sizeOf(Ext2DirEntry) <= read_len) {
            if ((offset & 3) != 0) break;
            const entry = @as(*const Ext2DirEntry, @ptrCast(@alignCast(dir_data[offset..].ptr))).*;
            if (entry.rec_len < @sizeOf(Ext2DirEntry) or (entry.rec_len & 3) != 0 or offset + entry.rec_len > read_len) break;
            if (entry.inode != 0 and @sizeOf(Ext2DirEntry) + @as(usize, entry.name_len) <= entry.rec_len) {
                try entries.append(entry);
            }

            offset += entry.rec_len;
        }

        return entries.toOwnedSlice();
    }

    pub fn findInDirectory(self: *Ext2Filesystem, dir_inode: *const Ext2Inode, name: []const u8) !u32 {
        if (!dir_inode.isDirectory()) {
            return error.NotADirectory;
        }

        // Scan raw directory bytes directly so entry names are read inside live dir_data
        const dir_size = dir_inode.getSize();
        const dir_data = try self.allocator.alloc(u8, @intCast(dir_size));
        defer self.allocator.free(dir_data);

        const read_len = try self.readInodeData(dir_inode, 0, dir_data);
        var offset: usize = 0;

        while (offset + @sizeOf(Ext2DirEntry) <= read_len) {
            if ((offset & 3) != 0) break;
            const entry = @as(*const Ext2DirEntry, @ptrCast(@alignCast(dir_data[offset..].ptr))).*;
            if (entry.rec_len < @sizeOf(Ext2DirEntry) or (entry.rec_len & 3) != 0 or offset + entry.rec_len > read_len) break;
            if (entry.inode != 0 and @sizeOf(Ext2DirEntry) + @as(usize, entry.name_len) <= entry.rec_len) {
                const entry_name = dir_data[offset + @sizeOf(Ext2DirEntry) ..][0..entry.name_len];
                if (Basics.mem.eql(u8, entry_name, name)) {
                    return entry.inode;
                }
            }
            offset += entry.rec_len;
        }

        return error.NotFound;
    }

    pub fn getRootInode(self: *Ext2Filesystem) !Ext2Inode {
        return try self.readInode(2); // Root inode is always 2
    }

    // ========================================================================
    // Write Support
    // ========================================================================

    /// Write a block to disk
    pub fn writeBlock(self: *Ext2Filesystem, block_num: u32, data: []const u8) !void {
        if (data.len < self.block_size) {
            return error.BufferTooSmall;
        }

        const lba = block_num * (self.block_size / 512);
        _ = try self.block_device.write(lba, data[0..self.block_size]);
    }

    /// Allocate a free block from the block bitmap
    pub fn allocateBlock(self: *Ext2Filesystem) !u32 {
        // Search each block group for a free block
        for (self.block_groups, 0..) |*bgd, group_idx| {
            if (bgd.bg_free_blocks_count == 0) continue;

            // Read block bitmap
            var bitmap_buffer: [4096]u8 = undefined;
            try self.readBlock(bgd.bg_block_bitmap, &bitmap_buffer);

            // Find first free bit
            const bits_per_group = Basics.math.min(self.superblock.s_blocks_per_group, self.block_size * 8);
            for (0..bits_per_group) |bit_idx| {
                const byte_idx = bit_idx / 8;
                if (byte_idx >= self.block_size) break;
                const bit_in_byte: u3 = @intCast(bit_idx % 8);

                if ((bitmap_buffer[byte_idx] & (@as(u8, 1) << bit_in_byte)) == 0) {
                    // Found free block, mark as used
                    bitmap_buffer[byte_idx] |= (@as(u8, 1) << bit_in_byte);

                    // Write bitmap back
                    try self.writeBlock(bgd.bg_block_bitmap, &bitmap_buffer);

                    // Update counters
                    bgd.bg_free_blocks_count -= 1;
                    self.superblock.s_free_blocks_count -= 1;

                    // Calculate absolute block number
                    const block_num = @as(u32, @intCast(group_idx)) * self.superblock.s_blocks_per_group + @as(u32, @intCast(bit_idx));

                    // Write updated superblock and BGD
                    try self.writeSuperblock();
                    try self.writeBlockGroupDescriptor(@intCast(group_idx));

                    return block_num;
                }
            }
        }

        return error.NoSpaceLeft;
    }

    /// Free a block (mark as unused in bitmap)
    pub fn freeBlock(self: *Ext2Filesystem, block_num: u32) !void {
        if (self.superblock.s_blocks_per_group == 0) return error.InvalidSuperblock;
        if (block_num >= self.superblock.s_blocks_count) return error.InvalidBlock;

        const group = block_num / self.superblock.s_blocks_per_group;
        const bit_idx = block_num % self.superblock.s_blocks_per_group;
        if (group >= self.block_groups.len) return error.InvalidBlock;

        const byte_idx = bit_idx / 8;
        if (byte_idx >= self.block_size or byte_idx >= 4096) return error.InvalidBlock;

        const bgd = &self.block_groups[group];

        // Read block bitmap
        var bitmap_buffer: [4096]u8 = @splat(0);
        try self.readBlock(bgd.bg_block_bitmap, &bitmap_buffer);

        // Idempotently clear bit — never double-free and corrupt counters
        const bit_in_byte: u3 = @intCast(bit_idx % 8);
        const mask = @as(u8, 1) << bit_in_byte;
        if ((bitmap_buffer[byte_idx] & mask) == 0) {
            return;
        }
        bitmap_buffer[byte_idx] &= ~mask;

        // Write bitmap back
        try self.writeBlock(bgd.bg_block_bitmap, &bitmap_buffer);

        // Update counters
        bgd.bg_free_blocks_count +|= 1;
        self.superblock.s_free_blocks_count +|= 1;

        // Write updated structures
        try self.writeSuperblock();
        try self.writeBlockGroupDescriptor(group);
    }

    /// Allocate a free inode
    pub fn allocateInode(self: *Ext2Filesystem, is_directory: bool) !u32 {
        // Search each block group for a free inode
        for (self.block_groups, 0..) |*bgd, group_idx| {
            if (bgd.bg_free_inodes_count == 0) continue;

            // Read inode bitmap
            var bitmap_buffer: [4096]u8 = @splat(0);
            try self.readBlock(bgd.bg_inode_bitmap, &bitmap_buffer);

            // Find first free bit
            const bits_per_group = Basics.math.min(self.superblock.s_inodes_per_group, self.block_size * 8);
            for (0..bits_per_group) |bit_idx| {
                const byte_idx = bit_idx / 8;
                if (byte_idx >= self.block_size) break;
                const bit_in_byte: u3 = @intCast(bit_idx % 8);

                if ((bitmap_buffer[byte_idx] & (@as(u8, 1) << bit_in_byte)) == 0) {
                    // Found free inode, mark as used
                    bitmap_buffer[byte_idx] |= (@as(u8, 1) << bit_in_byte);

                    // Write bitmap back
                    try self.writeBlock(bgd.bg_inode_bitmap, &bitmap_buffer);

                    // Update counters
                    bgd.bg_free_inodes_count -= 1;
                    self.superblock.s_free_inodes_count -= 1;

                    if (is_directory) {
                        bgd.bg_used_dirs_count +|= 1;
                    }

                    // Calculate absolute inode number (1-indexed)
                    const inode_num = @as(u32, @intCast(group_idx)) * self.superblock.s_inodes_per_group + @as(u32, @intCast(bit_idx)) + 1;

                    // Write updated structures
                    try self.writeSuperblock();
                    try self.writeBlockGroupDescriptor(@intCast(group_idx));

                    return inode_num;
                }
            }
        }

        return error.NoSpaceLeft;
    }

    /// Free an inode
    pub fn freeInode(self: *Ext2Filesystem, inode_num: u32, is_directory: bool) !void {
        if (inode_num == 0 or inode_num > self.superblock.s_inodes_count) {
            return error.InvalidInode;
        }
        if (self.superblock.s_inodes_per_group == 0) return error.InvalidSuperblock;

        const adjusted = inode_num - 1;
        const group = adjusted / self.superblock.s_inodes_per_group;
        const bit_idx = adjusted % self.superblock.s_inodes_per_group;
        if (group >= self.block_groups.len) return error.InvalidInode;

        const byte_idx = bit_idx / 8;
        if (byte_idx >= self.block_size or byte_idx >= 4096) return error.InvalidInode;

        const bgd = &self.block_groups[group];

        // Read inode bitmap
        var bitmap_buffer: [4096]u8 = @splat(0);
        try self.readBlock(bgd.bg_inode_bitmap, &bitmap_buffer);

        // Idempotently clear bit — never double-free and corrupt counters
        const bit_in_byte: u3 = @intCast(bit_idx % 8);
        const mask = @as(u8, 1) << bit_in_byte;
        if ((bitmap_buffer[byte_idx] & mask) == 0) {
            return;
        }
        bitmap_buffer[byte_idx] &= ~mask;

        // Write bitmap back
        try self.writeBlock(bgd.bg_inode_bitmap, &bitmap_buffer);

        // Update counters
        bgd.bg_free_inodes_count +|= 1;
        self.superblock.s_free_inodes_count +|= 1;

        if (is_directory) {
            if (bgd.bg_used_dirs_count > 0) {
                bgd.bg_used_dirs_count -= 1;
            }
        }

        // Write updated structures
        try self.writeSuperblock();
        try self.writeBlockGroupDescriptor(group);
    }

    /// Write inode to disk
    pub fn writeInode(self: *Ext2Filesystem, inode_num: u32, inode: *const Ext2Inode) !void {
        if (inode_num == 0 or inode_num > self.superblock.s_inodes_count) {
            return error.InvalidInode;
        }
        if (self.superblock.s_inodes_per_group == 0) return error.InvalidSuperblock;

        // Calculate inode location
        const group = (inode_num - 1) / self.superblock.s_inodes_per_group;
        if (group >= self.block_groups.len) return error.InvalidInode;
        const index = (inode_num - 1) % self.superblock.s_inodes_per_group;
        const inode_size = self.superblock.getInodeSize();
        if (inode_size < @sizeOf(Ext2Inode) or self.block_size > 4096) return error.InvalidSuperblock;

        const bgd = &self.block_groups[group];
        const inode_table_block = bgd.bg_inode_table;
        const inode_offset = index * inode_size;
        const block_offset = inode_offset / self.block_size;
        const offset_in_block = inode_offset % self.block_size;
        if (offset_in_block + @sizeOf(Ext2Inode) > self.block_size) return error.InvalidInode;

        // Read block containing inode (sliced strictly to self.block_size)
        var buffer: [4096]u8 = @splat(0);
        try self.readBlock(inode_table_block + block_offset, &buffer);

        // Copy inode data
        const inode_bytes = Basics.mem.asBytes(inode);
        @memcpy(buffer[offset_in_block .. offset_in_block + @sizeOf(Ext2Inode)], inode_bytes);

        // Write only self.block_size bytes back so adjacent blocks are never overwritten
        try self.writeBlock(inode_table_block + block_offset, &buffer);
    }

    /// Write data to an inode (allocates blocks as needed)
    pub fn writeInodeData(self: *Ext2Filesystem, inode_num: u32, inode: *Ext2Inode, offset: u64, data: []const u8) !usize {
        // Cap against u32 i_size to prevent overflow/truncation panic
        const max_u32: u64 = Basics.math.maxInt(u32);
        if (offset > max_u32 or data.len > max_u32 - offset) {
            return error.FileTooLarge;
        }

        var bytes_written: usize = 0;
        var current_offset = offset;

        while (bytes_written < data.len) {
            const block_index = current_offset / self.block_size;
            const offset_in_block = current_offset % self.block_size;
            const bytes_in_block = Basics.math.min(self.block_size - @as(u32, @intCast(offset_in_block)), @as(u32, @intCast(data.len - bytes_written)));

            // Get or allocate block
            var block_num = try self.getInodeBlock(inode, @intCast(block_index));
            if (block_num == 0) {
                block_num = try self.allocateBlock();
                try self.setInodeBlock(inode, @intCast(block_index), block_num);
            }

            // Read block, modify, write back
            var block_buffer: [4096]u8 = @splat(0);
            if (offset_in_block != 0 or bytes_in_block < self.block_size) {
                // Partial block write, need to read first
                try self.readBlock(block_num, &block_buffer);
            }

            @memcpy(block_buffer[offset_in_block .. offset_in_block + bytes_in_block], data[bytes_written .. bytes_written + bytes_in_block]);
            try self.writeBlock(block_num, &block_buffer);

            bytes_written += bytes_in_block;
            current_offset += bytes_in_block;
        }

        // Update inode size if we extended the file
        const new_size = offset + bytes_written;
        if (new_size > inode.i_size) {
            inode.i_size = @intCast(new_size);
            try self.writeInode(inode_num, inode);
        }

        return bytes_written;
    }

    /// Set a specific block pointer in an inode (handles indirect blocks)
    fn setInodeBlock(self: *Ext2Filesystem, inode: *Ext2Inode, block_index: u32, block_num: u32) !void {
        // Direct blocks (0-11)
        if (block_index < 12) {
            inode.i_block[block_index] = block_num;
            return;
        }

        const blocks_per_indirect = self.block_size / 4;

        // Single indirect (12)
        if (block_index < 12 + blocks_per_indirect) {
            if (inode.i_block[12] == 0) {
                inode.i_block[12] = try self.allocateBlock();
                // Zero-initialize newly allocated indirect block to prevent stale pointer disclosure
                var zero_buf: [4096]u8 = @splat(0);
                try self.writeBlock(inode.i_block[12], &zero_buf);
            }

            var indirect_buffer: [4096]u8 = @splat(0);
            try self.readBlock(inode.i_block[12], &indirect_buffer);

            const indirect_table = @as([*]u32, @ptrCast(@alignCast(&indirect_buffer)));
            indirect_table[block_index - 12] = block_num;

            try self.writeBlock(inode.i_block[12], &indirect_buffer);
            return;
        }

        // Double indirect (13): indexes blocks_per_indirect^2 blocks
        const double_indirect_max = 12 + blocks_per_indirect + blocks_per_indirect * blocks_per_indirect;
        if (block_index < double_indirect_max) {
            if (inode.i_block[13] == 0) {
                inode.i_block[13] = try self.allocateBlock();
                // Zero out the new indirect block
                var zero_buf: [4096]u8 = @splat(0);
                try self.writeBlock(inode.i_block[13], &zero_buf);
            }

            const adjusted = block_index - 12 - blocks_per_indirect;
            const l1_index = adjusted / blocks_per_indirect;
            const l2_index = adjusted % blocks_per_indirect;

            // Read first-level indirect table
            var l1_buffer: [4096]u8 = undefined;
            try self.readBlock(inode.i_block[13], &l1_buffer);
            const l1_table = @as([*]u32, @ptrCast(@alignCast(&l1_buffer)));

            if (l1_table[l1_index] == 0) {
                l1_table[l1_index] = try self.allocateBlock();
                try self.writeBlock(inode.i_block[13], &l1_buffer);
                var zero_buf: [4096]u8 = @splat(0);
                try self.writeBlock(l1_table[l1_index], &zero_buf);
            }

            // Read second-level indirect table
            var l2_buffer: [4096]u8 = undefined;
            try self.readBlock(l1_table[l1_index], &l2_buffer);
            const l2_table = @as([*]u32, @ptrCast(@alignCast(&l2_buffer)));
            l2_table[l2_index] = block_num;
            try self.writeBlock(l1_table[l1_index], &l2_buffer);
            return;
        }

        // Triple indirect (14): indexes blocks_per_indirect^3 blocks
        const triple_indirect_max = double_indirect_max + blocks_per_indirect * blocks_per_indirect * blocks_per_indirect;
        if (block_index < triple_indirect_max) {
            if (inode.i_block[14] == 0) {
                inode.i_block[14] = try self.allocateBlock();
                var zero_buf: [4096]u8 = @splat(0);
                try self.writeBlock(inode.i_block[14], &zero_buf);
            }

            const adjusted = block_index - double_indirect_max;
            const l1_index = adjusted / (blocks_per_indirect * blocks_per_indirect);
            const l2_index = (adjusted / blocks_per_indirect) % blocks_per_indirect;
            const l3_index = adjusted % blocks_per_indirect;

            // Read first-level indirect table
            var l1_buffer: [4096]u8 = undefined;
            try self.readBlock(inode.i_block[14], &l1_buffer);
            const l1_table = @as([*]u32, @ptrCast(@alignCast(&l1_buffer)));

            if (l1_table[l1_index] == 0) {
                l1_table[l1_index] = try self.allocateBlock();
                try self.writeBlock(inode.i_block[14], &l1_buffer);
                var zero_buf: [4096]u8 = @splat(0);
                try self.writeBlock(l1_table[l1_index], &zero_buf);
            }

            // Read second-level indirect table
            var l2_buffer: [4096]u8 = undefined;
            try self.readBlock(l1_table[l1_index], &l2_buffer);
            const l2_table = @as([*]u32, @ptrCast(@alignCast(&l2_buffer)));

            if (l2_table[l2_index] == 0) {
                l2_table[l2_index] = try self.allocateBlock();
                try self.writeBlock(l1_table[l1_index], &l2_buffer);
                var zero_buf: [4096]u8 = @splat(0);
                try self.writeBlock(l2_table[l2_index], &zero_buf);
            }

            // Read third-level indirect table and write the block pointer
            var l3_buffer: [4096]u8 = undefined;
            try self.readBlock(l2_table[l2_index], &l3_buffer);
            const l3_table = @as([*]u32, @ptrCast(@alignCast(&l3_buffer)));
            l3_table[l3_index] = block_num;
            try self.writeBlock(l2_table[l2_index], &l3_buffer);
            return;
        }

        return error.BlockIndexTooLarge;
    }

    /// Write superblock to disk
    fn writeSuperblock(self: *Ext2Filesystem) !void {
        var sb_buffer: [1024]u8 = @splat(0);
        const sb_bytes = Basics.mem.asBytes(&self.superblock);
        const copy_len = Basics.math.min(sb_buffer.len, sb_bytes.len);
        @memcpy(sb_buffer[0..copy_len], sb_bytes[0..copy_len]);

        const lba = 2; // Superblock is at offset 1024 (LBA 2 for 512-byte sectors)
        _ = try self.block_device.write(lba, &sb_buffer);
    }

    /// Write block group descriptor to disk
    fn writeBlockGroupDescriptor(self: *Ext2Filesystem, group: u32) !void {
        if (group >= self.block_groups.len) return error.InvalidBlockGroup;
        if (self.block_size == 0 or self.block_size > 4096) return error.InvalidSuperblock;

        const bgd_start_block = if (self.block_size == 1024) 2 else 1;
        const bgd_offset = group * @sizeOf(Ext2BlockGroupDescriptor);
        const block_offset = bgd_offset / self.block_size;
        const offset_in_block = bgd_offset % self.block_size;
        if (offset_in_block + @sizeOf(Ext2BlockGroupDescriptor) > self.block_size) return error.InvalidBlockGroup;

        var buffer: [4096]u8 = @splat(0);
        try self.readBlock(bgd_start_block + block_offset, &buffer);

        const bgd_bytes = Basics.mem.asBytes(&self.block_groups[group]);
        @memcpy(buffer[offset_in_block .. offset_in_block + @sizeOf(Ext2BlockGroupDescriptor)], bgd_bytes);

        try self.writeBlock(bgd_start_block + block_offset, &buffer);
    }

    /// Create a new directory entry
    pub fn createDirEntry(self: *Ext2Filesystem, parent_inode_num: u32, name: []const u8, inode_num: u32, file_type: u8) !void {
        if (name.len == 0 or name.len > 255) {
            return error.InvalidName;
        }
        if (self.block_size < @sizeOf(Ext2DirEntry) or self.block_size > 4096) {
            return error.InvalidSuperblock;
        }

        var parent_inode = try self.readInode(parent_inode_num);
        if (!parent_inode.isDirectory()) {
            return error.NotADirectory;
        }

        const entry_size = @sizeOf(Ext2DirEntry) + name.len;
        const needed_len: u16 = @intCast((entry_size + 3) & ~@as(usize, 3)); // 4-byte alignment
        if (needed_len > self.block_size) {
            return error.InvalidName;
        }

        // Try to insert into slack space or a deleted slot in an existing directory block
        const dir_size = parent_inode.getSize();
        var block_off: u64 = 0;
        while (block_off < dir_size) : (block_off += self.block_size) {
            var block_buf: [4096]u8 = @splat(0);
            const to_read: usize = @intCast(Basics.math.min(@as(u64, self.block_size), dir_size - block_off));
            const read_len = try self.readInodeData(&parent_inode, block_off, block_buf[0..to_read]);
            if (read_len < @sizeOf(Ext2DirEntry)) break;

            var offset: usize = 0;
            while (offset + @sizeOf(Ext2DirEntry) <= read_len) {
                if ((offset & 3) != 0) break;
                const entry: *Ext2DirEntry = @ptrCast(@alignCast(block_buf[offset..].ptr));
                if (entry.rec_len < @sizeOf(Ext2DirEntry) or (entry.rec_len & 3) != 0 or offset + entry.rec_len > self.block_size) {
                    break;
                }

                // Case 1: Reuse an unused/deleted entry slot with enough space
                if (entry.inode == 0 and entry.rec_len >= needed_len) {
                    const slot_rec_len = entry.rec_len;
                    @memset(block_buf[offset .. offset + slot_rec_len], 0);
                    entry.* = .{
                        .inode = inode_num,
                        .rec_len = slot_rec_len,
                        .name_len = @intCast(name.len),
                        .file_type = file_type,
                    };
                    @memcpy(block_buf[offset + @sizeOf(Ext2DirEntry) ..][0..name.len], name);
                    _ = try self.writeInodeData(parent_inode_num, &parent_inode, block_off, block_buf[0..self.block_size]);
                    return;
                }

                // Case 2: Split trailing slack space after an active entry
                if (entry.inode != 0 and @sizeOf(Ext2DirEntry) + @as(usize, entry.name_len) <= entry.rec_len) {
                    const actual_len: u16 = @intCast((@sizeOf(Ext2DirEntry) + @as(usize, entry.name_len) + 3) & ~@as(usize, 3));
                    if (entry.rec_len >= actual_len and (entry.rec_len - actual_len) >= needed_len) {
                        const new_rec_len: u16 = entry.rec_len - actual_len;
                        entry.rec_len = actual_len;
                        const new_offset = offset + actual_len;
                        @memset(block_buf[new_offset .. new_offset + new_rec_len], 0);
                        const new_entry: *Ext2DirEntry = @ptrCast(@alignCast(block_buf[new_offset..].ptr));
                        new_entry.* = .{
                            .inode = inode_num,
                            .rec_len = new_rec_len,
                            .name_len = @intCast(name.len),
                            .file_type = file_type,
                        };
                        @memcpy(block_buf[new_offset + @sizeOf(Ext2DirEntry) ..][0..name.len], name);
                        _ = try self.writeInodeData(parent_inode_num, &parent_inode, block_off, block_buf[0..self.block_size]);
                        return;
                    }
                }

                offset += entry.rec_len;
            }
        }

        // No slack space available: append a fresh zero-filled directory block
        // whose single entry's rec_len spans to the end of the block.
        const new_block_offset = ((dir_size + self.block_size - 1) / self.block_size) * self.block_size;
        var entry_buffer: [4096]u8 = @splat(0);
        const entry: *Ext2DirEntry = @ptrCast(@alignCast(&entry_buffer));
        entry.* = .{
            .inode = inode_num,
            .rec_len = @intCast(self.block_size),
            .name_len = @intCast(name.len),
            .file_type = file_type,
        };
        @memcpy(entry_buffer[@sizeOf(Ext2DirEntry)..][0..name.len], name);

        _ = try self.writeInodeData(parent_inode_num, &parent_inode, new_block_offset, entry_buffer[0..self.block_size]);
    }

    /// Delete a directory entry by name
    pub fn deleteDirEntry(self: *Ext2Filesystem, parent_inode_num: u32, name: []const u8) !void {
        if (name.len == 0 or name.len > 255) {
            return error.InvalidName;
        }
        if (self.block_size < @sizeOf(Ext2DirEntry) or self.block_size > 4096) {
            return error.InvalidSuperblock;
        }

        var parent_inode = try self.readInode(parent_inode_num);
        if (!parent_inode.isDirectory()) {
            return error.NotADirectory;
        }

        // Read directory entries
        const dir_size = parent_inode.getSize();
        var dir_buffer = try self.allocator.alloc(u8, @intCast(dir_size));
        defer self.allocator.free(dir_buffer);

        const read_len = try self.readInodeData(&parent_inode, 0, dir_buffer);

        // Find entry with strict bounds, alignment, block-boundary, and u16-overflow checks
        var offset: usize = 0;
        var prev_entry: ?*Ext2DirEntry = null;
        var prev_offset: usize = 0;

        while (offset + @sizeOf(Ext2DirEntry) <= read_len) {
            // Never merge directory entries across block boundaries
            if (offset % self.block_size == 0) {
                prev_entry = null;
            }
            if ((offset & 3) != 0) {
                return error.CorruptDirectory;
            }

            const entry: *Ext2DirEntry = @ptrCast(@alignCast(dir_buffer[offset..].ptr));
            if (entry.rec_len < @sizeOf(Ext2DirEntry) or (entry.rec_len & 3) != 0) {
                return error.CorruptDirectory;
            }
            if (offset + entry.rec_len > read_len) {
                return error.CorruptDirectory;
            }
            if ((offset % self.block_size) + entry.rec_len > self.block_size) {
                return error.CorruptDirectory;
            }
            if (@sizeOf(Ext2DirEntry) + @as(usize, entry.name_len) > entry.rec_len) {
                return error.CorruptDirectory;
            }

            if (entry.inode != 0) {
                const entry_name = dir_buffer[offset + @sizeOf(Ext2DirEntry) ..][0..entry.name_len];
                if (Basics.mem.eql(u8, entry_name, name)) {
                    // Found entry to delete
                    if (prev_entry) |prev| {
                        const add_res = @addWithOverflow(prev.rec_len, entry.rec_len);
                        if (add_res[1] == 0 and (prev_offset % self.block_size) + add_res[0] <= self.block_size) {
                            prev.rec_len = add_res[0];
                            entry.inode = 0;
                        } else {
                            entry.inode = 0;
                        }
                    } else {
                        // First entry in block, mark as deleted by setting inode to 0
                        entry.inode = 0;
                    }

                    // Write modified directory back
                    _ = try self.writeInodeData(parent_inode_num, &parent_inode, 0, dir_buffer[0..read_len]);
                    return;
                }
            }

            prev_entry = entry;
            prev_offset = offset;
            offset += entry.rec_len;
        }

        return error.FileNotFound;
    }
};

// ============================================================================
// VFS Integration
// ============================================================================

const ext2_inode_ops = vfs.InodeOps{
    .lookup = null,
    .create = null,
    .mkdir = null,
    .rmdir = null,
    .unlink = null,
    .symlink = null,
    .rename = null,
    .readlink = null,
    .truncate = null,
    .destroy = null,
};

fn ext2AllocInode(sb: *vfs.Superblock) anyerror!*vfs.Inode {
    const ext2_fs: *Ext2Filesystem = @ptrCast(@alignCast(sb.fs_data orelse return error.InvalidSuperblock));
    const ino = try ext2_fs.allocateInode(false);
    const inode = try ext2_fs.allocator.create(vfs.Inode);
    inode.* = vfs.Inode.init(ino, .Regular, &ext2_inode_ops);
    inode.sb = sb;
    inode.allocator = ext2_fs.allocator;
    return inode;
}

fn ext2DestroyInode(sb: *vfs.Superblock, inode: *vfs.Inode) void {
    const ext2_fs: *Ext2Filesystem = @ptrCast(@alignCast(sb.fs_data orelse return));
    inode.release(ext2_fs.allocator);
}

const ext2_sb_ops = vfs.SuperblockOps{
    .alloc_inode = ext2AllocInode,
    .destroy_inode = ext2DestroyInode,
    .write_inode = null,
    .sync_fs = null,
    .statfs = null,
};

pub fn mount(allocator: Basics.Allocator, device: *block.BlockDevice) !*vfs.Superblock {
    const ext2_fs = try Ext2Filesystem.init(allocator, device);
    errdefer ext2_fs.deinit();

    // Create root inode
    const root_ext2_inode = try ext2_fs.getRootInode();
    const root_inode = try allocator.create(vfs.Inode);
    errdefer allocator.destroy(root_inode);
    root_inode.* = vfs.Inode.init(2, .Directory, &ext2_inode_ops);
    root_inode.mode = vfs.FileMode.fromOctal(root_ext2_inode.i_mode & 0x0FFF);
    root_inode.size = root_ext2_inode.i_size;
    root_inode.allocator = allocator;

    const sb = try allocator.create(vfs.Superblock);
    sb.* = vfs.Superblock.init("ext2", ext2_fs.block_size, root_inode, &ext2_sb_ops);
    sb.fs_data = ext2_fs;
    root_inode.sb = sb;

    return sb;
}
// ============================================================================
// Tests
// ============================================================================

test "ext2 superblock validation" {
    var sb: Ext2Superblock = undefined;
    sb.s_magic = Ext2Superblock.EXT2_SUPER_MAGIC;

    try Basics.testing.expect(sb.isValid());
}

test "ext2 inode type detection" {
    var inode: Ext2Inode = undefined;

    inode.i_mode = Ext2Inode.S_IFDIR | 0o755;
    try Basics.testing.expect(inode.isDirectory());
    try Basics.testing.expect(!inode.isRegularFile());

    inode.i_mode = Ext2Inode.S_IFREG | 0o644;
    try Basics.testing.expect(!inode.isDirectory());
    try Basics.testing.expect(inode.isRegularFile());
}

test "ext2 block size calculation" {
    var sb: Ext2Superblock = undefined;
    sb.s_log_block_size = 0; // 1024 bytes
    try Basics.testing.expectEqual(@as(u32, 1024), sb.getBlockSize());

    sb.s_log_block_size = 1; // 2048 bytes
    try Basics.testing.expectEqual(@as(u32, 2048), sb.getBlockSize());

    sb.s_log_block_size = 2; // 4096 bytes
    try Basics.testing.expectEqual(@as(u32, 4096), sb.getBlockSize());
}
