// Home Programming Language - FAT32 File System Driver
// FAT32 filesystem support for compatibility

const Basics = @import("basics");
const vfs = @import("vfs.zig");
const block = @import("block.zig");

// ============================================================================
// FAT32 Boot Sector
// ============================================================================

fn readU16Le(buf: []const u8, offset: usize) u16 {
    return @as(u16, buf[offset]) | (@as(u16, buf[offset + 1]) << 8);
}

fn readU32Le(buf: []const u8, offset: usize) u32 {
    return @as(u32, buf[offset]) |
        (@as(u32, buf[offset + 1]) << 8) |
        (@as(u32, buf[offset + 2]) << 16) |
        (@as(u32, buf[offset + 3]) << 24);
}

fn writeU32Le(buf: []u8, offset: usize, value: u32) void {
    buf[offset] = @truncate(value);
    buf[offset + 1] = @truncate(value >> 8);
    buf[offset + 2] = @truncate(value >> 16);
    buf[offset + 3] = @truncate(value >> 24);
}

pub const Fat32BootSector = extern struct {
    jump_boot: [3]u8,
    oem_name: [8]u8,
    bytes_per_sector: u16 align(1),
    sectors_per_cluster: u8,
    reserved_sectors: u16 align(1),
    num_fats: u8,
    root_entries: u16 align(1),
    total_sectors_16: u16 align(1),
    media_type: u8,
    fat_size_16: u16 align(1),
    sectors_per_track: u16 align(1),
    num_heads: u16 align(1),
    hidden_sectors: u32 align(1),
    total_sectors_32: u32 align(1),

    // FAT32 Extended Boot Record
    fat_size_32: u32 align(1),
    ext_flags: u16 align(1),
    fs_version: u16 align(1),
    root_cluster: u32 align(1),
    fs_info_sector: u16 align(1),
    backup_boot_sector: u16 align(1),
    reserved: [12]u8,
    drive_number: u8,
    reserved1: u8,
    boot_signature: u8,
    volume_id: u32 align(1),
    volume_label: [11]u8,
    fs_type: [8]u8,

    /// Parse FAT32 BPB from raw 512-byte boot sector using explicit LE byte offsets.
    pub fn parse(raw: *const [512]u8) Fat32BootSector {
        var bpb: Fat32BootSector = undefined;
        @memcpy(&bpb.jump_boot, raw[0..3]);
        @memcpy(&bpb.oem_name, raw[3..11]);
        bpb.bytes_per_sector = readU16Le(raw, 11);
        bpb.sectors_per_cluster = raw[13];
        bpb.reserved_sectors = readU16Le(raw, 14);
        bpb.num_fats = raw[16];
        bpb.root_entries = readU16Le(raw, 17);
        bpb.total_sectors_16 = readU16Le(raw, 19);
        bpb.media_type = raw[21];
        bpb.fat_size_16 = readU16Le(raw, 22);
        bpb.sectors_per_track = readU16Le(raw, 24);
        bpb.num_heads = readU16Le(raw, 26);
        bpb.hidden_sectors = readU32Le(raw, 28);
        bpb.total_sectors_32 = readU32Le(raw, 32);
        bpb.fat_size_32 = readU32Le(raw, 36);
        bpb.ext_flags = readU16Le(raw, 40);
        bpb.fs_version = readU16Le(raw, 42);
        bpb.root_cluster = readU32Le(raw, 44);
        bpb.fs_info_sector = readU16Le(raw, 48);
        bpb.backup_boot_sector = readU16Le(raw, 50);
        @memcpy(&bpb.reserved, raw[52..64]);
        bpb.drive_number = raw[64];
        bpb.reserved1 = raw[65];
        bpb.boot_signature = raw[66];
        bpb.volume_id = readU32Le(raw, 67);
        @memcpy(&bpb.volume_label, raw[71..82]);
        @memcpy(&bpb.fs_type, raw[82..90]);
        return bpb;
    }

    pub fn validate(self: *const Fat32BootSector) bool {
        // Check boot signature
        if (self.boot_signature != 0x29) return false;

        // Check FAT type
        const fs_type = "FAT32   ";
        if (!Basics.mem.eql(u8, &self.fs_type, fs_type)) return false;

        return true;
    }

    pub fn getFatSize(self: *const Fat32BootSector) u32 {
        if (self.fat_size_16 != 0) {
            return self.fat_size_16;
        }
        return self.fat_size_32;
    }

    pub fn getTotalSectors(self: *const Fat32BootSector) u32 {
        if (self.total_sectors_16 != 0) {
            return self.total_sectors_16;
        }
        return self.total_sectors_32;
    }

    pub fn getClusterSize(self: *const Fat32BootSector) u32 {
        return @as(u32, self.bytes_per_sector) * @as(u32, self.sectors_per_cluster);
    }
};

// ============================================================================
// FAT32 Directory Entry
// ============================================================================

pub const Fat32DirEntry = extern struct {
    name: [11]u8,
    attributes: u8,
    reserved: u8,
    creation_time_tenths: u8,
    creation_time: u16,
    creation_date: u16,
    last_access_date: u16,
    first_cluster_high: u16,
    modification_time: u16,
    modification_date: u16,
    first_cluster_low: u16,
    file_size: u32,

    pub const ATTR_READ_ONLY: u8 = 0x01;
    pub const ATTR_HIDDEN: u8 = 0x02;
    pub const ATTR_SYSTEM: u8 = 0x04;
    pub const ATTR_VOLUME_ID: u8 = 0x08;
    pub const ATTR_DIRECTORY: u8 = 0x10;
    pub const ATTR_ARCHIVE: u8 = 0x20;

    pub fn getFirstCluster(self: *const Fat32DirEntry) u32 {
        return (@as(u32, self.first_cluster_high) << 16) | self.first_cluster_low;
    }

    pub fn isDirectory(self: *const Fat32DirEntry) bool {
        return (self.attributes & ATTR_DIRECTORY) != 0;
    }

    pub fn isDeleted(self: *const Fat32DirEntry) bool {
        return self.name[0] == 0xE5;
    }

    pub fn isEmpty(self: *const Fat32DirEntry) bool {
        return self.name[0] == 0x00;
    }

    pub fn isLongName(self: *const Fat32DirEntry) bool {
        return self.attributes == 0x0F;
    }

    pub fn getName(self: *const Fat32DirEntry, buffer: []u8) []const u8 {
        var len: usize = 0;

        // Copy name (8 chars)
        for (self.name[0..8]) |c| {
            if (c == ' ') break;
            buffer[len] = c;
            len += 1;
        }

        // Check for extension
        const has_ext = self.name[8] != ' ';
        if (has_ext) {
            buffer[len] = '.';
            len += 1;

            for (self.name[8..11]) |c| {
                if (c == ' ') break;
                buffer[len] = c;
                len += 1;
            }
        }

        return buffer[0..len];
    }
};

// ============================================================================
// FAT32 Filesystem
// ============================================================================

pub const Fat32Fs = struct {
    device: *block.BlockDevice,
    boot_sector: Fat32BootSector,
    fat_start_sector: u32,
    cluster_begin_sector: u32,
    sectors_per_cluster: u32,
    bytes_per_cluster: u32,
    allocator: Basics.Allocator,

    pub fn init(allocator: Basics.Allocator, device: *block.BlockDevice) !*Fat32Fs {
        const fs = try allocator.create(Fat32Fs);
        errdefer allocator.destroy(fs);

        // Read boot sector
        var boot_buffer: [512]u8 = undefined;
        try device.read(0, 1, &boot_buffer);

        const boot_sector = Fat32BootSector.parse(&boot_buffer);
        if (!boot_sector.validate()) {
            return error.InvalidFat32;
        }

        // Validate BPB geometry to prevent div-by-zero and stack buffer overflows
        const bps: u32 = boot_sector.bytes_per_sector;
        if (bps < 512 or bps > 4096 or (bps & (bps - 1)) != 0) {
            return error.InvalidFat32;
        }
        const spc: u32 = boot_sector.sectors_per_cluster;
        if (spc == 0 or (spc & (spc - 1)) != 0) {
            return error.InvalidFat32;
        }
        const bytes_per_cluster = bps * spc;
        if (bytes_per_cluster == 0 or bytes_per_cluster > 65536) {
            return error.InvalidFat32;
        }
        if (boot_sector.num_fats == 0) {
            return error.InvalidFat32;
        }
        const fat_size = boot_sector.getFatSize();
        if (fat_size == 0) {
            return error.InvalidFat32;
        }
        const total_sectors = boot_sector.getTotalSectors();
        if (total_sectors == 0 or boot_sector.root_cluster < 2) {
            return error.InvalidFat32;
        }

        // Calculate cluster begin sector with overflow checks
        const root_dir_bytes = @as(u64, boot_sector.root_entries) * 32;
        const root_dir_sectors: u64 = (root_dir_bytes + (bps - 1)) / bps;
        const fat_sectors: u64 = @as(u64, boot_sector.num_fats) * @as(u64, fat_size);
        const cluster_begin_64: u64 = @as(u64, boot_sector.reserved_sectors) + fat_sectors + root_dir_sectors;
        if (cluster_begin_64 >= total_sectors or cluster_begin_64 > Basics.math.maxInt(u32)) {
            return error.InvalidFat32;
        }

        fs.* = .{
            .device = device,
            .boot_sector = boot_sector,
            .fat_start_sector = boot_sector.reserved_sectors,
            .cluster_begin_sector = @intCast(cluster_begin_64),
            .sectors_per_cluster = spc,
            .bytes_per_cluster = bytes_per_cluster,
            .allocator = allocator,
        };

        return fs;
    }

    pub fn deinit(self: *Fat32Fs) void {
        self.allocator.destroy(self);
    }

    fn maxCluster(self: *const Fat32Fs) u32 {
        const total_sectors = self.boot_sector.getTotalSectors();
        if (total_sectors <= self.cluster_begin_sector or self.sectors_per_cluster == 0) return 2;
        const data_clusters = (total_sectors - self.cluster_begin_sector) / self.sectors_per_cluster;
        const sum = @addWithOverflow(data_clusters, @as(u32, 2));
        return if (sum[1] != 0) 0x0FFFFFF7 else Basics.math.min(sum[0], 0x0FFFFFF7);
    }

    fn checkedClusterToSector(self: *const Fat32Fs, cluster: u32) !u32 {
        if (cluster < 2 or cluster >= self.maxCluster()) {
            return error.InvalidCluster;
        }
        const mul = @mulWithOverflow(cluster - 2, self.sectors_per_cluster);
        if (mul[1] != 0) return error.InvalidCluster;
        const add = @addWithOverflow(self.cluster_begin_sector, mul[0]);
        if (add[1] != 0) return error.InvalidCluster;
        return add[0];
    }

    pub fn clusterToSector(self: *const Fat32Fs, cluster: u32) u32 {
        if (cluster < 2) return self.cluster_begin_sector;
        return self.cluster_begin_sector + (cluster - 2) * self.sectors_per_cluster;
    }

    pub fn readCluster(self: *Fat32Fs, cluster: u32, buffer: []u8) !void {
        if (buffer.len < self.bytes_per_cluster) {
            return error.BufferTooSmall;
        }

        const sector = try self.checkedClusterToSector(cluster);
        try self.device.read(sector, self.sectors_per_cluster, buffer[0..self.bytes_per_cluster]);
    }

    pub fn readFatEntry(self: *Fat32Fs, cluster: u32) !u32 {
        if (cluster < 2 or cluster >= self.maxCluster()) {
            return error.InvalidCluster;
        }
        const bps: u64 = self.boot_sector.bytes_per_sector;
        const fat_offset: u64 = @as(u64, cluster) * 4;
        const fat_sector_64 = @as(u64, self.fat_start_sector) + (fat_offset / bps);
        if (fat_sector_64 > Basics.math.maxInt(u32)) return error.InvalidCluster;
        const entry_offset: usize = @intCast(fat_offset % bps);
        if (entry_offset + 4 > bps) return error.InvalidCluster;

        var sector_buffer: [4096]u8 = undefined;
        const sector_slice = sector_buffer[0..@as(usize, self.boot_sector.bytes_per_sector)];
        try self.device.read(@intCast(fat_sector_64), 1, sector_slice);

        return readU32Le(sector_slice, entry_offset) & 0x0FFFFFFF;
    }

    pub fn isEndOfChain(cluster: u32) bool {
        return cluster >= 0x0FFFFFF8;
    }

    // ========================================================================
    // Write Support
    // ========================================================================

    /// Write a cluster to disk
    pub fn writeCluster(self: *Fat32Fs, cluster: u32, data: []const u8) !void {
        if (data.len < self.bytes_per_cluster) {
            return error.BufferTooSmall;
        }

        const sector = try self.checkedClusterToSector(cluster);
        try self.device.write(sector, self.sectors_per_cluster, data[0..self.bytes_per_cluster]);
    }

    /// Write a FAT entry
    pub fn writeFatEntry(self: *Fat32Fs, cluster: u32, value: u32) !void {
        if (cluster < 2 or cluster >= self.maxCluster()) {
            return error.InvalidCluster;
        }
        const bps: u64 = self.boot_sector.bytes_per_sector;
        const fat_offset: u64 = @as(u64, cluster) * 4;
        const fat_sector_64 = @as(u64, self.fat_start_sector) + (fat_offset / bps);
        if (fat_sector_64 > Basics.math.maxInt(u32)) return error.InvalidCluster;
        const fat_sector: u32 = @intCast(fat_sector_64);
        const entry_offset: usize = @intCast(fat_offset % bps);
        if (entry_offset + 4 > bps) return error.InvalidCluster;

        // Read sector
        var sector_buffer: [4096]u8 = undefined;
        const sector_slice = sector_buffer[0..@as(usize, self.boot_sector.bytes_per_sector)];
        try self.device.read(fat_sector, 1, sector_slice);

        // Modify entry (preserve top 4 bits)
        const existing = readU32Le(sector_slice, entry_offset);
        const masked_value = value & 0x0FFFFFFF;
        writeU32Le(sector_slice, entry_offset, (existing & 0xF0000000) | masked_value);

        // Write back
        try self.device.write(fat_sector, 1, sector_slice);

        // Write to all FAT copies
        var fat_num: u32 = 1;
        while (fat_num < self.boot_sector.num_fats) : (fat_num += 1) {
            const mirror_sector = fat_sector + (fat_num * self.boot_sector.getFatSize());
            try self.device.write(mirror_sector, 1, sector_slice);
        }
    }

    /// Allocate a free cluster
    pub fn allocateCluster(self: *Fat32Fs) !u32 {
        // Start search from cluster 2 (first valid data cluster)
        var cluster: u32 = 2;
        const max_cluster = self.maxCluster();

        while (cluster < max_cluster) : (cluster += 1) {
            const entry = try self.readFatEntry(cluster);
            if (entry == 0) {
                // Found free cluster, mark as end of chain
                try self.writeFatEntry(cluster, 0x0FFFFFFF);
                return cluster;
            }
        }

        return error.NoSpaceLeft;
    }

    /// Free a cluster chain starting from given cluster
    pub fn freeClusterChain(self: *Fat32Fs, start_cluster: u32) !void {
        var cluster = start_cluster;
        const max_cluster = self.maxCluster();
        var steps: u32 = 0;

        while (cluster >= 2 and cluster < max_cluster and !isEndOfChain(cluster) and steps < max_cluster) : (steps += 1) {
            const next_cluster = try self.readFatEntry(cluster);
            try self.writeFatEntry(cluster, 0); // Mark as free
            if (next_cluster == cluster) break; // Guard against cyclic FAT
            cluster = next_cluster;
        }
    }

    /// Link two clusters in the FAT
    pub fn linkClusters(self: *Fat32Fs, cluster: u32, next_cluster: u32) !void {
        try self.writeFatEntry(cluster, next_cluster);
    }

    /// Write data to a file starting at given cluster, returning the first cluster.
    pub fn writeFile(self: *Fat32Fs, start_cluster: u32, data: []const u8) !u32 {
        var bytes_written: usize = 0;
        var first_cluster: u32 = start_cluster;
        var current_cluster = start_cluster;
        var prev_cluster: u32 = 0;

        while (bytes_written < data.len) {
            // Allocate new cluster if needed
            if (current_cluster < 2 or isEndOfChain(current_cluster)) {
                const new_cluster = try self.allocateCluster();
                if (first_cluster < 2) {
                    first_cluster = new_cluster;
                }
                if (prev_cluster != 0) {
                    try self.linkClusters(prev_cluster, new_cluster);
                }
                current_cluster = new_cluster;
            }

            // Write data to cluster
            const bytes_to_write = Basics.math.min(self.bytes_per_cluster, data.len - bytes_written);
            var cluster_buffer: [65536]u8 = @splat(0); // Max cluster size

            // Read existing data if partial write
            if (bytes_to_write < self.bytes_per_cluster) {
                try self.readCluster(current_cluster, cluster_buffer[0..self.bytes_per_cluster]);
            }

            // Copy new data
            @memcpy(cluster_buffer[0..bytes_to_write], data[bytes_written..][0..bytes_to_write]);
            try self.writeCluster(current_cluster, cluster_buffer[0..self.bytes_per_cluster]);

            bytes_written += bytes_to_write;
            prev_cluster = current_cluster;

            // Get next cluster
            if (bytes_written < data.len) {
                const next = try self.readFatEntry(current_cluster);
                if (next < 2 or isEndOfChain(next)) {
                    current_cluster = 0; // Will allocate on next iteration
                } else {
                    current_cluster = next;
                }
            }
        }

        // Mark end of chain
        if (current_cluster >= 2 and !isEndOfChain(current_cluster)) {
            try self.writeFatEntry(current_cluster, 0x0FFFFFFF);
        }

        return first_cluster;
    }

    /// Create a directory entry
    pub fn createDirEntry(self: *Fat32Fs, dir_cluster: u32, name: []const u8, attributes: u8, first_cluster: u32, size: u32) !void {
        const max_cluster = self.maxCluster();
        if (dir_cluster < 2 or dir_cluster >= max_cluster) {
            return error.InvalidCluster;
        }
        var cluster = dir_cluster;
        var steps: u32 = 0;

        while (cluster >= 2 and cluster < max_cluster and !isEndOfChain(cluster) and steps < max_cluster) : (steps += 1) {
            var dir_buffer: [65536]u8 = undefined;
            try self.readCluster(cluster, dir_buffer[0..self.bytes_per_cluster]);

            // Find free entry (first byte == 0x00 or 0xE5)
            var offset: usize = 0;
            while (offset + @sizeOf(Fat32DirEntry) <= self.bytes_per_cluster) : (offset += 32) {
                const entry: *Fat32DirEntry = @ptrCast(@alignCast(&dir_buffer[offset]));

                if (entry.name[0] == 0x00 or entry.name[0] == 0xE5) {
                    // Found free entry, create new one
                    var short_name: [11]u8 = @splat(' ');
                    const copy_len = Basics.math.min(name.len, 11);
                    @memcpy(short_name[0..copy_len], name[0..copy_len]);

                    entry.* = .{
                        .name = short_name,
                        .attributes = attributes,
                        .reserved = 0,
                        .creation_time_tenths = 0,
                        .creation_time = 0,
                        .creation_date = 0,
                        .last_access_date = 0,
                        .first_cluster_high = @intCast(first_cluster >> 16),
                        .modification_time = 0,
                        .modification_date = 0,
                        .first_cluster_low = @intCast(first_cluster & 0xFFFF),
                        .file_size = size,
                    };

                    // Write directory cluster back
                    try self.writeCluster(cluster, dir_buffer[0..self.bytes_per_cluster]);
                    return;
                }
            }

            // Move to next cluster in directory (with cycle & bounds guard)
            const next = try self.readFatEntry(cluster);
            if (next == cluster or next < 2) break;
            cluster = next;
        }

        return error.DirectoryFull;
    }

    /// Delete a directory entry by name
    pub fn deleteDirEntry(self: *Fat32Fs, dir_cluster: u32, name: []const u8) !void {
        const max_cluster = self.maxCluster();
        if (dir_cluster < 2 or dir_cluster >= max_cluster) {
            return error.InvalidCluster;
        }
        var cluster = dir_cluster;
        var steps: u32 = 0;

        while (cluster >= 2 and cluster < max_cluster and !isEndOfChain(cluster) and steps < max_cluster) : (steps += 1) {
            var dir_buffer: [65536]u8 = undefined;
            try self.readCluster(cluster, dir_buffer[0..self.bytes_per_cluster]);

            var offset: usize = 0;
            while (offset + @sizeOf(Fat32DirEntry) <= self.bytes_per_cluster) : (offset += 32) {
                const entry: *Fat32DirEntry = @ptrCast(@alignCast(&dir_buffer[offset]));

                if (entry.name[0] == 0x00) return error.FileNotFound; // End of directory

                if (entry.name[0] != 0xE5 and !entry.isLongName()) {
                    var name_buf: [12]u8 = undefined;
                    const formatted_name = entry.getName(&name_buf);
                    const raw_trimmed = Basics.mem.trimRight(u8, &entry.name, " \x00");
                    if (Basics.mem.eql(u8, formatted_name, name) or Basics.mem.eql(u8, raw_trimmed, name)) {
                        // Mark as deleted
                        entry.name[0] = 0xE5;

                        // Write directory cluster back
                        try self.writeCluster(cluster, dir_buffer[0..self.bytes_per_cluster]);

                        // Free the file's cluster chain
                        const file_cluster = entry.getFirstCluster();
                        if (file_cluster >= 2) {
                            try self.freeClusterChain(file_cluster);
                        }

                        return;
                    }
                }
            }

            const next = try self.readFatEntry(cluster);
            if (next == cluster or next < 2) break;
            cluster = next;
        }

        return error.FileNotFound;
    }
};

// ============================================================================
// FAT32 VFS Integration
// ============================================================================

const fat32_inode_ops = vfs.InodeOps{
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

fn fat32AllocInode(sb: *vfs.Superblock) anyerror!*vfs.Inode {
    const fs: *Fat32Fs = @ptrCast(@alignCast(sb.fs_data orelse return error.InvalidSuperblock));
    const cluster = try fs.allocateCluster();
    const inode = try fs.allocator.create(vfs.Inode);
    inode.* = vfs.Inode.init(cluster, .Regular, &fat32_inode_ops);
    inode.sb = sb;
    inode.allocator = fs.allocator;
    return inode;
}

fn fat32DestroyInode(sb: *vfs.Superblock, inode: *vfs.Inode) void {
    const fs: *Fat32Fs = @ptrCast(@alignCast(sb.fs_data orelse return));
    inode.release(fs.allocator);
}

const fat32_sb_ops = vfs.SuperblockOps{
    .alloc_inode = fat32AllocInode,
    .destroy_inode = fat32DestroyInode,
    .write_inode = null,
    .sync_fs = null,
    .statfs = null,
};

pub fn mount(allocator: Basics.Allocator, device: *block.BlockDevice) !*vfs.Superblock {
    const fs = try Fat32Fs.init(allocator, device);
    errdefer fs.deinit();

    // Create root inode from root cluster using static-lifetime vtables (never stack locals!)
    const root_inode = try allocator.create(vfs.Inode);
    errdefer allocator.destroy(root_inode);
    root_inode.* = vfs.Inode.init(fs.boot_sector.root_cluster, .Directory, &fat32_inode_ops);
    root_inode.allocator = allocator;

    const sb = try allocator.create(vfs.Superblock);
    sb.* = vfs.Superblock.init("fat32", fs.bytes_per_cluster, root_inode, &fat32_sb_ops);
    sb.fs_data = fs;
    root_inode.sb = sb;

    return sb;
}

// ============================================================================
// Tests
// ============================================================================

test "FAT32 boot sector" {
    var boot: Fat32BootSector = undefined;
    boot.boot_signature = 0x29;
    boot.fs_type = "FAT32   ".*;

    try Basics.testing.expect(boot.validate());
}
