// @link "../deps/libarchive.a"

pub const lib = @import("../libarchive_sys/bindings.zig");
const Archive = lib.Archive;
pub const Seek = enum(c_int) {
    set = std.posix.SEEK_SET,
    current = std.posix.SEEK_CUR,
    end = std.posix.SEEK_END,
};

pub const BufferReadStream = struct {
    const Stream = @This();
    buf: []const u8,
    pos: usize = 0,

    block_size: usize = 16384,

    archive: *Archive,
    reading: bool = false,

    pub fn init(this: *BufferReadStream, buf: []const u8) void {
        this.* = BufferReadStream{
            .buf = buf,
            .pos = 0,
            .archive = Archive.readNew(),
            .reading = false,
        };
    }

    pub fn deinit(this: *BufferReadStream) void {
        _ = this.archive.readClose();
        _ = this.archive.readFree();
    }

    pub fn openRead(this: *BufferReadStream) Archive.Result {
        // lib.archive_read_set_open_callback(this.archive, this.);
        // _ = lib.archive_read_set_read_callback(this.archive, archive_read_callback);
        // _ = lib.archive_read_set_seek_callback(this.archive, archive_seek_callback);
        // _ = lib.archive_read_set_skip_callback(this.archive, archive_skip_callback);
        // _ = lib.archive_read_set_close_callback(this.archive, archive_close_callback);
        // // lib.archive_read_set_switch_callback(this.archive, this.archive_s);
        // _ = lib.archive_read_set_callback_data(this.archive, this);

        _ = this.archive.readSupportFormatTar();
        _ = this.archive.readSupportFormatGnutar();
        _ = this.archive.readSupportFilterGzip();

        // Ignore zeroed blocks in the archive, which occurs when multiple tar archives
        // have been concatenated together.
        // Without this option, only the contents of
        // the first concatenated archive would be read.
        _ = this.archive.readSetOptions("read_concatenated_archives");

        // _ = lib.archive_read_support_filter_none(this.archive);

        const rc = this.archive.readOpenMemory(this.buf);

        this.reading = @backingInt(rc) > -1;

        // _ = lib.archive_read_support_compression_all(this.archive);

        return rc;
    }

    pub inline fn bufLeft(this: BufferReadStream) []const u8 {
        return this.buf[this.pos..];
    }

    pub inline fn fromCtx(ctx: *anyopaque) *Stream {
        return @as(*Stream, @ptrCast(@alignCast(ctx)));
    }

    pub fn archive_close_callback(
        _: *Archive,
        _: *anyopaque,
    ) callconv(.c) c_int {
        return 0;
    }

    pub fn archive_read_callback(
        _: *Archive,
        ctx_: *anyopaque,
        buffer: [*c]*const anyopaque,
    ) callconv(.c) lib.la_ssize_t {
        var this = fromCtx(ctx_);
        const remaining = this.bufLeft();
        if (remaining.len == 0) return 0;

        const diff = @min(remaining.len, this.block_size);
        buffer.* = remaining[0..diff].ptr;
        this.pos += diff;
        return @as(isize, @intCast(diff));
    }

    pub fn archive_skip_callback(
        _: *Archive,
        ctx_: *anyopaque,
        offset: lib.la_int64_t,
    ) callconv(.c) lib.la_int64_t {
        var this = fromCtx(ctx_);
        if (this.buf.len == 0) {
            this.pos = 0;
            return 0;
        }

        const buflen: i128 = @intCast(this.buf.len);
        const pos: i128 = @intCast(@min(this.pos, this.buf.len));

        const proposed: i128 = pos + @as(i128, offset);
        const new_pos: i128 = std.math.clamp(proposed, 0, buflen);
        this.pos = @intCast(new_pos);
        return @intCast(new_pos - pos);
    }

    pub fn archive_seek_callback(
        _: *Archive,
        ctx_: *anyopaque,
        offset: lib.la_int64_t,
        whence: c_int,
    ) callconv(.c) lib.la_int64_t {
        var this = fromCtx(ctx_);
        if (this.buf.len == 0) {
            this.pos = 0;
            return 0;
        }

        const buflen: i128 = @intCast(this.buf.len);
        const pos: i128 = @intCast(@min(this.pos, this.buf.len));
        const off: i128 = @intCast(offset);

        const proposed: i128 = switch (whence) {
            std.posix.SEEK_CUR => pos + off,
            std.posix.SEEK_END => buflen + off,
            std.posix.SEEK_SET => off,
            else => return -1,
        };
        const new_pos: i128 = std.math.clamp(proposed, 0, buflen);
        this.pos = @intCast(new_pos);
        return @intCast(new_pos);
    }

    // pub fn archive_write_callback(
    //     archive: *Archive,
    //     ctx_: *anyopaque,
    //     buffer: *const anyopaque,
    //     len: usize,
    // ) callconv(.c) lib.la_ssize_t {
    //     var this = fromCtx(ctx_);
    // }

    // pub fn archive_close_callback(
    //     archive: *Archive,
    //     ctx_: *anyopaque,
    // ) callconv(.c) c_int {
    //     var this = fromCtx(ctx_);
    // }
    // pub fn archive_free_callback(
    //     archive: *Archive,
    //     ctx_: *anyopaque,
    // ) callconv(.c) c_int {
    //     var this = fromCtx(ctx_);
    // }

    // pub fn archive_switch_callback(
    //     archive: *Archive,
    //     ctx1: *anyopaque,
    //     ctx2: *anyopaque,
    // ) callconv(.c) c_int {
    //     var this = fromCtx(ctx1);
    //     var that = fromCtx(ctx2);
    // }
};

/// Validates that a symlink target doesn't escape the extraction directory.
/// Returns true if the symlink is safe (target stays within extraction dir),
/// false if it would escape (e.g., via ../ traversal or absolute path).
///
/// The check normalizes `symlink_dir/link_target` as a relative path with
/// leading `..` preserved; the target is unsafe if the result climbs above the
/// extraction root.
fn isSymlinkTargetSafe(symlink_path: []const u8, link_target: [:0]const u8, symlink_join_buf: *?*bun.PathBuffer) bool {
    // Absolute symlink targets are never safe - they could point anywhere
    if (link_target.len > 0 and link_target[0] == '/') {
        return false;
    }

    // Get the directory containing the symlink
    const symlink_dir = std.fs.path.dirname(symlink_path) orelse "";

    const join_buf = symlink_join_buf.* orelse join_buf: {
        symlink_join_buf.* = bun.path_buffer_pool.get();
        break :join_buf symlink_join_buf.*.?;
    };

    // Normalize `symlink_dir/link_target` as a RELATIVE path. An absolute fake
    // root cannot be used here: POSIX normalization clamps excess `..` at `/`,
    // so a target like `../../../packages/x` would normalize back under any
    // fake root that happens to match a real ancestor directory name.
    if (symlink_dir.len + 1 + link_target.len >= join_buf.len) {
        return false;
    }
    var written: usize = 0;
    if (symlink_dir.len > 0) {
        @memcpy(join_buf[0..symlink_dir.len], symlink_dir);
        written = symlink_dir.len;
        join_buf[written] = '/';
        written += 1;
    }
    @memcpy(join_buf[written .. written + link_target.len], link_target);
    written += link_target.len;

    // In-place normalize (allow_above_root=true preserves leading `..`).
    const resolved = resolve_path.normalizeStringBufT(u8, join_buf[0..written], join_buf, true, .posix, false);

    // Unsafe if the normalized relative path climbs above the root.
    return !(std.mem.eql(u8, resolved, "..") or strings.hasPrefixComptime(resolved, "../"));
}

/// Result of traversing parent directories of a relative extraction path on POSIX
/// without following any symlinks.
const ParentDirResult = struct {
    dir_fd: bun.FD,
    owned: bool,
    basename: [:0]const u8,

    fn deinit(self: ParentDirResult) void {
        if (self.owned) self.dir_fd.close();
    }
};

/// Opens (and optionally creates) every parent directory component of `rel_path`
/// relative to `root_fd` step-by-step using `O_DIRECTORY | O_NOFOLLOW` so that
/// chained symlinks cannot escape `root_fd`. Returns `error.SymlinkInPath` if
/// any intermediate directory component is a symlink or non-directory.
fn openParentDirNoFollow(
    root_fd: bun.FD,
    rel_path: []const u8,
    basename_buf: *bun.PathBuffer,
    create_missing: bool,
) !ParentDirResult {
    var cur_fd = root_fd;
    var cur_owned = false;
    errdefer if (cur_owned) cur_fd.close();

    var it = std.mem.tokenizeScalar(u8, rel_path, '/');
    var prev = it.next() orelse return error.InvalidPath;
    while (it.next()) |next_comp| {
        if (prev.len == 0 or std.mem.eql(u8, prev, ".") or std.mem.eql(u8, prev, "..")) {
            return error.InvalidPath;
        }
        var comp_buf: bun.PathBuffer = undefined;
        if (prev.len >= comp_buf.len) return error.NameTooLong;
        @memcpy(comp_buf[0..prev.len], prev);
        comp_buf[prev.len] = 0;
        const comp_z: [:0]const u8 = comp_buf[0..prev.len :0];

        const open_flags = bun.O.RDONLY | bun.O.DIRECTORY | bun.O.NOFOLLOW | bun.O.CLOEXEC;
        const next_fd: bun.FD = switch (bun.sys.openat(cur_fd, comp_z, open_flags, 0)) {
            .result => |fd| fd,
            .err => |e| switch (e.getErrno()) {
                .NOENT => if (create_missing) blk: {
                    switch (bun.sys.mkdiratZ(cur_fd, comp_z, 0o777)) {
                        .result => {},
                        .err => |me| if (me.getErrno() != .EXIST) {
                            return bun.errnoToZigErr(me.errno);
                        },
                    }
                    break :blk switch (bun.sys.openat(cur_fd, comp_z, open_flags, 0)) {
                        .result => |fd| fd,
                        .err => |oe| switch (oe.getErrno()) {
                            .LOOP, .NOTDIR => return error.SymlinkInPath,
                            else => return bun.errnoToZigErr(oe.errno),
                        },
                    };
                } else return error.FileNotFound,
                .LOOP, .NOTDIR => return error.SymlinkInPath,
                else => return bun.errnoToZigErr(e.errno),
            },
        };
        if (cur_owned) cur_fd.close();
        cur_fd = next_fd;
        cur_owned = true;
        prev = next_comp;
    }

    if (prev.len == 0 or std.mem.eql(u8, prev, ".") or std.mem.eql(u8, prev, "..")) {
        return error.InvalidPath;
    }
    if (prev.len >= basename_buf.len) return error.NameTooLong;
    @memcpy(basename_buf[0..prev.len], prev);
    basename_buf[prev.len] = 0;

    return .{
        .dir_fd = cur_fd,
        .owned = cur_owned,
        .basename = basename_buf[0..prev.len :0],
    };
}

/// Returns true when resolving a relative archive pathname would climb above
/// the extraction directory. Parent components are allowed when a preceding
/// component keeps them inside the root (for example `a/../b`).
fn pathEscapesExtractionRoot(comptime T: type, path: []const T) bool {
    const slash: T = @intCast('/');
    const backslash: T = @intCast('\\');
    const dot: T = @intCast('.');
    var depth: usize = 0;
    var component_start: usize = 0;
    var i: usize = 0;
    while (i <= path.len) : (i += 1) {
        const at_end = i == path.len;
        const separator = !at_end and (path[i] == slash or (comptime Environment.isWindows and path[i] == backslash));
        if (!at_end and !separator) continue;

        const component = path[component_start..i];
        if (component.len == 2 and component[0] == dot and component[1] == dot) {
            if (depth == 0) return true;
            depth -= 1;
        } else if (component.len > 0 and !(component.len == 1 and component[0] == dot)) {
            depth += 1;
        }
        component_start = i + 1;
    }
    return false;
}

test "archive extraction path containment" {
    try std.testing.expect(!pathEscapesExtractionRoot(u8, "safe/file.txt"));
    try std.testing.expect(!pathEscapesExtractionRoot(u8, "safe/../file.txt"));
    try std.testing.expect(pathEscapesExtractionRoot(u8, "../escaped/file.txt"));
    try std.testing.expect(pathEscapesExtractionRoot(u8, "safe/../../escaped/file.txt"));
}

pub const Archiver = struct {
    // impl: *lib.archive = undefined,
    // buf: []const u8 = undefined,
    // dir: FileDescriptorType = 0,

    pub const Context = struct {
        pluckers: []Plucker = &[_]Plucker{},
        overwrite_list: bun.StringArrayHashMap(void),
        all_files: EntryMap,
        pub const EntryMap = bun.ArrayHashMap(u64, [*c]u8, U64Context, false);

        pub const U64Context = struct {
            pub fn hash(_: @This(), k: u64) u32 {
                return @as(u32, @truncate(k));
            }
            pub fn eql(_: @This(), a: u64, b: u64, _: usize) bool {
                return a == b;
            }
        };
    };

    pub const Plucker = struct {
        contents: MutableString,
        filename_hash: u64 = 0,
        found: bool = false,
        fd: FileDescriptorType,

        pub fn init(filepath: bun.OSPathSlice, estimated_size: usize, allocator: std.mem.Allocator) !Plucker {
            return Plucker{
                .contents = try MutableString.init(allocator, estimated_size),
                .filename_hash = bun.hash(std.mem.sliceAsBytes(filepath)),
                .fd = .invalid,
                .found = false,
            };
        }
    };

    pub fn getOverwritingFileList(
        file_buffer: []const u8,
        root: []const u8,
        ctx: *Archiver.Context,
        comptime FilePathAppender: type,
        appender: FilePathAppender,
        comptime depth_to_skip: usize,
    ) !void {
        var entry: *Archive.Entry = undefined;

        var stream: BufferReadStream = undefined;
        stream.init(file_buffer);
        defer stream.deinit();
        _ = stream.openRead();
        const archive = stream.archive;
        const io = std.Io.Threaded.global_single_threaded.io();
        const dir: std.Io.Dir = brk: {
            const cwd = std.Io.Dir.cwd();

            // if the destination doesn't exist, we skip the whole thing since nothing can overwrite it.
            if (std.fs.path.isAbsolute(root)) {
                break :brk std.Io.Dir.openDirAbsolute(io, root, .{}) catch return;
            } else {
                break :brk cwd.openDir(io, root, .{}) catch return;
            }
        };
        defer dir.close(io);

        loop: while (true) {
            const r = archive.readNextHeader(&entry);

            switch (r) {
                .eof => break :loop,
                .retry => continue :loop,
                .failed, .fatal => return error.Fail,
                else => {
                    // do not use the utf8 name there
                    // it will require us to pull in libiconv
                    // though we should probably validate the utf8 here nonetheless
                    var pathname = entry.pathname();
                    var tokenizer = std.mem.tokenizeScalar(u8, bun.asByteSlice(pathname), std.fs.path.sep);
                    comptime var depth_i: usize = 0;
                    inline while (depth_i < depth_to_skip) : (depth_i += 1) {
                        if (tokenizer.next() == null) continue :loop;
                    }

                    var pathname_ = tokenizer.rest();
                    if (pathname_.len == 0) continue :loop;
                    pathname = std.mem.sliceTo(pathname_.ptr[0..pathname_.len :0], 0);
                    const pathname_slice = bun.asByteSlice(pathname);
                    if (pathname_slice.len == 0 or std.fs.path.isAbsolute(pathname_slice) or pathEscapesExtractionRoot(u8, pathname_slice)) {
                        continue :loop;
                    }
                    const dirname = std.mem.trim(u8, std.fs.path.dirname(pathname_slice) orelse "", std.fs.path.sep_str);

                    const size: usize = @intCast(@max(entry.size(), 0));
                    if (size > 0) {
                        const opened = dir.openFile(io, pathname, .{ .mode = .read_only }) catch continue :loop;
                        defer opened.close(io);
                        const stat_size = (try opened.stat(io)).size;

                        if (stat_size > 0) {
                            const is_already_top_level = dirname.len == 0;
                            const path_to_use_: string = brk: {
                                const __pathname: string = pathname_slice;

                                if (is_already_top_level) break :brk __pathname;

                                const index = if (comptime Environment.isWindows)
                                    std.mem.indexOfAny(u8, __pathname, "/\\") orelse break :brk __pathname
                                else
                                    std.mem.indexOfScalar(u8, __pathname, std.fs.path.sep) orelse break :brk __pathname;
                                break :brk __pathname[0..index];
                            };
                            var temp_buf: bun.PathBuffer = undefined;
                            const needed_len = path_to_use_.len + @intFromBool(!is_already_top_level);
                            if (needed_len > temp_buf.len) continue :loop;
                            bun.copy(u8, &temp_buf, path_to_use_);
                            var path_to_use: string = temp_buf[0..path_to_use_.len];
                            if (!is_already_top_level) {
                                temp_buf[path_to_use_.len] = std.fs.path.sep;
                                path_to_use = temp_buf[0 .. path_to_use_.len + 1];
                            }

                            const overwrite_entry = try ctx.overwrite_list.getOrPut(path_to_use);
                            if (!overwrite_entry.found_existing) {
                                overwrite_entry.key_ptr.* = try appender.append(@TypeOf(path_to_use), path_to_use);
                            }
                        }
                    }
                },
            }
        }
    }

    pub const ExtractOptions = struct {
        depth_to_skip: usize,
        close_handles: bool = true,
        log: bool = false,
        npm: bool = false,
    };

    pub fn extractToDir(
        file_buffer: []const u8,
        dir: std.Io.Dir,
        ctx: ?*Archiver.Context,
        comptime ContextType: type,
        appender: ContextType,
        options: ExtractOptions,
    ) !u32 {
        var entry: *Archive.Entry = undefined;

        var stream: BufferReadStream = undefined;
        stream.init(file_buffer);
        defer stream.deinit();
        _ = stream.openRead();
        const archive = stream.archive;
        var count: u32 = 0;
        const dir_fd = dir.handle;

        var symlink_join_buf: ?*bun.PathBuffer = null;
        defer if (symlink_join_buf) |join_buf| bun.path_buffer_pool.put(join_buf);

        var normalized_buf: bun.OSPathBuffer = undefined;
        var use_pwrite = Environment.isPosix;
        var use_lseek = true;

        loop: while (true) {
            const r = archive.readNextHeader(&entry);

            switch (r) {
                .eof => break :loop,
                .retry => continue :loop,
                .failed, .fatal => return error.Fail,
                else => {
                    // TODO:
                    // Due to path separator replacement and other copies that happen internally, libarchive changes the
                    // storage type of paths on windows to wide character strings. Using `archive_entry_pathname` or `archive_entry_pathname_utf8`
                    // on an wide character string will return null if there are non-ascii characters.
                    // (this can be seen by installing @fastify/send, which has a path "@fastify\send\test\fixtures\snow ☃")
                    //
                    // Ideally, we find a way to tell libarchive to not convert the strings to wide characters and also to not
                    // replace path separators. We can do both of these with our own normalization and utf8/utf16 string conversion code.
                    var pathname: bun.OSPathSliceZ = if (comptime Environment.isWindows)
                        entry.pathnameW()
                    else
                        entry.pathname();

                    if (comptime ContextType != void and @hasDecl(std.meta.Child(ContextType), "onFirstDirectoryName")) {
                        if (appender.needs_first_dirname) {
                            if (comptime Environment.isWindows) {
                                const list = std.array_list.Managed(u8).init(default_allocator);
                                var result = try strings.toUTF8ListWithType(list, pathname[0..pathname.len]);
                                // onFirstDirectoryName copies the contents of pathname to another buffer, safe to free
                                defer result.deinit();
                                appender.onFirstDirectoryName(strings.withoutTrailingSlash(result.items));
                            } else {
                                appender.onFirstDirectoryName(strings.withoutTrailingSlash(bun.asByteSlice(pathname)));
                            }
                        }
                    }

                    const kind = bun.sys.kindFromMode(entry.filetype());

                    if (options.npm) {
                        // - ignore entries other than files (`true` can only be returned if type is file)
                        //   https://github.com/npm/cli/blob/93883bb6459208a916584cad8c6c72a315cf32af/node_modules/pacote/lib/fetcher.js#L419-L441
                        if (kind != .file) continue;

                        // TODO: .npmignore, or .gitignore if it doesn't exist
                        // https://github.com/npm/cli/blob/93883bb6459208a916584cad8c6c72a315cf32af/node_modules/pacote/lib/fetcher.js#L434
                    }

                    // strip and normalize the path
                    var tokenizer = std.mem.tokenizeScalar(bun.OSPathChar, pathname, '/');
                    for (0..options.depth_to_skip) |_| {
                        if (tokenizer.next() == null) continue :loop;
                    }

                    const rest = tokenizer.rest();
                    pathname = rest.ptr[0..rest.len :0];

                    // `normalizeBufT` writes into the fixed-size OS path buffer.
                    // GNU longname records can exceed that buffer, so skip them
                    // and continue extracting later well-formed entries.
                    if (pathname.len >= normalized_buf.len) {
                        if (options.log) {
                            Output.warn("Skipping entry with a path longer than the maximum path length: {f}\n", .{
                                bun.fmt.fmtOSPath(pathname, .{}),
                            });
                        }
                        continue :loop;
                    }

                    // Filesystem *at calls interpret any leading parent traversal
                    // relative to dir_fd. Reject only paths whose component stack
                    // actually climbs above that extraction root.
                    if (pathEscapesExtractionRoot(bun.OSPathChar, pathname)) continue :loop;

                    const normalized = bun.path.normalizeBufT(bun.OSPathChar, pathname, &normalized_buf, .auto);
                    normalized_buf[normalized.len] = 0;
                    const path: [:0]bun.OSPathChar = normalized_buf[0..normalized.len :0];
                    if (path.len == 0 or path.len == 1 and path[0] == '.') continue;

                    // Skip entries whose normalized path is absolute on Windows.
                    // `openatWindows` ignores `dir_fd` for absolute inputs (drive
                    // letter or UNC), so without this guard a tar entry could
                    // resolve outside the extraction directory. On POSIX the
                    // tokenize-on-'/' step already strips any leading separators,
                    // so `normalizeBufT` cannot produce an absolute output.
                    if (comptime Environment.isWindows) {
                        if (std.fs.path.isAbsoluteWindowsWTF16(path)) continue :loop;
                    }

                    if (options.npm and Environment.isWindows) {
                        // When writing files on Windows, translate the characters to their
                        // 0xf000 higher-encoded versions.
                        // https://github.com/isaacs/node-tar/blob/0510c9ea6d000c40446d56674a7efeec8e72f052/lib/winchars.js
                        var remain = path;
                        if (strings.startsWithWindowsDriveLetterT(bun.OSPathChar, remain)) {
                            // don't encode `:` from the drive letter
                            // https://github.com/npm/cli/blob/93883bb6459208a916584cad8c6c72a315cf32af/node_modules/tar/lib/unpack.js#L327
                            remain = remain[2..];
                        }

                        for (remain) |*char| {
                            switch (char.*) {
                                '|', '<', '>', '?', ':' => char.* += 0xf000,
                                else => {},
                            }
                        }
                    }

                    const path_slice: bun.OSPathSlice = path.ptr[0..path.len];

                    if (options.log) {
                        Output.prettyln(" {f}", .{bun.fmt.fmtOSPath(path_slice, .{})});
                    }

                    count += 1;

                    switch (kind) {
                        .directory => {
                            var mode = @as(i32, @intCast(entry.perm()));

                            // if dirs are readable, then they should be listable
                            // https://github.com/npm/node-tar/blob/main/lib/mode-fix.js
                            if ((mode & 0o400) != 0)
                                mode |= 0o100;
                            if ((mode & 0o40) != 0)
                                mode |= 0o10;
                            if ((mode & 0o4) != 0)
                                mode |= 0o1;

                            if (comptime Environment.isWindows) {
                                try bun.MakePath.makePath(u16, dir, path);
                            } else {
                                var basename_buf: bun.PathBuffer = undefined;
                                const parent = openParentDirNoFollow(.fromNative(dir_fd), path_slice, &basename_buf, true) catch |err| switch (err) {
                                    error.SymlinkInPath, error.InvalidPath => {
                                        count -= 1;
                                        continue :loop;
                                    },
                                    else => return err,
                                };
                                defer parent.deinit();
                                bun.sys.mkdiratZ(parent.dir_fd, parent.basename, @intCast(mode)).unwrap() catch |err| {
                                    // It's possible for some tarballs to return a directory twice, with and
                                    // without `./` in the beginning. So if it already exists, continue to the
                                    // next entry.
                                    if (err == error.PathAlreadyExists or err == error.NotDir) continue;
                                    return err;
                                };
                            }
                        },
                        .sym_link => {
                            const link_target = entry.symlink();
                            if (Environment.isPosix) {
                                // Validate that the symlink target doesn't escape the extraction directory.
                                // This prevents path traversal attacks where a malicious tarball creates a symlink
                                // pointing outside (e.g., to /tmp), then writes files through that symlink.
                                if (!isSymlinkTargetSafe(path_slice, link_target, &symlink_join_buf)) {
                                    // Skip symlinks that would escape the extraction directory
                                    if (options.log) {
                                        Output.warn("Skipping symlink with unsafe target: {f} -> {s}\n", .{
                                            bun.fmt.fmtOSPath(path_slice, .{}),
                                            link_target,
                                        });
                                    }
                                    count -= 1;
                                    continue;
                                }
                                var basename_buf: bun.PathBuffer = undefined;
                                const parent = openParentDirNoFollow(.fromNative(dir_fd), path_slice, &basename_buf, true) catch |err| switch (err) {
                                    error.SymlinkInPath, error.InvalidPath => {
                                        if (options.log) {
                                            Output.warn("Skipping symlink traversing symlinked parent: {f} -> {s}\n", .{
                                                bun.fmt.fmtOSPath(path_slice, .{}),
                                                link_target,
                                            });
                                        }
                                        count -= 1;
                                        continue :loop;
                                    },
                                    else => return err,
                                };
                                defer parent.deinit();
                                try bun.sys.symlinkat(link_target, parent.dir_fd, parent.basename).unwrap();
                            }
                        },
                        .file => {
                            // first https://github.com/npm/cli/blob/feb54f7e9a39bd52519221bae4fafc8bc70f235e/node_modules/pacote/lib/fetcher.js#L65-L66
                            // this.fmode = opts.fmode || 0o666
                            //
                            // then https://github.com/npm/cli/blob/feb54f7e9a39bd52519221bae4fafc8bc70f235e/node_modules/pacote/lib/fetcher.js#L402-L411
                            //
                            // we simplify and turn it into `entry.mode || 0o666` because we aren't accepting a umask or fmask option.
                            const mode: bun.Mode = if (comptime Environment.isWindows) 0 else @intCast(entry.perm() | 0o666);

                            const flags = bun.O.WRONLY | bun.O.CREAT | bun.O.TRUNC;
                            const file_handle_native: bun.FD = if (comptime Environment.isWindows)
                                switch (bun.sys.openatWindows(.fromNative(dir_fd), path, flags, 0)) {
                                    .result => |fd| fd,
                                    .err => |e| switch (e.errno) {
                                        @backingInt(bun.sys.E.PERM),
                                        @backingInt(bun.sys.E.NOENT),
                                        => brk: {
                                            bun.MakePath.makePath(u16, dir, bun.Dirname.dirname(u16, path_slice) orelse return bun.errnoToZigErr(e.errno)) catch {};
                                            break :brk try bun.sys.openatWindows(.fromNative(dir_fd), path, flags, 0).unwrap();
                                        },
                                        else => return bun.errnoToZigErr(e.errno),
                                    },
                                }
                            else posix_open: {
                                var basename_buf: bun.PathBuffer = undefined;
                                const parent = openParentDirNoFollow(.fromNative(dir_fd), path_slice, &basename_buf, true) catch |err| switch (err) {
                                    error.SymlinkInPath, error.InvalidPath => {
                                        if (options.log) {
                                            Output.warn("Skipping file traversing symlinked parent: {f}\n", .{
                                                bun.fmt.fmtOSPath(path_slice, .{}),
                                            });
                                        }
                                        count -= 1;
                                        continue :loop;
                                    },
                                    else => return err,
                                };
                                defer parent.deinit();
                                const posix_flags = flags | bun.O.NOFOLLOW | bun.O.CLOEXEC;
                                break :posix_open switch (bun.sys.openat(parent.dir_fd, parent.basename, posix_flags, mode)) {
                                    .result => |fd| fd,
                                    .err => |e| switch (e.getErrno()) {
                                        .LOOP, .MLINK => retry_open: {
                                            // Overwriting a pre-existing symlink: unlink the symlink itself
                                            // and reopen with O_NOFOLLOW so we never follow it.
                                            _ = bun.sys.unlinkat(parent.dir_fd, parent.basename);
                                            break :retry_open try bun.sys.openat(parent.dir_fd, parent.basename, posix_flags, mode).unwrap();
                                        },
                                        else => return bun.errnoToZigErr(e.errno),
                                    },
                                };
                            };

                            const file_handle = brk: {
                                errdefer _ = file_handle_native.close();
                                break :brk try file_handle_native.makeLibUVOwned();
                            };

                            var plucked_file = false;
                            defer if (options.close_handles and !plucked_file) {
                                // On windows, AV hangs these closes really badly.
                                // 'bun i @mui/icons-material' takes like 20 seconds to extract
                                // mostly spend on waiting for things to close closing
                                //
                                // Using Async.Closer defers closing the file to a different thread,
                                // which can make the NtSetInformationFile call fail.
                                //
                                // Using async closing doesnt actually improve end user performance
                                // probably because our process is still waiting on AV to do it's thing.
                                //
                                // But this approach does not actually solve the problem, it just
                                // defers the close to a different thread. And since we are already
                                // on a worker thread, that doesn't help us.
                                file_handle.close();
                            };

                            const size: usize = @intCast(@max(entry.size(), 0));

                            if (size > 0) {
                                if (ctx) |ctx_| {
                                    const hash: u64 = if (ctx_.pluckers.len > 0)
                                        bun.hash(std.mem.sliceAsBytes(path_slice))
                                    else
                                        @as(u64, 0);

                                    if (comptime ContextType != void and @hasDecl(std.meta.Child(ContextType), "appendMutable")) {
                                        const result = ctx.?.all_files.getOrPutAdapted(hash, Context.U64Context{}) catch unreachable;
                                        if (!result.found_existing) {
                                            result.value_ptr.* = (try appender.appendMutable(@TypeOf(path_slice), path_slice)).ptr;
                                        }
                                    }

                                    const max_plucked_size: usize = 64 * 1024 * 1024;
                                    for (ctx_.pluckers) |*plucker_| {
                                        if (plucker_.filename_hash == hash) {
                                            if (size > max_plucked_size) return error.Fail;
                                            try plucker_.contents.inflate(size);
                                            const read = archive.readData(plucker_.contents.list.items);
                                            if (read < 0) return error.Fail;
                                            const read_len: usize = @intCast(read);
                                            plucker_.contents.list.items.len = @min(read_len, plucker_.contents.list.items.len);
                                            plucker_.found = read_len > 0;
                                            plucker_.fd = file_handle;
                                            plucked_file = true;
                                            continue :loop;
                                        }
                                    }
                                }
                                // archive_read_data_into_fd reads in chunks of 1 MB
                                // #define    MAX_WRITE    (1024 * 1024)
                                if (comptime Environment.isLinux) {
                                    if (size > 1_000_000) {
                                        bun.sys.preallocate_file(
                                            file_handle.cast(),
                                            0,
                                            @intCast(size),
                                        ) catch {};
                                    }
                                }

                                var retries_remaining: u8 = 5;

                                possibly_retry: while (retries_remaining != 0) : (retries_remaining -= 1) {
                                    switch (archive.readDataIntoFd(file_handle, &use_pwrite, &use_lseek)) {
                                        .eof => break :loop,
                                        .ok => break :possibly_retry,
                                        .retry => {
                                            if (options.log) {
                                                Output.err("libarchive error", "extracting {f}, retry {d} / {d}", .{
                                                    bun.fmt.fmtOSPath(path_slice, .{}),
                                                    retries_remaining,
                                                    5,
                                                });
                                            }
                                        },
                                        else => {
                                            if (options.log) {
                                                const archive_error = bun.sliceTo(lib.Archive.errorString(@ptrCast(archive)), 0);
                                                Output.err("libarchive error", "extracting {f}: {s}", .{
                                                    bun.fmt.fmtOSPath(path_slice, .{}),
                                                    archive_error,
                                                });
                                            }
                                            return error.Fail;
                                        },
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                },
            }
        }

        return count;
    }

    pub fn extractToDisk(
        file_buffer: []const u8,
        root: []const u8,
        ctx: ?*Archiver.Context,
        comptime FilePathAppender: type,
        appender: FilePathAppender,
        comptime options: ExtractOptions,
    ) !u32 {
        const io = std.Io.Threaded.global_single_threaded.io();
        var dir: std.Io.Dir = brk: {
            const cwd = std.Io.Dir.cwd();
            cwd.createDirPath(io, root) catch {};

            if (std.fs.path.isAbsolute(root)) {
                break :brk try std.Io.Dir.openDirAbsolute(io, root, .{});
            } else {
                break :brk try cwd.openDir(io, root, .{});
            }
        };

        defer if (comptime options.close_handles) dir.close(io);
        return try extractToDir(file_buffer, dir, ctx, FilePathAppender, appender, options);
    }
};

const string = []const u8;

const std = @import("std");

const resolve_path = @import("../paths/resolve_path.zig");

const bun = @import("bun");
const Environment = bun.Environment;
const FileDescriptorType = bun.FD;
const MutableString = bun.MutableString;
const Output = bun.Output;
const c = bun.c;
const default_allocator = bun.default_allocator;
const strings = bun.strings;
