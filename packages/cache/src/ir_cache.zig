const std = @import("std");
const Io = std.Io;

/// Intermediate Representation for caching
pub const IR = struct {
    module_name: []const u8,
    source_hash: u64,
    timestamp: i64,
    ast_data: []const u8, // Serialized AST
    type_info: []const u8, // Serialized type information
    allocator: std.mem.Allocator,

    pub fn deinit(self: *IR) void {
        self.allocator.free(self.module_name);
        self.allocator.free(self.ast_data);
        self.allocator.free(self.type_info);
    }
};

/// IR Cache manager for fast incremental compilation
pub const IRCache = struct {
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    cache: std.StringHashMap(*IR),
    io: ?Io = null,

    pub fn init(allocator: std.mem.Allocator, cache_dir: []const u8, io: ?Io) !IRCache {
        // Ensure cache directory exists
        const io_val = io orelse return error.IoNotAvailable;
        Io.Dir.cwd().createDirPath(io_val, cache_dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };

        return .{
            .allocator = allocator,
            .cache_dir = try allocator.dupe(u8, cache_dir),
            .cache = std.StringHashMap(*IR).init(allocator),
            .io = io,
        };
    }

    pub fn deinit(self: *IRCache) void {
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.cache.deinit();
        self.allocator.free(self.cache_dir);
    }

    /// Check if a cached IR is valid for the given source file
    pub fn isCacheValid(self: *IRCache, file_path: []const u8, source: []const u8) !bool {
        const cache_key = try self.getCacheKey(file_path);
        defer self.allocator.free(cache_key);

        // Try to load from disk cache
        const ir = self.loadFromDisk(cache_key) catch return false;
        defer {
            ir.deinit();
            self.allocator.destroy(ir);
        }

        // Check source hash - this is sufficient for cache validation
        // (if source hash matches, file hasn't changed)
        const current_hash = hashSource(source);
        if (ir.source_hash != current_hash) {
            return false;
        }

        return true;
    }

    /// Get cached IR for a file
    pub fn get(self: *IRCache, file_path: []const u8) !?*IR {
        const cache_key = try self.getCacheKey(file_path);
        defer self.allocator.free(cache_key);

        // Check memory cache first
        if (self.cache.get(cache_key)) |ir| {
            return ir;
        }

        // Try to load from disk
        const ir = self.loadFromDisk(cache_key) catch return null;
        errdefer {
            ir.deinit();
            self.allocator.destroy(ir);
        }

        // Store in memory cache
        const key_copy = try self.allocator.dupe(u8, cache_key);
        errdefer self.allocator.free(key_copy);
        try self.cache.put(key_copy, ir);

        return ir;
    }

    /// Store IR in cache
    pub fn put(
        self: *IRCache,
        file_path: []const u8,
        source: []const u8,
        ast_data: []const u8,
        type_info: []const u8,
    ) !void {
        const cache_key = try self.getCacheKey(file_path);
        defer self.allocator.free(cache_key);

        const ir = try self.allocator.create(IR);
        errdefer self.allocator.destroy(ir);

        const module_name = try self.allocator.dupe(u8, cache_key);
        errdefer self.allocator.free(module_name);

        const ast_data_copy = try self.allocator.dupe(u8, ast_data);
        errdefer self.allocator.free(ast_data_copy);

        const type_info_copy = try self.allocator.dupe(u8, type_info);
        errdefer self.allocator.free(type_info_copy);

        // Get current timestamp for cache - using 0 as a simple approach
        // (cache invalidation relies more on source_hash than timestamp)
        const current_timestamp: i64 = 0;

        ir.* = .{
            .module_name = module_name,
            .source_hash = hashSource(source),
            .timestamp = current_timestamp,
            .ast_data = ast_data_copy,
            .type_info = type_info_copy,
            .allocator = self.allocator,
        };

        // Write to disk BEFORE inserting into the in-memory map so disk I/O errors
        // cleanly trigger the errdefers above without leaving dangling pointers in self.cache.
        try self.saveToDisk(cache_key, ir);

        // Store in memory cache (free any displaced key and IR to prevent overwrite leaks)
        const key_copy = try self.allocator.dupe(u8, cache_key);
        errdefer self.allocator.free(key_copy);
        if (try self.cache.fetchPut(key_copy, ir)) |old| {
            self.allocator.free(old.key);
            old.value.deinit();
            self.allocator.destroy(old.value);
        }
    }

    fn getCacheKey(self: *IRCache, file_path: []const u8) ![]const u8 {
        // Include path hash alongside basename so `src/a/utils.home` and `src/b/utils.home` never collide.
        const basename = std.fs.path.basename(file_path);
        const stem = if (std.mem.endsWith(u8, basename, ".home"))
            basename[0 .. basename.len - 5]
        else if (std.mem.endsWith(u8, basename, ".hm"))
            basename[0 .. basename.len - 3]
        else
            basename;
        const path_hash = std.hash.Wyhash.hash(0, file_path);
        return std.fmt.allocPrint(self.allocator, "{s}-{x:0>16}", .{ stem, path_hash });
    }

    fn getCachePath(self: *IRCache, cache_key: []const u8) ![]const u8 {
        return std.fmt.allocPrint(
            self.allocator,
            "{s}/{s}.irc", // .irc = Home Cache
            .{ self.cache_dir, cache_key },
        );
    }

    const irc_magic = [4]u8{ 'H', 'I', 'R', '2' };
    const max_irc_section_bytes: usize = 64 * 1024 * 1024;

    fn saveToDisk(self: *IRCache, cache_key: []const u8, ir: *IR) !void {
        const io_val = self.io orelse return error.IoNotAvailable;
        const cache_path = try self.getCachePath(cache_key);
        defer self.allocator.free(cache_path);
        const tmp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{cache_path});
        defer self.allocator.free(tmp_path);

        {
            const file = try Io.Dir.cwd().createFile(io_val, tmp_path, .{});
            defer file.close(io_val);

            // [magic: 4][reserved: 4][source_hash: u64][timestamp: i64][ast_len: u64][type_len: u64][checksum: u64][ast_data][type_data]
            var h = std.hash.Wyhash.init(ir.source_hash);
            h.update(ir.ast_data);
            h.update(ir.type_info);
            const checksum = h.final();

            var header: [48]u8 = @splat(0);
            @memcpy(header[0..4], &irc_magic);
            std.mem.writeInt(u64, header[8..16], ir.source_hash, .little);
            std.mem.writeInt(i64, header[16..24], ir.timestamp, .little);
            std.mem.writeInt(u64, header[24..32], ir.ast_data.len, .little);
            std.mem.writeInt(u64, header[32..40], ir.type_info.len, .little);
            std.mem.writeInt(u64, header[40..48], checksum, .little);
            try file.writeStreamingAll(io_val, &header);
            try file.writeStreamingAll(io_val, ir.ast_data);
            try file.writeStreamingAll(io_val, ir.type_info);
        }
        Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), cache_path, io_val) catch |err| {
            Io.Dir.cwd().deleteFile(io_val, tmp_path) catch {};
            return err;
        };
    }

    fn loadFromDisk(self: *IRCache, cache_key: []const u8) !*IR {
        const io_val = self.io orelse return error.IoNotAvailable;
        const cache_path = try self.getCachePath(cache_key);
        defer self.allocator.free(cache_path);

        const file = try Io.Dir.cwd().openFile(io_val, cache_path, .{});
        defer file.close(io_val);

        var metadata: [48]u8 = undefined;
        const metadata_read = try file.readPositionalAll(io_val, &metadata, 0);
        if (metadata_read < metadata.len) return error.UnexpectedEndOfFile;
        if (!std.mem.eql(u8, metadata[0..4], &irc_magic)) return error.InvalidCacheMagic;

        const source_hash = std.mem.readInt(u64, metadata[8..16], .little);
        const timestamp = std.mem.readInt(i64, metadata[16..24], .little);
        const ast_len_u64 = std.mem.readInt(u64, metadata[24..32], .little);
        const type_len_u64 = std.mem.readInt(u64, metadata[32..40], .little);
        const expected_checksum = std.mem.readInt(u64, metadata[40..48], .little);

        if (ast_len_u64 > max_irc_section_bytes or type_len_u64 > max_irc_section_bytes) {
            return error.CorruptCacheFile;
        }
        const ast_len: usize = @intCast(ast_len_u64);
        const type_len: usize = @intCast(type_len_u64);

        const ast_data = try self.allocator.alloc(u8, ast_len);
        errdefer self.allocator.free(ast_data);
        const ast_read = try file.readPositionalAll(io_val, ast_data, metadata.len);
        if (ast_read < ast_data.len) return error.UnexpectedEndOfFile;

        const type_info = try self.allocator.alloc(u8, type_len);
        errdefer self.allocator.free(type_info);
        const type_read = try file.readPositionalAll(io_val, type_info, metadata.len + ast_len);
        if (type_read < type_info.len) return error.UnexpectedEndOfFile;

        var h = std.hash.Wyhash.init(source_hash);
        h.update(ast_data);
        h.update(type_info);
        if (h.final() != expected_checksum) return error.CorruptCacheFile;

        const ir = try self.allocator.create(IR);
        errdefer self.allocator.destroy(ir);

        const module_name = try self.allocator.dupe(u8, cache_key);
        errdefer self.allocator.free(module_name);

        ir.* = .{
            .module_name = module_name,
            .source_hash = source_hash,
            .timestamp = timestamp,
            .ast_data = ast_data,
            .type_info = type_info,
            .allocator = self.allocator,
        };

        return ir;
    }

    /// Clear all cached data
    pub fn clear(self: *IRCache) !void {
        const io_val = self.io orelse return error.IoNotAvailable;
        var dir = try Io.Dir.cwd().openDir(io_val, self.cache_dir, .{ .iterate = true });
        defer dir.close(io_val);

        var it = dir.iterate();
        while (try it.next(io_val)) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".irc")) {
                try dir.deleteFile(io_val, entry.name);
            }
        }

        // Clear memory cache
        var cache_it = self.cache.iterator();
        while (cache_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.cache.clearRetainingCapacity();
    }
};

/// Hash source code for cache validation
fn hashSource(source: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(source);
    return hasher.final();
}

/// Compiled Output Cache for storing generated machine code
pub const CompiledCache = struct {
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    dependency_graph: std.StringHashMap([]const []const u8),
    modified_times: std.StringHashMap(i128),
    io: ?Io = null,

    pub fn init(allocator: std.mem.Allocator, cache_dir: []const u8, io: ?Io) !CompiledCache {
        // Ensure cache directory exists
        const io_val = io orelse return error.IoNotAvailable;
        Io.Dir.cwd().createDirPath(io_val, cache_dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };

        return .{
            .allocator = allocator,
            .cache_dir = try allocator.dupe(u8, cache_dir),
            .dependency_graph = std.StringHashMap([]const []const u8).init(allocator),
            .modified_times = std.StringHashMap(i128).init(allocator),
            .io = io,
        };
    }

    pub fn deinit(self: *CompiledCache) void {
        var dep_it = self.dependency_graph.iterator();
        while (dep_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.*) |dep| {
                self.allocator.free(dep);
            }
            self.allocator.free(entry.value_ptr.*);
        }
        self.dependency_graph.deinit();

        var time_it = self.modified_times.iterator();
        while (time_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.modified_times.deinit();

        self.allocator.free(self.cache_dir);
    }

    /// Check if a file needs recompilation
    pub fn needsRecompile(self: *CompiledCache, file_path: []const u8) !bool {
        const io_val = self.io orelse return error.IoNotAvailable;
        const obj_path = try self.getObjectPath(file_path);
        defer self.allocator.free(obj_path);

        // Check if object file exists
        const obj_stat = Io.Dir.cwd().statFile(io_val, obj_path, .{}) catch return true;

        // Check if source file is newer than object file
        const source_stat = Io.Dir.cwd().statFile(io_val, file_path, .{}) catch return true;

        // Use mtime for comparison (simple approach)
        const obj_mtime = obj_stat.mtime.nanoseconds;
        const src_mtime = source_stat.mtime.nanoseconds;

        // If source is newer than object, needs recompile
        if (src_mtime > obj_mtime) {
            return true;
        }

        // Traverse dependency_graph transitively (with cycle protection) so any
        // indirect dependency modification or deletion invalidates the cache.
        var visited = std.StringHashMap(void).init(self.allocator);
        defer visited.deinit();
        var queue: std.ArrayList([]const u8) = .empty;
        defer queue.deinit(self.allocator);

        try visited.put(file_path, {});
        try queue.append(self.allocator, file_path);

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const current = queue.items[head];
            if (self.dependency_graph.get(current)) |deps| {
                for (deps) |dep| {
                    if (visited.contains(dep)) continue;
                    try visited.put(dep, {});
                    const dep_stat = Io.Dir.cwd().statFile(io_val, dep, .{}) catch return true;
                    if (dep_stat.mtime.nanoseconds > obj_mtime) {
                        return true;
                    }
                    try queue.append(self.allocator, dep);
                }
            }
        }

        return false;
    }

    /// Store a complete compiled artifact and the source hash that produced it atomically.
    pub fn storeObject(self: *CompiledCache, file_path: []const u8, source: []const u8, object_data: []const u8) !void {
        if (object_data.len == 0) return error.EmptyObjectArtifact;
        const io_val = self.io orelse return error.IoNotAvailable;
        const obj_path = try self.getObjectPath(file_path);
        defer self.allocator.free(obj_path);
        const obj_tmp = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{obj_path});
        defer self.allocator.free(obj_tmp);
        const hash_path = try self.getSourceHashPath(file_path);
        defer self.allocator.free(hash_path);
        const hash_tmp = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{hash_path});
        defer self.allocator.free(hash_tmp);

        try Io.Dir.cwd().writeFile(io_val, .{
            .sub_path = obj_tmp,
            .data = object_data,
        });
        errdefer Io.Dir.cwd().deleteFile(io_val, obj_tmp) catch {};
        try Io.Dir.cwd().rename(obj_tmp, Io.Dir.cwd(), obj_path, io_val);
        errdefer Io.Dir.cwd().deleteFile(io_val, obj_path) catch {};

        var encoded_hash: [8]u8 = undefined;
        std.mem.writeInt(u64, &encoded_hash, hashSource(source), .little);
        try Io.Dir.cwd().writeFile(io_val, .{
            .sub_path = hash_tmp,
            .data = &encoded_hash,
        });
        errdefer Io.Dir.cwd().deleteFile(io_val, hash_tmp) catch {};
        try Io.Dir.cwd().rename(hash_tmp, Io.Dir.cwd(), hash_path, io_val);
    }

    /// Load cached object file
    pub fn loadObject(self: *CompiledCache, file_path: []const u8) ![]const u8 {
        const io_val = self.io orelse return error.IoNotAvailable;
        const obj_path = try self.getObjectPath(file_path);
        defer self.allocator.free(obj_path);

        const artifact = try Io.Dir.cwd().readFileAlloc(io_val, obj_path, self.allocator, Io.Limit.unlimited);
        if (artifact.len == 0) {
            self.allocator.free(artifact);
            return error.EmptyObjectArtifact;
        }
        return artifact;
    }

    /// Register file dependencies for incremental tracking
    pub fn registerDependencies(self: *CompiledCache, file_path: []const u8, deps: []const []const u8) !void {
        const key = try self.allocator.dupe(u8, file_path);
        errdefer self.allocator.free(key);

        var deps_copy = try self.allocator.alloc([]const u8, deps.len);
        var initialized: usize = 0;
        errdefer {
            for (deps_copy[0..initialized]) |d| self.allocator.free(d);
            self.allocator.free(deps_copy);
        }

        for (deps, 0..) |dep, i| {
            deps_copy[i] = try self.allocator.dupe(u8, dep);
            initialized = i + 1;
        }

        // Reserve map capacity BEFORE removing old entry so OOM cannot lose state.
        try self.dependency_graph.ensureUnusedCapacity(1);
        if (self.dependency_graph.fetchRemove(file_path)) |old| {
            self.allocator.free(old.key);
            for (old.value) |dep| {
                self.allocator.free(dep);
            }
            self.allocator.free(old.value);
        }

        self.dependency_graph.putAssumeCapacity(key, deps_copy);
    }

    fn getObjectPath(self: *CompiledCache, file_path: []const u8) ![]const u8 {
        const basename = std.fs.path.basename(file_path);
        const hash = hashSource(file_path);
        return std.fmt.allocPrint(
            self.allocator,
            "{s}/{s}_{x}.o",
            .{ self.cache_dir, basename, hash },
        );
    }

    fn getSourceHashPath(self: *CompiledCache, file_path: []const u8) ![]const u8 {
        const basename = std.fs.path.basename(file_path);
        const hash = hashSource(file_path);
        return std.fmt.allocPrint(self.allocator, "{s}/{s}_{x}.source-hash", .{ self.cache_dir, basename, hash });
    }

    pub fn matchesSource(self: *CompiledCache, file_path: []const u8, source: []const u8) !bool {
        const io_val = self.io orelse return error.IoNotAvailable;
        const hash_path = try self.getSourceHashPath(file_path);
        defer self.allocator.free(hash_path);

        var encoded_hash: [8]u8 = undefined;
        const file = Io.Dir.cwd().openFile(io_val, hash_path, .{}) catch return false;
        defer file.close(io_val);
        const bytes_read = try file.readPositionalAll(io_val, &encoded_hash, 0);
        if (bytes_read != encoded_hash.len) return false;
        return std.mem.readInt(u64, &encoded_hash, .little) == hashSource(source);
    }

    /// Get list of files that need recompilation
    pub fn getFilesToRecompile(self: *CompiledCache, files: []const []const u8) ![]const []const u8 {
        var to_recompile: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (to_recompile.items) |f| self.allocator.free(f);
            to_recompile.deinit(self.allocator);
        }

        for (files) |file| {
            if (try self.needsRecompile(file)) {
                const duped = try self.allocator.dupe(u8, file);
                errdefer self.allocator.free(duped);
                try to_recompile.append(self.allocator, duped);
            }
        }

        return try to_recompile.toOwnedSlice(self.allocator);
    }
};

/// File watcher for hot reloading (uses polling for cross-platform support)
pub const FileWatcher = struct {
    allocator: std.mem.Allocator,
    watch_paths: std.StringHashMap(i96),
    callback: ?*const fn (path: []const u8) void,
    poll_interval_ms: u64,
    running: bool,
    io: ?Io = null,

    pub fn init(allocator: std.mem.Allocator, poll_interval_ms: u64, io: ?Io) FileWatcher {
        return .{
            .allocator = allocator,
            .watch_paths = std.StringHashMap(i96).init(allocator),
            .callback = null,
            .poll_interval_ms = poll_interval_ms,
            .running = false,
            .io = io,
        };
    }

    pub fn deinit(self: *FileWatcher) void {
        self.running = false;
        var it = self.watch_paths.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.watch_paths.deinit();
    }

    /// Add a file to watch
    pub fn watch(self: *FileWatcher, path: []const u8) !void {
        const mtime = try self.getModTime(path);
        if (self.watch_paths.getPtr(path)) |existing| {
            existing.* = mtime;
            return;
        }
        const key = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key);
        try self.watch_paths.put(key, mtime);
    }

    /// Remove a file from watch
    pub fn unwatch(self: *FileWatcher, path: []const u8) void {
        if (self.watch_paths.fetchRemove(path)) |old| {
            self.allocator.free(old.key);
        }
    }

    /// Set callback for file changes
    pub fn setCallback(self: *FileWatcher, callback: *const fn (path: []const u8) void) void {
        self.callback = callback;
    }

    /// Check for changes once (non-blocking)
    pub fn checkOnce(self: *FileWatcher) ![]const []const u8 {
        var changed: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (changed.items) |p| self.allocator.free(p);
            changed.deinit(self.allocator);
        }

        var it = self.watch_paths.iterator();
        while (it.next()) |entry| {
            const current_mtime = self.getModTime(entry.key_ptr.*) catch continue;
            if (current_mtime != entry.value_ptr.*) {
                entry.value_ptr.* = current_mtime;
                const duped = try self.allocator.dupe(u8, entry.key_ptr.*);
                errdefer self.allocator.free(duped);
                try changed.append(self.allocator, duped);

                if (self.callback) |cb| {
                    cb(entry.key_ptr.*);
                }
            }
        }

        return try changed.toOwnedSlice(self.allocator);
    }

    fn getModTime(self: *FileWatcher, path: []const u8) !i96 {
        const io_val = self.io orelse return error.IoNotAvailable;
        const stat = try Io.Dir.cwd().statFile(io_val, path, .{});
        return stat.mtime.nanoseconds;
    }
};

/// Incremental Compilation Manager - coordinates all caching and recompilation
pub const IncrementalCompiler = struct {
    allocator: std.mem.Allocator,
    compiled_cache: CompiledCache,
    file_watcher: ?FileWatcher,
    verbose: bool,
    io: ?Io = null,

    pub fn init(allocator: std.mem.Allocator, cache_dir: []const u8, enable_watch: bool, io: ?Io) !IncrementalCompiler {
        return .{
            .allocator = allocator,
            .compiled_cache = try CompiledCache.init(allocator, cache_dir, io),
            .file_watcher = if (enable_watch) FileWatcher.init(allocator, 100, io) else null,
            .verbose = false,
            .io = io,
        };
    }

    pub fn deinit(self: *IncrementalCompiler) void {
        self.compiled_cache.deinit();
        if (self.file_watcher) |*w| w.deinit();
    }

    /// Check if a file can use cached compilation
    pub fn canUseCached(self: *IncrementalCompiler, file_path: []const u8, source: []const u8) !bool {
        if (!try self.compiled_cache.matchesSource(file_path, source)) {
            return false;
        }

        // Then check if object file needs recompile
        if (try self.compiled_cache.needsRecompile(file_path)) {
            return false;
        }

        return true;
    }

    /// Get cached object or null if not available
    pub fn getCachedObject(self: *IncrementalCompiler, file_path: []const u8) !?[]const u8 {
        if (try self.compiled_cache.needsRecompile(file_path)) {
            return null;
        }
        return self.compiled_cache.loadObject(file_path) catch null;
    }

    /// Store compilation results
    pub fn storeCompilation(
        self: *IncrementalCompiler,
        file_path: []const u8,
        source: []const u8,
        object_data: []const u8,
        dependencies: []const []const u8,
    ) !void {
        try self.compiled_cache.storeObject(file_path, source, object_data);
        try self.compiled_cache.registerDependencies(file_path, dependencies);
    }

    /// Enable file watching for hot reload
    pub fn enableWatch(self: *IncrementalCompiler, file_path: []const u8) !void {
        if (self.file_watcher) |*w| {
            try w.watch(file_path);
        }
    }

    /// Check for changed files (for hot reload)
    pub fn getChangedFiles(self: *IncrementalCompiler) ![]const []const u8 {
        if (self.file_watcher) |*w| {
            return try w.checkOnce();
        }
        return &[_][]const u8{};
    }

    /// Clear all caches
    pub fn clearAll(self: *IncrementalCompiler) !void {
        const io_val = self.io orelse return error.IoNotAvailable;
        // Clear compiled artifacts and their source-hash sidecars.
        var dir = Io.Dir.cwd().openDir(io_val, self.compiled_cache.cache_dir, .{ .iterate = true }) catch return;
        defer dir.close(io_val);

        var it = dir.iterate();
        while (try it.next(io_val)) |entry| {
            if (entry.kind == .file and
                (std.mem.endsWith(u8, entry.name, ".o") or std.mem.endsWith(u8, entry.name, ".source-hash")))
            {
                dir.deleteFile(io_val, entry.name) catch {};
            }
        }
    }
};
