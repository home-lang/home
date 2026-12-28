// Home Programming Language - tmpfs (Temporary File System)
// In-memory file system for /tmp and ramdisks

const Basics = @import("basics");
const vfs = @import("vfs.zig");
const atomic = @import("atomic.zig");
const sync = @import("sync.zig");

// ============================================================================
// tmpfs Inode Data
// ============================================================================

pub const TmpfsInodeData = struct {
    data: ?[]u8,
    capacity: usize,
    allocator: Basics.Allocator,
    lock: sync.RwLock,

    pub fn init(allocator: Basics.Allocator) TmpfsInodeData {
        return .{
            .data = null,
            .capacity = 0,
            .allocator = allocator,
            .lock = sync.RwLock.init(),
        };
    }

    pub fn deinit(self: *TmpfsInodeData) void {
        if (self.data) |data| {
            self.allocator.free(data);
        }
    }

    pub fn resize(self: *TmpfsInodeData, new_size: usize) !void {
        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        if (new_size == 0) {
            if (self.data) |data| {
                self.allocator.free(data);
            }
            self.data = null;
            self.capacity = 0;
            return;
        }

        if (self.data) |old_data| {
            if (new_size <= self.capacity) {
                // Zero truncated tail so later re-growth cannot expose old data
                if (new_size < old_data.len) {
                    @memset(old_data[new_size..], 0);
                }
                return;
            }

            const new_data = try self.allocator.alloc(u8, new_size);
            @memcpy(new_data[0..old_data.len], old_data);
            // Zero-initialize newly grown bytes to prevent kernel heap disclosure
            @memset(new_data[old_data.len..], 0);
            self.allocator.free(old_data);
            self.data = new_data;
            self.capacity = new_size;
        } else {
            const new_data = try self.allocator.alloc(u8, new_size);
            @memset(new_data, 0);
            self.data = new_data;
            self.capacity = new_size;
        }
    }

    pub fn read(self: *TmpfsInodeData, offset: u64, file_size: u64, buffer: []u8) !usize {
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        const data = self.data orelse return 0;
        const effective_len = Basics.math.min(@as(u64, data.len), file_size);

        if (offset >= effective_len) return 0;

        const available: usize = @intCast(effective_len - offset);
        const to_read = Basics.math.min(buffer.len, available);

        @memcpy(buffer[0..to_read], data[@intCast(offset)..][0..to_read]);
        return to_read;
    }

    pub fn write(self: *TmpfsInodeData, offset: u64, data: []const u8) !usize {
        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        // Guard against u64/usize overflow when computing end position and aligned capacity.
        if (offset > Basics.math.maxInt(u64) - data.len) return error.SizeOverflow;
        const end_pos_u64 = offset + data.len;
        const max_alignable: u64 = @as(u64, Basics.math.maxInt(usize)) - 4095;
        if (end_pos_u64 > max_alignable) return error.SizeOverflow;
        const end_pos: usize = @intCast(end_pos_u64);
        const off_usize: usize = @intCast(offset);

        // Resize if needed — call the unlocked variant since we already hold
        // the write lock (resize() would re-acquire and deadlock).
        if (self.data == null or end_pos > self.capacity) {
            const new_capacity = Basics.mem.alignForward(usize, end_pos, 4096);
            try self.resizeUnlocked(new_capacity);
        }

        const buffer = self.data.?;
        @memcpy(buffer[off_usize..][0..data.len], data);

        return data.len;
    }

    /// Resize implementation without locking. Caller must hold the write lock.
    fn resizeUnlocked(self: *TmpfsInodeData, new_size: usize) !void {
        if (new_size == 0) {
            if (self.data) |data| {
                self.allocator.free(data);
            }
            self.data = null;
            self.capacity = 0;
            return;
        }

        if (self.data) |old_data| {
            if (new_size <= self.capacity) {
                if (new_size < old_data.len) {
                    @memset(old_data[new_size..], 0);
                }
                return;
            }

            const new_data = try self.allocator.alloc(u8, new_size);
            @memcpy(new_data[0..old_data.len], old_data);
            @memset(new_data[old_data.len..], 0);
            self.allocator.free(old_data);
            self.data = new_data;
            self.capacity = new_size;
        } else {
            const new_data = try self.allocator.alloc(u8, new_size);
            @memset(new_data, 0);
            self.data = new_data;
            self.capacity = new_size;
        }
    }
};

// ============================================================================
// tmpfs Directory Entry
// ============================================================================

pub const TmpfsDirEntry = struct {
    name: [256]u8,
    name_len: usize,
    ino: u64,

    pub fn init(name: []const u8, ino: u64) TmpfsDirEntry {
        var entry_name: [256]u8 = undefined;
        const len = Basics.math.min(name.len, 255);
        @memcpy(entry_name[0..len], name[0..len]);

        return .{
            .name = entry_name,
            .name_len = len,
            .ino = ino,
        };
    }

    pub fn getName(self: *const TmpfsDirEntry) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const TmpfsDir = struct {
    entries: Basics.ArrayList(TmpfsDirEntry),
    allocator: Basics.Allocator,
    lock: sync.RwLock,

    pub fn init(allocator: Basics.Allocator) TmpfsDir {
        return .{
            .entries = Basics.ArrayList(TmpfsDirEntry).init(allocator),
            .allocator = allocator,
            .lock = sync.RwLock.init(),
        };
    }

    pub fn deinit(self: *TmpfsDir) void {
        self.entries.deinit();
    }

    pub fn addEntry(self: *TmpfsDir, name: []const u8, ino: u64) !void {
        if (name.len == 0 or name.len > 255) return error.InvalidName;
        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        for (self.entries.items) |*existing| {
            if (Basics.mem.eql(u8, existing.getName(), name)) {
                return error.AlreadyExists;
            }
        }

        const entry = TmpfsDirEntry.init(name, ino);
        try self.entries.append(entry);
    }

    pub fn removeEntry(self: *TmpfsDir, name: []const u8) !void {
        self.lock.acquireWrite();
        defer self.lock.releaseWrite();

        for (self.entries.items, 0..) |*entry, i| {
            if (Basics.mem.eql(u8, entry.getName(), name)) {
                _ = self.entries.swapRemove(i);
                return;
            }
        }
        return error.FileNotFound;
    }

    pub fn lookup(self: *TmpfsDir, name: []const u8) ?u64 {
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        for (self.entries.items) |*entry| {
            if (Basics.mem.eql(u8, entry.getName(), name)) {
                return entry.ino;
            }
        }
        return null;
    }

    pub fn isEmpty(self: *TmpfsDir) bool {
        self.lock.acquireRead();
        defer self.lock.releaseRead();

        return self.entries.items.len == 0;
    }
};

// ============================================================================
// tmpfs Superblock
// ============================================================================

pub const TmpfsSuperblock = struct {
    next_ino: atomic.AtomicU64,
    inodes: Basics.HashMap(u64, *vfs.Inode, Basics.hash_map.AutoContext(u64), 80),
    allocator: Basics.Allocator,
    lock: sync.Spinlock,

    pub fn init(allocator: Basics.Allocator) !*TmpfsSuperblock {
        const sb = try allocator.create(TmpfsSuperblock);
        sb.* = .{
            .next_ino = atomic.AtomicU64.init(2), // 1 is reserved for root
            .inodes = Basics.HashMap(u64, *vfs.Inode, Basics.hash_map.AutoContext(u64), 80).init(allocator),
            .allocator = allocator,
            .lock = sync.Spinlock.init(),
        };
        return sb;
    }

    pub fn deinit(self: *TmpfsSuperblock) void {
        var it = self.inodes.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.release(self.allocator);
        }
        self.inodes.deinit();
        self.allocator.destroy(self);
    }

    pub fn allocateIno(self: *TmpfsSuperblock) u64 {
        return self.next_ino.fetchAdd(1, .Monotonic);
    }

    pub fn registerInode(self: *TmpfsSuperblock, inode: *vfs.Inode) !void {
        self.lock.acquire();
        defer self.lock.release();

        try self.inodes.put(inode.ino, inode);
    }

    pub fn getInode(self: *TmpfsSuperblock, ino: u64) ?*vfs.Inode {
        self.lock.acquire();
        defer self.lock.release();

        return self.inodes.get(ino);
    }

    pub fn unregisterInode(self: *TmpfsSuperblock, ino: u64) ?*vfs.Inode {
        self.lock.acquire();
        defer self.lock.release();

        if (self.inodes.fetchRemove(ino)) |entry| {
            return entry.value;
        }
        return null;
    }
};

// ============================================================================
// tmpfs Operations
// ============================================================================

const tmpfs_inode_ops = vfs.InodeOps{
    .lookup = tmpfsLookup,
    .create = tmpfsCreate,
    .mkdir = tmpfsMkdir,
    .rmdir = tmpfsRmdir,
    .unlink = tmpfsUnlink,
    .symlink = null,
    .rename = null,
    .readlink = null,
    .truncate = tmpfsTruncate,
    .destroy = tmpfsDestroyInode,
};

fn tmpfsLookup(inode: *vfs.Inode, name: []const u8) !*vfs.Inode {
    if (!inode.isDirectory()) return error.NotADirectory;

    const dir: *TmpfsDir = @ptrCast(@alignCast(inode.fs_data.?));
    const ino = dir.lookup(name) orelse return error.FileNotFound;

    // Get the tmpfs superblock from the VFS superblock's fs_data,
    // NOT from the inode (which stores TmpfsDir, a different type).
    const vfs_sb = inode.sb orelse return error.FileNotFound;
    const sb: *TmpfsSuperblock = @ptrCast(@alignCast(vfs_sb.fs_data.?));
    const child_inode = sb.getInode(ino) orelse return error.FileNotFound;

    child_inode.acquire();
    return child_inode;
}

fn tmpfsCreate(parent: *vfs.Inode, name: []const u8, mode: vfs.FileMode) !*vfs.Inode {
    if (!parent.isDirectory()) return error.NotADirectory;
    if (name.len == 0 or name.len > 255) return error.InvalidName;

    const dir: *TmpfsDir = @ptrCast(@alignCast(parent.fs_data.?));
    if (dir.lookup(name) != null) return error.AlreadyExists;

    const vfs_sb = parent.sb orelse return error.FileNotFound;
    const sb: *TmpfsSuperblock = @ptrCast(@alignCast(vfs_sb.fs_data.?));

    const ino = sb.allocateIno();
    const inode = try sb.allocator.create(vfs.Inode);
    errdefer sb.allocator.destroy(inode);
    inode.* = vfs.Inode.init(ino, .Regular, &tmpfs_inode_ops);
    inode.mode = mode;
    inode.sb = vfs_sb;
    inode.allocator = sb.allocator;

    const inode_data = try sb.allocator.create(TmpfsInodeData);
    inode_data.* = TmpfsInodeData.init(sb.allocator);
    errdefer {
        inode_data.deinit();
        sb.allocator.destroy(inode_data);
    }
    inode.fs_data = inode_data;

    try sb.registerInode(inode);
    errdefer _ = sb.unregisterInode(ino);
    try dir.addEntry(name, ino);

    return inode;
}

fn tmpfsMkdir(parent: *vfs.Inode, name: []const u8, mode: vfs.FileMode) !*vfs.Inode {
    if (!parent.isDirectory()) return error.NotADirectory;
    if (name.len == 0 or name.len > 255) return error.InvalidName;

    const dir: *TmpfsDir = @ptrCast(@alignCast(parent.fs_data.?));
    if (dir.lookup(name) != null) return error.AlreadyExists;

    const vfs_sb = parent.sb orelse return error.FileNotFound;
    const sb: *TmpfsSuperblock = @ptrCast(@alignCast(vfs_sb.fs_data.?));

    const ino = sb.allocateIno();
    const inode = try sb.allocator.create(vfs.Inode);
    errdefer sb.allocator.destroy(inode);
    inode.* = vfs.Inode.init(ino, .Directory, &tmpfs_inode_ops);
    inode.mode = mode;
    inode.sb = vfs_sb;
    inode.allocator = sb.allocator;

    const new_dir = try sb.allocator.create(TmpfsDir);
    new_dir.* = TmpfsDir.init(sb.allocator);
    errdefer {
        new_dir.deinit();
        sb.allocator.destroy(new_dir);
    }
    inode.fs_data = new_dir;

    try sb.registerInode(inode);
    errdefer _ = sb.unregisterInode(ino);
    try dir.addEntry(name, ino);

    return inode;
}

fn tmpfsRmdir(parent: *vfs.Inode, name: []const u8) !void {
    if (!parent.isDirectory()) return error.NotADirectory;

    const dir: *TmpfsDir = @ptrCast(@alignCast(parent.fs_data.?));
    const vfs_sb = parent.sb orelse return error.FileNotFound;
    const sb: *TmpfsSuperblock = @ptrCast(@alignCast(vfs_sb.fs_data.?));

    const ino = dir.lookup(name) orelse return error.FileNotFound;
    const child_inode = sb.getInode(ino) orelse return error.FileNotFound;
    if (!child_inode.isDirectory()) return error.NotADirectory;

    const child_dir: *TmpfsDir = @ptrCast(@alignCast(child_inode.fs_data orelse return error.NotADirectory));
    if (!child_dir.isEmpty()) return error.DirectoryNotEmpty;

    try dir.removeEntry(name);
    const prev_links = child_inode.nlinks.fetchSub(1, .AcqRel);
    if (prev_links <= 1) {
        if (sb.unregisterInode(ino)) |removed| {
            removed.release(sb.allocator);
        }
    }
}

fn tmpfsUnlink(parent: *vfs.Inode, name: []const u8) !void {
    if (!parent.isDirectory()) return error.NotADirectory;

    const dir: *TmpfsDir = @ptrCast(@alignCast(parent.fs_data.?));
    const vfs_sb = parent.sb orelse return error.FileNotFound;
    const sb: *TmpfsSuperblock = @ptrCast(@alignCast(vfs_sb.fs_data.?));

    const ino = dir.lookup(name) orelse return error.FileNotFound;
    const child_inode = sb.getInode(ino) orelse return error.FileNotFound;
    if (child_inode.isDirectory()) return error.IsADirectory;

    try dir.removeEntry(name);
    const prev_links = child_inode.nlinks.fetchSub(1, .AcqRel);
    if (prev_links <= 1) {
        if (sb.unregisterInode(ino)) |removed| {
            removed.release(sb.allocator);
        }
    }
}

fn tmpfsTruncate(inode: *vfs.Inode, new_size: u64) !void {
    const new_size_usize = Basics.math.cast(usize, new_size) orelse return error.SizeOverflow;
    inode.lock.acquireWrite();
    defer inode.lock.releaseWrite();

    const data: *TmpfsInodeData = @ptrCast(@alignCast(inode.fs_data.?));
    try data.resize(new_size_usize);
    inode.size = new_size;
}

fn tmpfsDestroyInode(inode: *vfs.Inode) void {
    const fs_data = inode.fs_data orelse return;
    if (inode.isDirectory()) {
        const dir: *TmpfsDir = @ptrCast(@alignCast(fs_data));
        const alloc = dir.allocator;
        dir.deinit();
        alloc.destroy(dir);
    } else {
        const data: *TmpfsInodeData = @ptrCast(@alignCast(fs_data));
        const alloc = data.allocator;
        data.deinit();
        alloc.destroy(data);
    }
    inode.fs_data = null;
}

// ============================================================================
// tmpfs File Operations
// ============================================================================

const tmpfs_file_ops = vfs.FileOps{
    .read = tmpfsFileRead,
    .write = tmpfsFileWrite,
    .seek = null,
    .ioctl = null,
    .mmap = null,
    .flush = null,
};

fn tmpfsFileRead(file: *vfs.File, buffer: []u8, offset: u64) !usize {
    const data: *TmpfsInodeData = @ptrCast(@alignCast(file.inode.fs_data.?));
    return data.read(offset, file.inode.size, buffer);
}

fn tmpfsFileWrite(file: *vfs.File, data_to_write: []const u8, offset: u64) !usize {
    // VFS locking contract: File.write holds inode.lock (write) across O_APPEND writes.
    // For non-append writes, acquire inode.lock here so inode.size updates are serialized.
    const already_locked = file.flags.append;
    if (!already_locked) file.inode.lock.acquireWrite();
    defer if (!already_locked) file.inode.lock.releaseWrite();

    const data: *TmpfsInodeData = @ptrCast(@alignCast(file.inode.fs_data.?));
    const written = try data.write(offset, data_to_write);

    // Update file size under inode.lock
    const new_size = offset + written;
    if (new_size > file.inode.size) {
        file.inode.size = new_size;
    }

    return written;
}

// ============================================================================
// tmpfs Mount
// ============================================================================

pub fn mount(allocator: Basics.Allocator) !*vfs.Superblock {
    const tmpfs_sb = try TmpfsSuperblock.init(allocator);
    errdefer tmpfs_sb.deinit();

    // Create root inode
    const root_inode = try allocator.create(vfs.Inode);
    errdefer allocator.destroy(root_inode);
    root_inode.* = vfs.Inode.init(1, .Directory, &tmpfs_inode_ops);
    root_inode.allocator = allocator;

    const root_dir = try allocator.create(TmpfsDir);
    root_dir.* = TmpfsDir.init(allocator);
    errdefer {
        root_dir.deinit();
        allocator.destroy(root_dir);
    }
    root_inode.fs_data = root_dir;

    try tmpfs_sb.registerInode(root_inode);

    const sb = try allocator.create(vfs.Superblock);
    sb.* = vfs.Superblock.init("tmpfs", 4096, root_inode, &tmpfs_sb_ops);
    sb.fs_data = tmpfs_sb;
    root_inode.sb = sb;

    return sb;
}

const tmpfs_sb_ops = vfs.SuperblockOps{
    .alloc_inode = tmpfsAllocInode,
    .destroy_inode = tmpfsDestroyInodeSb,
    .write_inode = null,
    .sync_fs = null,
    .statfs = tmpfsStatFs,
};

fn tmpfsAllocInode(sb: *vfs.Superblock) !*vfs.Inode {
    const tmpfs_sb: *TmpfsSuperblock = @ptrCast(@alignCast(sb.fs_data.?));
    const ino = tmpfs_sb.allocateIno();

    const inode = try tmpfs_sb.allocator.create(vfs.Inode);
    inode.* = vfs.Inode.init(ino, .Regular, &tmpfs_inode_ops);
    inode.sb = sb;
    inode.allocator = tmpfs_sb.allocator;

    return inode;
}

fn tmpfsDestroyInodeSb(sb: *vfs.Superblock, inode: *vfs.Inode) void {
    const tmpfs_sb: *TmpfsSuperblock = @ptrCast(@alignCast(sb.fs_data.?));
    inode.release(tmpfs_sb.allocator);
}

fn tmpfsStatFs(sb: *vfs.Superblock, statfs: *vfs.StatFs) !void {
    _ = sb;
    statfs.* = .{
        .block_size = 4096,
        .total_blocks = 0,
        .free_blocks = 0,
        .available_blocks = 0,
        .total_inodes = 0,
        .free_inodes = 0,
    };
}

// ============================================================================
// Tests
// ============================================================================

test "tmpfs basic" {
    const allocator = Basics.testing.allocator;

    const sb = try mount(allocator);
    defer {
        const tmpfs_sb: *TmpfsSuperblock = @ptrCast(@alignCast(sb.fs_data.?));
        tmpfs_sb.deinit();
        allocator.destroy(sb);
    }

    try Basics.testing.expect(sb.root_inode.isDirectory());
}
