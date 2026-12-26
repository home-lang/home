const std = @import("std");
const net = std.Io.net;

fn getTimestamp(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
}

/// Cache driver types
pub const CacheDriverType = enum {
    memory,
    redis,
    filesystem,
    dynamodb,
};

/// Cache entry with value and metadata
pub const CacheEntry = struct {
    value: []const u8,
    expires_at: ?i64, // Unix timestamp, null = never expires
    created_at: i64,
    tags: ?[]const []const u8,
    allocator: std.mem.Allocator,
    io: std.Io,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, value: []const u8, ttl_seconds: ?i64) !*CacheEntry {
        const entry = try allocator.create(CacheEntry);
        const now = getTimestamp(io);

        entry.* = .{
            .value = try allocator.dupe(u8, value),
            .expires_at = if (ttl_seconds) |ttl| now + ttl else null,
            .created_at = now,
            .tags = null,
            .allocator = allocator,
            .io = io,
        };

        return entry;
    }

    pub fn deinit(self: *CacheEntry) void {
        self.allocator.free(self.value);
        if (self.tags) |tags| {
            for (tags) |tag| {
                self.allocator.free(tag);
            }
            self.allocator.free(tags);
        }
        self.allocator.destroy(self);
    }

    pub fn isExpired(self: *const CacheEntry) bool {
        if (self.expires_at) |expires| {
            return getTimestamp(self.io) >= expires;
        }
        return false;
    }

    pub fn remainingTtl(self: *const CacheEntry) ?i64 {
        if (self.expires_at) |expires| {
            const remaining = expires - getTimestamp(self.io);
            return if (remaining > 0) remaining else 0;
        }
        return null;
    }
};

/// Cache configuration
pub const CacheConfig = struct {
    io: std.Io,
    driver_type: CacheDriverType,
    prefix: []const u8,
    default_ttl: ?i64, // Default TTL in seconds
    max_size: ?usize, // Max items for memory cache
    max_memory: ?usize, // Max memory in bytes for memory cache

    // Redis config
    redis_host: ?[]const u8,
    redis_port: u16,
    redis_password: ?[]const u8,
    redis_database: u8,
    redis_tls: bool,

    // Filesystem config
    fs_directory: ?[]const u8,
    fs_prune_interval: u64, // Seconds

    // DynamoDB config
    dynamodb_table: ?[]const u8,
    dynamodb_region: ?[]const u8,
    dynamodb_endpoint: ?[]const u8,

    pub fn memory(io: std.Io) CacheConfig {
        return .{
            .io = io,
            .driver_type = .memory,
            .prefix = "home",
            .default_ttl = 3600, // 1 hour
            .max_size = 10000,
            .max_memory = 10 * 1024 * 1024, // 10MB
            .redis_host = null,
            .redis_port = 6379,
            .redis_password = null,
            .redis_database = 0,
            .redis_tls = false,
            .fs_directory = null,
            .fs_prune_interval = 3600,
            .dynamodb_table = null,
            .dynamodb_region = null,
            .dynamodb_endpoint = null,
        };
    }

    pub fn redis(io: std.Io, host: []const u8, port: u16) CacheConfig {
        var config = memory(io);
        config.driver_type = .redis;
        config.redis_host = host;
        config.redis_port = port;
        return config;
    }

    pub fn filesystem(io: std.Io, directory: []const u8) CacheConfig {
        var config = memory(io);
        config.driver_type = .filesystem;
        config.fs_directory = directory;
        return config;
    }

    pub fn dynamodb(io: std.Io, table: []const u8, region: []const u8) CacheConfig {
        var config = memory(io);
        config.driver_type = .dynamodb;
        config.dynamodb_table = table;
        config.dynamodb_region = region;
        return config;
    }

    pub fn withPrefix(self: CacheConfig, prefix: []const u8) CacheConfig {
        var config = self;
        config.prefix = prefix;
        return config;
    }

    pub fn withTtl(self: CacheConfig, ttl_seconds: i64) CacheConfig {
        var config = self;
        config.default_ttl = ttl_seconds;
        return config;
    }

    pub fn withMaxSize(self: CacheConfig, max_items: usize) CacheConfig {
        var config = self;
        config.max_size = max_items;
        return config;
    }
};

/// Cache driver interface
pub const CacheDriver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        get: *const fn (ptr: *anyopaque, key: []const u8) ?[]const u8,
        set: *const fn (ptr: *anyopaque, key: []const u8, value: []const u8, ttl: ?i64) anyerror!void,
        has: *const fn (ptr: *anyopaque, key: []const u8) bool,
        del: *const fn (ptr: *anyopaque, key: []const u8) bool,
        clear: *const fn (ptr: *anyopaque) void,
        size: *const fn (ptr: *anyopaque) usize,
        keys: *const fn (ptr: *anyopaque, pattern: ?[]const u8) []const []const u8,
        deinit: *const fn (ptr: *anyopaque) void,
    };

    pub fn get(self: *CacheDriver, key: []const u8) ?[]const u8 {
        return self.vtable.get(self.ptr, key);
    }

    pub fn set(self: *CacheDriver, key: []const u8, value: []const u8, ttl: ?i64) !void {
        return self.vtable.set(self.ptr, key, value, ttl);
    }

    pub fn has(self: *CacheDriver, key: []const u8) bool {
        return self.vtable.has(self.ptr, key);
    }

    pub fn del(self: *CacheDriver, key: []const u8) bool {
        return self.vtable.del(self.ptr, key);
    }

    pub fn clear(self: *CacheDriver) void {
        self.vtable.clear(self.ptr);
    }

    pub fn size(self: *CacheDriver) usize {
        return self.vtable.size(self.ptr);
    }

    pub fn keys(self: *CacheDriver, pattern: ?[]const u8) []const []const u8 {
        return self.vtable.keys(self.ptr, pattern);
    }

    pub fn deinit(self: *CacheDriver) void {
        self.vtable.deinit(self.ptr);
    }
};

/// LRU Node for memory cache
const LRUNode = struct {
    key: []const u8,
    entry: *CacheEntry,
    prev: ?*LRUNode,
    next: ?*LRUNode,
};

/// Memory cache driver with LRU eviction
pub const MemoryCacheDriver = struct {
    allocator: std.mem.Allocator,
    config: CacheConfig,
    cache: std.StringHashMap(*LRUNode),
    head: ?*LRUNode, // Most recently used
    tail: ?*LRUNode, // Least recently used
    current_size: usize,
    mutex: std.Io.Mutex,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: CacheConfig) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
            .cache = std.StringHashMap(*LRUNode).init(allocator),
            .head = null,
            .tail = null,
            .current_size = 0,
            .mutex = .init,
        };
        return self;
    }

    pub fn driver(self: *Self) CacheDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .get = get,
                .set = set,
                .has = has,
                .del = del,
                .clear = clear,
                .size = size,
                .keys = keys,
                .deinit = deinit,
            },
        };
    }

    fn moveToFront(self: *Self, node: *LRUNode) void {
        if (self.head == node) return;

        // Remove from current position
        if (node.prev) |prev| {
            prev.next = node.next;
        }
        if (node.next) |next| {
            next.prev = node.prev;
        }
        if (self.tail == node) {
            self.tail = node.prev;
        }

        // Add to front
        node.prev = null;
        node.next = self.head;
        if (self.head) |head| {
            head.prev = node;
        }
        self.head = node;

        if (self.tail == null) {
            self.tail = node;
        }
    }

    fn evictLRU(self: *Self) void {
        if (self.tail) |tail| {
            // Remove from map
            _ = self.cache.remove(tail.key);

            // Update tail
            if (tail.prev) |prev| {
                prev.next = null;
                self.tail = prev;
            } else {
                self.head = null;
                self.tail = null;
            }

            // Free resources
            self.allocator.free(tail.key);
            tail.entry.deinit();
            self.allocator.destroy(tail);
            self.current_size -|= 1;
        }
    }

    fn pruneExpired(self: *Self) void {
        var it = self.cache.iterator();
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(self.allocator);

        while (it.next()) |entry| {
            if (entry.value_ptr.*.entry.isExpired()) {
                to_remove.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }

        for (to_remove.items) |item_key| {
            _ = self.delInternal(item_key);
        }
    }

    fn delInternal(self: *Self, key: []const u8) bool {
        if (self.cache.fetchRemove(key)) |kv| {
            const node = kv.value;

            // Update linked list
            if (node.prev) |prev| {
                prev.next = node.next;
            } else {
                self.head = node.next;
            }
            if (node.next) |next| {
                next.prev = node.prev;
            } else {
                self.tail = node.prev;
            }

            // Free resources
            self.allocator.free(node.key);
            node.entry.deinit();
            self.allocator.destroy(node);
            self.current_size -|= 1;
            return true;
        }
        return false;
    }

    fn get(ptr: *anyopaque, key: []const u8) ?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        if (self.cache.get(key)) |node| {
            if (node.entry.isExpired()) {
                _ = self.delInternal(key);
                return null;
            }
            self.moveToFront(node);
            return node.entry.value;
        }
        return null;
    }

    fn set(ptr: *anyopaque, key: []const u8, value: []const u8, ttl: ?i64) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        const effective_ttl = ttl orelse self.config.default_ttl;

        // Check if key exists — allocate new entry BEFORE freeing old entry to avoid OOM double-free
        if (self.cache.get(key)) |existing| {
            const new_entry = try CacheEntry.init(self.allocator, self.config.io, value, effective_ttl);
            existing.entry.deinit();
            existing.entry = new_entry;
            self.moveToFront(existing);
            return;
        }

        // Evict if necessary (guard max == 0 and empty list to avoid infinite spin deadlock)
        if (self.config.max_size) |max| {
            if (max == 0) return;
            while (self.current_size >= max and self.tail != null) {
                self.evictLRU();
            }
        }

        // Create new entry with errdefer cleanup on partial OOM
        var entry = try CacheEntry.init(self.allocator, self.config.io, value, effective_ttl);
        errdefer entry.deinit();
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const node = try self.allocator.create(LRUNode);
        errdefer self.allocator.destroy(node);
        node.* = .{
            .key = key_copy,
            .entry = entry,
            .prev = null,
            .next = self.head,
        };

        try self.cache.put(node.key, node);

        if (self.head) |head| {
            head.prev = node;
        }
        self.head = node;
        if (self.tail == null) {
            self.tail = node;
        }
        self.current_size += 1;
    }

    fn has(ptr: *anyopaque, key: []const u8) bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        if (self.cache.get(key)) |node| {
            return !node.entry.isExpired();
        }
        return false;
    }

    fn del(ptr: *anyopaque, key: []const u8) bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        return self.delInternal(key);
    }

    fn clear(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        var it = self.cache.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.value_ptr.*.key);
            entry.value_ptr.*.entry.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.cache.clearRetainingCapacity();
        self.head = null;
        self.tail = null;
        self.current_size = 0;
    }

    fn size(ptr: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);
        return self.current_size;
    }

    fn keys(ptr: *anyopaque, pattern: ?[]const u8) []const []const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        var result: std.ArrayList([]const u8) = .empty;
        var it = self.cache.iterator();

        while (it.next()) |entry| {
            if (pattern) |p| {
                // Simple wildcard matching
                if (matchPattern(entry.key_ptr.*, p)) {
                    result.append(self.allocator, entry.key_ptr.*) catch continue;
                }
            } else {
                result.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }

        return result.toOwnedSlice(self.allocator) catch &[_][]const u8{};
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        clear(ptr);
        self.cache.deinit();
        self.allocator.destroy(self);
    }
};

/// Simple pattern matching (supports * wildcard)
fn matchPattern(str: []const u8, pattern: []const u8) bool {
    var si: usize = 0;
    var pi: usize = 0;
    var star_idx: ?usize = null;
    var match_idx: usize = 0;

    while (si < str.len) {
        if (pi < pattern.len and (pattern[pi] == str[si] or pattern[pi] == '?')) {
            si += 1;
            pi += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_idx = pi;
            match_idx = si;
            pi += 1;
        } else if (star_idx != null) {
            pi = star_idx.? + 1;
            match_idx += 1;
            si = match_idx;
        } else {
            return false;
        }
    }

    while (pi < pattern.len and pattern[pi] == '*') {
        pi += 1;
    }

    return pi == pattern.len;
}

/// Filesystem cache driver
pub const FilesystemCacheDriver = struct {
    allocator: std.mem.Allocator,
    config: CacheConfig,
    directory: []const u8,
    mutex: std.Io.Mutex,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: CacheConfig) !*Self {
        const dir = config.fs_directory orelse "./cache";

        // Create cache directory
        std.Io.Dir.cwd().createDirPath(config.io, dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };

        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
            .directory = try allocator.dupe(u8, dir),
            .mutex = .init,
        };
        return self;
    }

    pub fn driver(self: *Self) CacheDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .get = get,
                .set = set,
                .has = has,
                .del = del,
                .clear = clear,
                .size = size,
                .keys = keys,
                .deinit = deinit,
            },
        };
    }

    fn getCachePath(self: *Self, key: []const u8) ![]const u8 {
        // Use cryptographic SHA-256 digest for filename to prevent collision overwrites
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        return try std.fmt.allocPrint(self.allocator, "{s}/{s}.cache", .{ self.directory, hex });
    }

    fn get(ptr: *anyopaque, key: []const u8) ?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        const path = self.getCachePath(key) catch return null;
        defer self.allocator.free(path);

        const file = std.Io.Dir.cwd().openFile(self.config.io, path, .{}) catch return null;
        defer file.close(self.config.io);

        // Read header (key_len:u32, ttl:i64, key:...)
        var header_buf: [12]u8 = undefined;
        const header_read = file.readPositionalAll(self.config.io, &header_buf, 0) catch return null;
        if (header_read != header_buf.len) return null;

        const key_len = std.mem.readInt(u32, header_buf[0..4], .little);
        const expires_at = std.mem.readInt(i64, header_buf[4..12], .little);
        if (key_len > 1024 * 1024) return null;

        // Check expiration
        if (expires_at != 0 and getTimestamp(self.config.io) >= expires_at) {
            std.Io.Dir.cwd().deleteFile(self.config.io, path) catch {};
            return null;
        }

        // Read and verify key
        const stored_key = self.allocator.alloc(u8, key_len) catch return null;
        defer self.allocator.free(stored_key);
        const key_read = file.readPositionalAll(self.config.io, stored_key, 12) catch return null;
        if (key_read != stored_key.len) return null;

        if (!std.mem.eql(u8, stored_key, key)) {
            return null; // Hash collision
        }

        // Read value - get file size and read remaining. The key length was
        // bounded before allocation above; also reject u64→usize truncation.
        const stat = file.stat(self.config.io) catch return null;
        const file_size: usize = std.math.cast(usize, stat.size) orelse return null;
        const value_start: usize = 12 + @as(usize, key_len);
        if (file_size < value_start) return null;
        const value_size = file_size - value_start;
        const value = self.allocator.alloc(u8, value_size) catch return null;
        if (value_size > 0) {
            const value_read = file.readPositionalAll(self.config.io, value, value_start) catch {
                self.allocator.free(value);
                return null;
            };
            if (value_read != value.len) {
                self.allocator.free(value);
                return null;
            }
        }
        return value;
    }

    fn set(ptr: *anyopaque, key: []const u8, value: []const u8, ttl: ?i64) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        const path = try self.getCachePath(key);
        defer self.allocator.free(path);

        const file = try std.Io.Dir.cwd().createFile(self.config.io, path, .{});
        defer file.close(self.config.io);

        const effective_ttl = ttl orelse self.config.default_ttl;
        const expires_at: i64 = if (effective_ttl) |t| getTimestamp(self.config.io) + t else 0;

        // Write header. Reject keys that wouldn't round-trip through u32.
        if (key.len > std.math.maxInt(u32)) return error.KeyTooLarge;
        var header_buf: [12]u8 = undefined;
        std.mem.writeInt(u32, header_buf[0..4], @intCast(key.len), .little);
        std.mem.writeInt(i64, header_buf[4..12], expires_at, .little);
        try file.writeStreamingAll(self.config.io, &header_buf);

        // Write key and value
        try file.writeStreamingAll(self.config.io, key);
        try file.writeStreamingAll(self.config.io, value);
    }

    fn has(ptr: *anyopaque, key: []const u8) bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (get(ptr, key)) |val| {
            self.allocator.free(val);
            return true;
        }
        return false;
    }

    fn del(ptr: *anyopaque, key: []const u8) bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        const path = self.getCachePath(key) catch return false;
        defer self.allocator.free(path);

        std.Io.Dir.cwd().deleteFile(self.config.io, path) catch return false;
        return true;
    }

    fn clear(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        var dir = std.Io.Dir.cwd().openDir(self.config.io, self.directory, .{ .iterate = true }) catch return;
        defer dir.close(self.config.io);

        var it = dir.iterate();
        while (it.next(self.config.io) catch null) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".cache")) {
                dir.deleteFile(self.config.io, entry.name) catch {};
            }
        }
    }

    fn size(ptr: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        var count: usize = 0;
        var dir = std.Io.Dir.cwd().openDir(self.config.io, self.directory, .{ .iterate = true }) catch return 0;
        defer dir.close(self.config.io);

        var it = dir.iterate();
        while (it.next(self.config.io) catch null) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".cache")) {
                count += 1;
            }
        }
        return count;
    }

    fn keys(ptr: *anyopaque, pattern: ?[]const u8) []const []const u8 {
        _ = ptr;
        _ = pattern;
        // Filesystem cache doesn't support key enumeration efficiently
        return &[_][]const u8{};
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.allocator.free(self.directory);
        self.allocator.destroy(self);
    }
};

/// Redis cache driver - real implementation using Redis protocol
pub const RedisCacheDriver = struct {
    allocator: std.mem.Allocator,
    config: CacheConfig,
    redis: Redis,
    mutex: std.Io.Mutex,

    const Self = @This();

    // Redis client (inline implementation for self-contained package)
    const Redis = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        stream: ?net.Stream = null,
        host: []const u8,
        port: u16,
        password: ?[]const u8,
        database: u8,
        read_buffer: [8192]u8 = undefined,
        read_pos: usize = 0,
        read_len: usize = 0,
        tls: bool = false,

        const ResponseReadError = std.mem.Allocator.Error || error{ ConnectionClosed, ResponseTooLarge, NestingTooDeep };
        const max_line_bytes: usize = 1024 * 1024;
        const max_array_len: usize = 100_000;
        const max_resp_depth: usize = 32;

        pub fn init(allocator: std.mem.Allocator, io: std.Io, host: []const u8, port: u16, password: ?[]const u8, database: u8) Redis {
            return .{
                .allocator = allocator,
                .io = io,
                .host = host,
                .port = port,
                .password = password,
                .database = database,
                .tls = false,
            };
        }

        pub fn connect(self: *Redis) anyerror!void {
            if (self.stream != null) return;
            if (self.tls) return error.TlsNotSupported;

            self.stream = self.connectToHost() catch return error.ConnectionFailed;
            errdefer self.disconnect();

            // Authenticate if needed
            if (self.password) |pw| {
                const result = try self.commandConnected(&.{ "AUTH", pw });
                defer if (result) |value| self.allocator.free(value);
                if (result == null or !std.mem.eql(u8, result.?, "OK")) return error.AuthenticationFailed;
            }

            // Select database
            if (self.database > 0) {
                var db_buf: [4]u8 = undefined;
                const db_str = std.fmt.bufPrint(&db_buf, "{d}", .{self.database}) catch "0";
                const result = try self.commandConnected(&.{ "SELECT", db_str });
                defer if (result) |value| self.allocator.free(value);
                if (result == null or !std.mem.eql(u8, result.?, "OK")) return error.CommandFailed;
            }
        }

        pub fn disconnect(self: *Redis) void {
            if (self.stream) |stream| {
                stream.close(self.io);
                self.stream = null;
            }
            self.read_pos = 0;
            self.read_len = 0;
        }

        pub fn command(self: *Redis, args: []const []const u8) !?[]const u8 {
            if (self.stream == null) try self.connect();
            return self.commandConnected(args);
        }

        pub fn commandInt(self: *Redis, args: []const []const u8) !?i64 {
            if (self.stream == null) try self.connect();
            try self.sendCommand(args);
            return self.readIntResponse();
        }

        fn connectToHost(self: *Redis) !net.Stream {
            const options: net.IpAddress.ConnectOptions = .{
                .mode = .stream,
                .protocol = .tcp,
            };
            if (net.IpAddress.parse(self.host, self.port)) |address| {
                return address.connect(self.io, options);
            } else |_| {}

            const host_name = try net.HostName.init(self.host);
            return host_name.connect(self.io, self.port, options);
        }

        fn commandConnected(self: *Redis, args: []const []const u8) !?[]const u8 {
            try self.sendCommand(args);
            return self.readResponse();
        }

        fn sendCommand(self: *Redis, args: []const []const u8) !void {
            const stream = self.stream orelse return error.ConnectionClosed;
            var write_buffer: [4096]u8 = undefined;
            var stream_writer = stream.writer(self.io, &write_buffer);
            const writer = &stream_writer.interface;

            try writer.print("*{d}\r\n", .{args.len});
            for (args) |arg| {
                try writer.print("${d}\r\n", .{arg.len});
                try writer.writeAll(arg);
                try writer.writeAll("\r\n");
            }
            try writer.flush();
        }

        fn readResponse(self: *Redis) ResponseReadError!?[]const u8 {
            return self.readResponseDepth(0);
        }

        fn readResponseDepth(self: *Redis, depth: usize) ResponseReadError!?[]const u8 {
            if (depth >= max_resp_depth) return error.NestingTooDeep;
            const byte = try self.readByte();
            return switch (byte) {
                '+' => try self.readLine(), // Simple string
                '-' => blk: { // Error
                    const err_msg = try self.readLine();
                    self.allocator.free(err_msg);
                    break :blk null;
                },
                ':' => blk: { // Integer - convert to string
                    const line = try self.readLine();
                    break :blk line;
                },
                '$' => try self.readBulkString(), // Bulk string
                '*' => blk: { // Array - return first element
                    const len = try self.readInteger();
                    if (len <= 0) break :blk null;
                    const array_len = std.math.cast(usize, len) orelse return error.ResponseTooLarge;
                    if (array_len > max_array_len) return error.ResponseTooLarge;
                    const first = try self.readResponseDepth(depth + 1);
                    errdefer if (first) |f| self.allocator.free(f);
                    // Skip remaining elements
                    var i: usize = 1;
                    while (i < array_len) : (i += 1) {
                        if (try self.readResponseDepth(depth + 1)) |v| self.allocator.free(v);
                    }
                    break :blk first;
                },
                else => null,
            };
        }

        fn readIntResponse(self: *Redis) !?i64 {
            const byte = try self.readByte();
            return switch (byte) {
                ':' => try self.readInteger(),
                '+' => blk: {
                    const line = try self.readLine();
                    defer self.allocator.free(line);
                    break :blk if (std.mem.eql(u8, line, "OK")) 1 else 0;
                },
                '-' => blk: {
                    const err = try self.readLine();
                    self.allocator.free(err);
                    break :blk null;
                },
                '$' => blk: {
                    const str = try self.readBulkString();
                    if (str) |s| {
                        defer self.allocator.free(s);
                        break :blk std.fmt.parseInt(i64, s, 10) catch null;
                    }
                    break :blk null;
                },
                else => null,
            };
        }

        fn readByte(self: *Redis) !u8 {
            if (self.read_pos >= self.read_len) {
                try self.fillBuffer();
            }
            const byte = self.read_buffer[self.read_pos];
            self.read_pos += 1;
            return byte;
        }

        fn fillBuffer(self: *Redis) !void {
            const stream = self.stream orelse return error.ConnectionClosed;
            var buffers: [1][]u8 = .{&self.read_buffer};
            self.read_len = stream.read(self.io, &buffers) catch return error.ConnectionClosed;
            self.read_pos = 0;
            if (self.read_len == 0) return error.ConnectionClosed;
        }

        fn readLine(self: *Redis) ![]const u8 {
            var line: std.ArrayList(u8) = .empty;
            errdefer line.deinit(self.allocator);

            while (true) {
                const byte = try self.readByte();
                if (byte == '\r') {
                    _ = try self.readByte(); // consume \n
                    break;
                }
                if (line.items.len >= max_line_bytes) return error.ResponseTooLarge;
                try line.append(self.allocator, byte);
            }
            return line.toOwnedSlice(self.allocator);
        }

        fn readInteger(self: *Redis) !i64 {
            const line = try self.readLine();
            defer self.allocator.free(line);
            return std.fmt.parseInt(i64, line, 10) catch 0;
        }

        const max_bulk_bytes: usize = 64 * 1024 * 1024;

        fn readBulkString(self: *Redis) !?[]const u8 {
            const len = try self.readInteger();
            if (len < 0) return null;

            const data_size = std.math.cast(usize, len) orelse return error.ResponseTooLarge;
            if (data_size > max_bulk_bytes) return error.ResponseTooLarge;
            var data = try self.allocator.alloc(u8, data_size);
            errdefer self.allocator.free(data);

            var read: usize = 0;
            while (read < data_size) {
                if (self.read_pos >= self.read_len) try self.fillBuffer();
                const available = @min(self.read_len - self.read_pos, data_size - read);
                @memcpy(data[read .. read + available], self.read_buffer[self.read_pos .. self.read_pos + available]);
                read += available;
                self.read_pos += available;
            }

            _ = try self.readByte(); // \r
            _ = try self.readByte(); // \n
            return data;
        }
    };

    pub fn init(allocator: std.mem.Allocator, config: CacheConfig) !*Self {
        if (config.redis_tls) return error.TlsNotSupported;
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
            .redis = Redis.init(
                allocator,
                config.io,
                config.redis_host orelse "127.0.0.1",
                config.redis_port,
                config.redis_password,
                config.redis_database,
            ),
            .mutex = .init,
        };

        // Try to connect
        self.redis.connect() catch {
            // Connection failed, but we'll retry on first use
        };

        return self;
    }

    pub fn driver(self: *Self) CacheDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .get = get,
                .set = set,
                .has = has,
                .del = del,
                .clear = clear,
                .size = size,
                .keys = keys,
                .deinit = deinit,
            },
        };
    }

    fn get(ptr: *anyopaque, key: []const u8) ?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        return self.redis.command(&[_][]const u8{ "GET", key }) catch null;
    }

    fn set(ptr: *anyopaque, key: []const u8, value: []const u8, ttl: ?i64) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        if (ttl) |seconds| {
            var ttl_buf: [20]u8 = undefined;
            const ttl_str = try std.fmt.bufPrint(&ttl_buf, "{d}", .{seconds});
            const result = try self.redis.command(&[_][]const u8{ "SET", key, value, "EX", ttl_str });
            if (result) |r| self.allocator.free(r);
        } else {
            const result = try self.redis.command(&[_][]const u8{ "SET", key, value });
            if (result) |r| self.allocator.free(r);
        }
    }

    fn has(ptr: *anyopaque, key: []const u8) bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        const result = self.redis.commandInt(&[_][]const u8{ "EXISTS", key }) catch return false;
        return result != null and result.? > 0;
    }

    fn del(ptr: *anyopaque, key: []const u8) bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        const result = self.redis.commandInt(&[_][]const u8{ "DEL", key }) catch return false;
        return result != null and result.? > 0;
    }

    fn clear(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        const result = self.redis.command(&[_][]const u8{"FLUSHDB"}) catch return;
        if (result) |r| self.allocator.free(r);
    }

    fn size(ptr: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        const result = self.redis.commandInt(&[_][]const u8{"DBSIZE"}) catch return 0;
        return if (result) |r| @intCast(@max(0, r)) else 0;
    }

    fn keys(ptr: *anyopaque, pattern: ?[]const u8) []const []const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        const p = pattern orelse "*";

        // Use SCAN for production, but simplified KEYS for now
        const result = self.redis.command(&[_][]const u8{ "KEYS", p }) catch return &[_][]const u8{};
        if (result) |r| {
            self.allocator.free(r);
        }
        // Note: Full implementation would parse the array response
        return &[_][]const u8{};
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.redis.disconnect();
        self.allocator.destroy(self);
    }
};

/// Cache manager - high-level API
pub const Cache = struct {
    allocator: std.mem.Allocator,
    config: CacheConfig,
    driver: CacheDriver,
    prefix: []const u8,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: CacheConfig) !Self {
        const driver_ptr = switch (config.driver_type) {
            .memory => blk: {
                const mem = try MemoryCacheDriver.init(allocator, config);
                break :blk mem.driver();
            },
            .filesystem => blk: {
                const fs = try FilesystemCacheDriver.init(allocator, config);
                break :blk fs.driver();
            },
            .redis => blk: {
                const redis = try RedisCacheDriver.init(allocator, config);
                break :blk redis.driver();
            },
            .dynamodb => blk: {
                // Fallback to memory for now
                const mem = try MemoryCacheDriver.init(allocator, config);
                break :blk mem.driver();
            },
        };

        return .{
            .allocator = allocator,
            .config = config,
            .driver = driver_ptr,
            .prefix = config.prefix,
        };
    }

    pub fn deinit(self: *Self) void {
        self.driver.deinit();
    }

    fn prefixKey(self: *Self, key: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ self.prefix, key });
    }

    /// Get a value from cache
    pub fn get(self: *Self, key: []const u8) ?[]const u8 {
        const prefixed = self.prefixKey(key) catch return null;
        defer self.allocator.free(prefixed);
        return self.driver.get(prefixed);
    }

    /// Get a value or set it if missing
    pub fn getOrSet(self: *Self, key: []const u8, default_value: []const u8) ![]const u8 {
        if (self.get(key)) |value| {
            return value;
        }
        try self.set(key, default_value, null);
        return default_value;
    }

    /// Set a value with optional TTL
    pub fn set(self: *Self, key: []const u8, value: []const u8, ttl: ?i64) !void {
        const prefixed = try self.prefixKey(key);
        defer self.allocator.free(prefixed);
        return self.driver.set(prefixed, value, ttl);
    }

    /// Set a value that never expires
    pub fn setForever(self: *Self, key: []const u8, value: []const u8) !void {
        const prefixed = try self.prefixKey(key);
        defer self.allocator.free(prefixed);
        // Pass 0 as TTL to indicate no expiration
        return self.driver.set(prefixed, value, null);
    }

    /// Check if key exists
    pub fn has(self: *Self, key: []const u8) bool {
        const prefixed = self.prefixKey(key) catch return false;
        defer self.allocator.free(prefixed);
        return self.driver.has(prefixed);
    }

    /// Check if key is missing
    pub fn missing(self: *Self, key: []const u8) bool {
        return !self.has(key);
    }

    /// Delete a key
    pub fn del(self: *Self, key: []const u8) bool {
        const prefixed = self.prefixKey(key) catch return false;
        defer self.allocator.free(prefixed);
        return self.driver.del(prefixed);
    }

    /// Delete a key (alias)
    pub fn remove(self: *Self, key: []const u8) bool {
        return self.del(key);
    }

    /// Delete multiple keys
    pub fn deleteMany(self: *Self, to_delete_keys: []const []const u8) usize {
        var deleted: usize = 0;
        for (to_delete_keys) |key| {
            if (self.del(key)) {
                deleted += 1;
            }
        }
        return deleted;
    }

    /// Clear all cache entries
    pub fn clear(self: *Self) void {
        self.driver.clear();
    }

    /// Delete all (alias for clear)
    pub fn deleteAll(self: *Self) void {
        self.clear();
    }

    /// Get cache size
    pub fn size(self: *Self) usize {
        return self.driver.size();
    }

    /// Get all keys matching pattern
    pub fn keys(self: *Self, pattern: ?[]const u8) []const []const u8 {
        return self.driver.keys(pattern);
    }

    /// Remember a value (get or compute)
    pub fn remember(
        self: *Self,
        key: []const u8,
        ttl: ?i64,
        callback: *const fn () anyerror![]const u8,
    ) ![]const u8 {
        if (self.get(key)) |value| {
            return value;
        }

        const value = try callback();
        try self.set(key, value, ttl);
        return value;
    }

    /// Remember forever
    pub fn rememberForever(
        self: *Self,
        key: []const u8,
        callback: *const fn () anyerror![]const u8,
    ) ![]const u8 {
        return self.remember(key, null, callback);
    }

    /// Increment a numeric value
    pub fn increment(self: *Self, key: []const u8, by: i64) !i64 {
        const current = self.get(key);
        const value: i64 = if (current) |c| blk: {
            break :blk std.fmt.parseInt(i64, c, 10) catch 0;
        } else 0;

        const new_value = value + by;
        var buf: [32]u8 = undefined;
        const str = try std.fmt.bufPrint(&buf, "{d}", .{new_value});
        try self.set(key, str, null);
        return new_value;
    }

    /// Decrement a numeric value
    pub fn decrement(self: *Self, key: []const u8, by: i64) !i64 {
        return self.increment(key, -by);
    }
};

// Tests
test "memory cache basic operations" {
    const allocator = std.testing.allocator;
    var cache = try Cache.init(allocator, CacheConfig.memory(std.testing.io));
    defer cache.deinit();

    // Set and get
    try cache.set("key1", "value1", null);
    const value = cache.get("key1");
    try std.testing.expect(value != null);
    try std.testing.expectEqualStrings("value1", value.?);

    // Has
    try std.testing.expect(cache.has("key1"));
    try std.testing.expect(!cache.has("nonexistent"));

    // Delete
    try std.testing.expect(cache.del("key1"));
    try std.testing.expect(!cache.has("key1"));
}

test "memory cache with ttl" {
    const allocator = std.testing.allocator;
    var cache = try Cache.init(allocator, CacheConfig.memory(std.testing.io));
    defer cache.deinit();

    // Set with very short TTL (already expired)
    try cache.set("expiring", "value", -1);

    // Should be expired
    const value = cache.get("expiring");
    try std.testing.expect(value == null);
}

test "memory cache lru eviction" {
    const allocator = std.testing.allocator;
    var config = CacheConfig.memory(std.testing.io);
    config.max_size = 2;

    var cache = try Cache.init(allocator, config);
    defer cache.deinit();

    try cache.set("key1", "value1", null);
    try cache.set("key2", "value2", null);

    // Access key1 to make it recently used
    _ = cache.get("key1");

    // Add key3, should evict key2 (LRU)
    try cache.set("key3", "value3", null);

    try std.testing.expect(cache.has("key1"));
    try std.testing.expect(!cache.has("key2")); // Evicted
    try std.testing.expect(cache.has("key3"));
}

test "pattern matching" {
    try std.testing.expect(matchPattern("hello", "hello"));
    try std.testing.expect(matchPattern("hello", "h*"));
    try std.testing.expect(matchPattern("hello", "*o"));
    try std.testing.expect(matchPattern("hello", "h*o"));
    try std.testing.expect(matchPattern("hello", "*"));
    try std.testing.expect(!matchPattern("hello", "world"));
    try std.testing.expect(matchPattern("hello", "h?llo"));
}

test "cache increment/decrement" {
    const allocator = std.testing.allocator;
    var cache = try Cache.init(allocator, CacheConfig.memory(std.testing.io));
    defer cache.deinit();

    const v1 = try cache.increment("counter", 1);
    try std.testing.expectEqual(@as(i64, 1), v1);

    const v2 = try cache.increment("counter", 5);
    try std.testing.expectEqual(@as(i64, 6), v2);

    const v3 = try cache.decrement("counter", 2);
    try std.testing.expectEqual(@as(i64, 4), v3);
}
