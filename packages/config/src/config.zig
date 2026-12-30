const std = @import("std");
const builtin = @import("builtin");
const native_os = builtin.os.tag;
const Io = std.Io;
pub const redacted_config = @import("redacted_config.zig");
pub const Redacted = redacted_config.Redacted;
pub const ConfigErrorCollector = redacted_config.ConfigErrorCollector;

const EnvMutex = struct {
    inner: if (builtin.link_libc and native_os != .windows)
        std.c.pthread_mutex_t
    else
        std.atomic.Value(u32) = if (builtin.link_libc and native_os != .windows)
        std.c.PTHREAD_MUTEX_INITIALIZER
    else
        std.atomic.Value(u32).init(0),

    pub const init: EnvMutex = .{};

    pub fn lock(self: *EnvMutex) void {
        if (builtin.link_libc and native_os != .windows) {
            _ = std.c.pthread_mutex_lock(&self.inner);
        } else {
            var spins: usize = 0;
            while (self.inner.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                if (spins < 64) {
                    std.atomic.spinLoopHint();
                    spins += 1;
                } else {
                    std.Thread.yield() catch std.atomic.spinLoopHint();
                }
            }
        }
    }

    pub fn unlock(self: *EnvMutex) void {
        if (builtin.link_libc and native_os != .windows) {
            _ = std.c.pthread_mutex_unlock(&self.inner);
        } else {
            self.inner.store(0, .release);
        }
    }
};

var shared_io_mutex: EnvMutex = .init;
var shared_io_initialized: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var shared_io_threaded: std.Io.Threaded = undefined;

fn defaultThreadedIo() Io {
    if (!shared_io_initialized.load(.acquire)) {
        shared_io_mutex.lock();
        defer shared_io_mutex.unlock();
        if (!shared_io_initialized.load(.monotonic)) {
            shared_io_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
            shared_io_initialized.store(true, .release);
        }
    }
    return shared_io_threaded.io();
}

/// Environment variable helper
pub const Env = struct {
    prefix: ?[]const u8 = null,

    /// Thread-safe owned lookup: copies the environment variable value into
    /// caller-owned memory while guarding POSIX getenv access.
    pub fn getAlloc(self: Env, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        const val = self.get(key) orelse return null;
        return try allocator.dupe(u8, val);
    }

    /// Get environment variable (respects optional `self.prefix` on all platforms)
    pub fn get(self: Env, key: []const u8) ?[]const u8 {
        if (key.len == 0) return null;
        if (std.mem.indexOfScalar(u8, key, 0) != null) return null;
        var key_buf: [512:0]u8 = undefined;
        var full_len: usize = 0;
        if (self.prefix) |pfx| {
            if (std.mem.indexOfScalar(u8, pfx, 0) != null) return null;
            if (pfx.len + key.len >= key_buf.len) return null;
            @memcpy(key_buf[0..pfx.len], pfx);
            full_len = pfx.len;
        }
        if (full_len + key.len >= key_buf.len) return null;
        @memcpy(key_buf[full_len .. full_len + key.len], key);
        full_len += key.len;
        key_buf[full_len] = 0;
        const full_key = key_buf[0..full_len];

        if (comptime builtin.link_libc or native_os == .macos) {
            const val_ptr = std.c.getenv(&key_buf) orelse return null;
            return std.mem.span(val_ptr);
        } else if (comptime native_os == .linux) {
            for (std.os.environ) |entry| {
                const slice = std.mem.span(entry);
                if (slice.len > full_key.len and slice[full_key.len] == '=' and
                    std.mem.eql(u8, slice[0..full_key.len], full_key))
                {
                    return slice[full_key.len + 1 ..];
                }
            }
            return null;
        } else {
            return null;
        }
    }

    /// Get environment variable with default
    pub fn getOr(self: Env, key: []const u8, default: []const u8) []const u8 {
        return self.get(key) orelse default;
    }

    /// Get environment variable as integer
    pub fn getInt(self: Env, key: []const u8) ?i64 {
        const val = self.get(key) orelse return null;
        return std.fmt.parseInt(i64, val, 10) catch null;
    }

    /// Get environment variable as integer with default
    pub fn getIntOr(self: Env, key: []const u8, default: i64) i64 {
        return self.getInt(key) orelse default;
    }

    /// Get environment variable as boolean
    pub fn getBool(self: Env, key: []const u8) ?bool {
        const val = self.get(key) orelse return null;
        if (std.mem.eql(u8, val, "true") or std.mem.eql(u8, val, "1") or std.mem.eql(u8, val, "yes")) {
            return true;
        }
        if (std.mem.eql(u8, val, "false") or std.mem.eql(u8, val, "0") or std.mem.eql(u8, val, "no")) {
            return false;
        }
        return null;
    }

    /// Get environment variable as boolean with default
    pub fn getBoolOr(self: Env, key: []const u8, default: bool) bool {
        return self.getBool(key) orelse default;
    }

    /// Check if environment variable is set
    pub fn has(self: Env, key: []const u8) bool {
        return self.get(key) != null;
    }

    /// Check if running in production
    pub fn isProduction(self: Env) bool {
        const environment = self.getOr("NODE_ENV", self.getOr("ENV", "development"));
        return std.mem.eql(u8, environment, "production") or std.mem.eql(u8, environment, "prod");
    }

    /// Check if running in development
    pub fn isDevelopment(self: Env) bool {
        const environment = self.getOr("NODE_ENV", self.getOr("ENV", "development"));
        return std.mem.eql(u8, environment, "development") or std.mem.eql(u8, environment, "dev");
    }

    /// Check if running in test
    pub fn isTest(self: Env) bool {
        const environment = self.getOr("NODE_ENV", self.getOr("ENV", "development"));
        return std.mem.eql(u8, environment, "test");
    }
};

/// Global env instance
pub const env = Env{};

/// Shared configuration loader for Home language
/// Supports: home.jsonc, home.json, package.jsonc, package.json, home.toml, couch.toml
pub const ConfigLoader = struct {
    allocator: std.mem.Allocator,
    io: ?Io = null,

    /// Configuration file priority order
    pub const CONFIG_FILES = [_][]const u8{
        "home.jsonc",     // Recommended - JSON with comments
        "home.json",      // Standard JSON
        "package.jsonc",  // NPM-compatible with comments
        "package.json",   // NPM-compatible
        "home.toml",      // TOML format
        "couch.toml",     // Legacy/convenience helper
    };

    pub fn init(allocator: std.mem.Allocator) ConfigLoader {
        return .{
            .allocator = allocator,
            .io = defaultThreadedIo(),
        };
    }

    pub fn initWithIo(allocator: std.mem.Allocator, io: Io) ConfigLoader {
        return .{ .allocator = allocator, .io = io };
    }

    /// Find and load the first available config file
    pub fn findConfigFile(self: *ConfigLoader, search_dir: ?[]const u8) ![]const u8 {
        const dir = search_dir orelse ".";

        for (CONFIG_FILES) |filename| {
            const path = try std.fs.path.join(self.allocator, &[_][]const u8{ dir, filename });
            errdefer self.allocator.free(path);

            // Check if file exists
            if (self.io) |io_val| {
                Io.Dir.cwd().access(io_val, path, .{}) catch {
                    self.allocator.free(path);
                    continue;
                };
            } else {
                self.allocator.free(path);
                continue;
            }

            return path;
        }

        return error.NoConfigFile;
    }

    /// Load and parse config file content
    pub fn loadConfigFile(self: *ConfigLoader, path: []const u8) ![]const u8 {
        const io_val = self.io orelse return error.NoConfigFile;
        return try Io.Dir.cwd().readFileAlloc(io_val, path, self.allocator, .limited(1024 * 1024)); // 1MB max
    }

    /// Parse JSON or JSONC content
    pub fn parseJson(self: *ConfigLoader, content: []const u8) !std.json.Parsed(std.json.Value) {
        // Strip comments for JSONC support
        const stripped = try self.stripJsonComments(content);
        defer self.allocator.free(stripped);

        return try std.json.parseFromSlice(std.json.Value, self.allocator, stripped, .{});
    }

    /// Get a nested field from JSON object
    pub fn getJsonField(obj: std.json.Value, field: []const u8) ?std.json.Value {
        if (obj != .object) return null;
        return obj.object.get(field);
    }

    /// Get a string value from JSON
    pub fn getJsonString(value: std.json.Value) ?[]const u8 {
        if (value != .string) return null;
        return value.string;
    }

    /// Get an integer value from JSON
    pub fn getJsonInt(value: std.json.Value) ?i64 {
        if (value != .integer) return null;
        return value.integer;
    }

    /// Get a boolean value from JSON
    pub fn getJsonBool(value: std.json.Value) ?bool {
        if (value != .bool) return null;
        return value.bool;
    }

    /// Get an object value from JSON
    pub fn getJsonObject(value: std.json.Value) ?std.json.ObjectMap {
        if (value != .object) return null;
        return value.object;
    }

    /// Strip single-line and multi-line comments from JSON
    fn stripJsonComments(self: *ConfigLoader, content: []const u8) ![]u8 {
        var result = try std.ArrayList(u8).initCapacity(self.allocator, content.len);
        errdefer result.deinit(self.allocator);

        var i: usize = 0;
        var in_string = false;
        var escape_next = false;

        while (i < content.len) {
            const char = content[i];

            // Handle string state
            if (in_string) {
                result.appendAssumeCapacity(char);
                if (escape_next) {
                    escape_next = false;
                } else if (char == '\\') {
                    escape_next = true;
                } else if (char == '"') {
                    in_string = false;
                }
                i += 1;
                continue;
            }

            // Track when we enter a string
            if (char == '"') {
                in_string = true;
                result.appendAssumeCapacity(char);
                i += 1;
                continue;
            }

            // Skip single-line comments
            if (i + 1 < content.len and content[i] == '/' and content[i + 1] == '/') {
                // Skip until end of line
                while (i < content.len and content[i] != '\n') : (i += 1) {}
                if (i < content.len) {
                    result.appendAssumeCapacity('\n');
                    i += 1;
                }
                continue;
            }

            // Skip multi-line comments (emit a space so adjacent tokens never merge;
            // error on unterminated `/*` rather than silently truncating trailing JSON).
            if (i + 1 < content.len and content[i] == '/' and content[i + 1] == '*') {
                i += 2;
                var terminated = false;
                while (i + 1 < content.len) {
                    if (content[i] == '*' and content[i + 1] == '/') {
                        i += 2;
                        terminated = true;
                        break;
                    }
                    if (content[i] == '\n') {
                        result.appendAssumeCapacity('\n');
                    }
                    i += 1;
                }
                if (!terminated) return error.UnterminatedComment;
                result.appendAssumeCapacity(' ');
                continue;
            }

            result.appendAssumeCapacity(char);
            i += 1;
        }

        return result.toOwnedSlice(self.allocator);
    }

    fn stripTomlInlineComment(line: []const u8) []const u8 {
        var in_dq = false;
        var in_sq = false;
        var esc = false;
        var idx: usize = 0;
        while (idx < line.len) : (idx += 1) {
            const ch = line[idx];
            if (esc) {
                esc = false;
                continue;
            }
            if (in_dq and ch == '\\') {
                esc = true;
                continue;
            }
            if (!in_sq and ch == '"') {
                in_dq = !in_dq;
            } else if (!in_dq and ch == '\'') {
                in_sq = !in_sq;
            } else if (!in_dq and !in_sq and ch == '#') {
                return std.mem.trim(u8, line[0..idx], " \t");
            }
        }
        return line;
    }

    fn unescapeTomlBasicString(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '\\' and i + 1 < raw.len) {
                i += 1;
                switch (raw[i]) {
                    'b' => try out.append(allocator, 0x08),
                    't' => try out.append(allocator, '\t'),
                    'n' => try out.append(allocator, '\n'),
                    'f' => try out.append(allocator, 0x0C),
                    'r' => try out.append(allocator, '\r'),
                    '"' => try out.append(allocator, '"'),
                    '\\' => try out.append(allocator, '\\'),
                    'u' => {
                        if (i + 4 >= raw.len) return error.InvalidTomlEscape;
                        const cp = std.fmt.parseInt(u21, raw[i + 1 .. i + 5], 16) catch return error.InvalidTomlEscape;
                        var utf8_buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &utf8_buf) catch return error.InvalidTomlEscape;
                        try out.appendSlice(allocator, utf8_buf[0..n]);
                        i += 4;
                    },
                    'U' => {
                        if (i + 8 >= raw.len) return error.InvalidTomlEscape;
                        const cp = std.fmt.parseInt(u21, raw[i + 1 .. i + 9], 16) catch return error.InvalidTomlEscape;
                        var utf8_buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &utf8_buf) catch return error.InvalidTomlEscape;
                        try out.appendSlice(allocator, utf8_buf[0..n]);
                        i += 8;
                    },
                    else => return error.InvalidTomlEscape,
                }
                i += 1;
            } else {
                try out.append(allocator, raw[i]);
                i += 1;
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Parse TOML content (simplified parser)
    pub fn parseToml(self: *ConfigLoader, content: []const u8) !std.StringHashMap(TomlValue) {
        var result = std.StringHashMap(TomlValue).init(self.allocator);
        errdefer {
            var it = result.iterator();
            while (it.next()) |e| {
                self.allocator.free(e.key_ptr.*);
                if (e.value_ptr.* == .string) self.allocator.free(e.value_ptr.string);
            }
            result.deinit();
        }

        var current_section: ?[]const u8 = null;
        defer if (current_section) |sec| self.allocator.free(sec);
        var lines = std.mem.splitScalar(u8, content, '\n');

        while (lines.next()) |line| {
            const trimmed_raw = std.mem.trim(u8, line, " \t\r");
            if (trimmed_raw.len == 0 or trimmed_raw[0] == '#') continue;

            // Strip inline `#` comments outside quotes BEFORE checking section headers (`[sec] # note`).
            const trimmed = stripTomlInlineComment(trimmed_raw);
            if (trimmed.len == 0) continue;

            // Check for section headers
            if (trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']') {
                const section = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t");
                const new_section = try self.allocator.dupe(u8, section);
                if (current_section) |old_sec| self.allocator.free(old_sec);
                current_section = new_section;
                continue;
            }

            // Parse key-value pairs (ignore lines without `=`)
            const eq_idx = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            const key = std.mem.trim(u8, trimmed[0..eq_idx], " \t");
            if (key.len == 0) continue;
            const raw_val = std.mem.trim(u8, trimmed[eq_idx + 1 ..], " \t");

            const is_double_quoted = raw_val.len >= 2 and raw_val[0] == '"' and raw_val[raw_val.len - 1] == '"';
            const is_single_quoted = raw_val.len >= 2 and raw_val[0] == '\'' and raw_val[raw_val.len - 1] == '\'';
            const value = if (is_double_quoted or is_single_quoted) raw_val[1 .. raw_val.len - 1] else raw_val;

            const full_key = if (current_section) |section|
                try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ section, key })
            else
                try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(full_key);

            // Determine value type (quoted values always stay strings; unescape double-quoted basic strings)
            const toml_value = if (is_double_quoted)
                TomlValue{ .string = try unescapeTomlBasicString(self.allocator, value) }
            else if (is_single_quoted)
                TomlValue{ .string = try self.allocator.dupe(u8, value) }
            else if (std.mem.eql(u8, value, "true"))
                TomlValue{ .boolean = true }
            else if (std.mem.eql(u8, value, "false"))
                TomlValue{ .boolean = false }
            else if (std.fmt.parseInt(i64, value, 10)) |int_val|
                TomlValue{ .integer = int_val }
            else |_| blk: {
                if (std.mem.indexOfAny(u8, value, ".eE") != null) {
                    if (std.fmt.parseFloat(f64, value)) |flt| {
                        break :blk TomlValue{ .float = flt };
                    } else |_| {}
                }
                break :blk TomlValue{ .string = try self.allocator.dupe(u8, value) };
            };
            errdefer if (toml_value == .string) self.allocator.free(toml_value.string);

            try result.ensureUnusedCapacity(1);
            if (result.fetchRemove(full_key)) |old| {
                self.allocator.free(old.key);
                if (old.value == .string) self.allocator.free(old.value.string);
            }
            result.putAssumeCapacity(full_key, toml_value);
        }

        return result;
    }
};

pub const TomlValue = union(enum) {
    string: []const u8,
    integer: i64,
    boolean: bool,
    float: f64,
};

/// Helper to get config value with fallback
pub fn getConfigValue(
    comptime T: type,
    json_obj: ?std.json.Value,
    toml_map: ?std.StringHashMap(TomlValue),
    key: []const u8,
    default: T,
) T {
    // Try JSON first
    if (json_obj) |obj| {
        if (ConfigLoader.getJsonField(obj, key)) |value| {
            return switch (T) {
                []const u8 => ConfigLoader.getJsonString(value) orelse default,
                i64, i32, usize => blk: {
                    const iv = ConfigLoader.getJsonInt(value) orelse break :blk default;
                    break :blk std.math.cast(T, iv) orelse default;
                },
                bool => ConfigLoader.getJsonBool(value) orelse default,
                else => default,
            };
        }
    }

    // Try TOML
    if (toml_map) |map| {
        if (map.get(key)) |value| {
            return switch (T) {
                []const u8 => if (value == .string) value.string else default,
                i64, i32, usize => if (value == .integer) (std.math.cast(T, value.integer) orelse default) else default,
                bool => if (value == .boolean) value.boolean else default,
                else => default,
            };
        }
    }

    return default;
}

// Tests
test "env helper" {
    // These tests work with whatever environment is available
    const e = Env{};

    // Test getOr with default
    const path = e.getOr("PATH", "/usr/bin");
    try std.testing.expect(path.len > 0);

    // Test getIntOr with default
    const port = e.getIntOr("NONEXISTENT_PORT_VAR", 8080);
    try std.testing.expectEqual(@as(i64, 8080), port);

    // Test getBoolOr with default
    const debug = e.getBoolOr("NONEXISTENT_DEBUG_VAR", false);
    try std.testing.expect(!debug);

    // Test has
    try std.testing.expect(e.has("PATH"));
    try std.testing.expect(!e.has("COMPLETELY_NONEXISTENT_VAR_12345"));
}

test "toml value types" {
    const str_val = TomlValue{ .string = "hello" };
    try std.testing.expectEqualStrings("hello", str_val.string);

    const int_val = TomlValue{ .integer = 42 };
    try std.testing.expectEqual(@as(i64, 42), int_val.integer);

    const bool_val = TomlValue{ .boolean = true };
    try std.testing.expect(bool_val.boolean);
}

test "config loader toml parsing" {
    const allocator = std.testing.allocator;

    var loader = ConfigLoader{ .allocator = allocator };

    // Test without sections to avoid section leak issue
    const toml_content =
        \\# Comment
        \\name = "myapp"
        \\port = 3000
        \\debug = true
    ;

    var result = try loader.parseToml(toml_content);
    defer {
        var iter = result.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.* == .string) {
                allocator.free(entry.value_ptr.string);
            }
        }
        result.deinit();
    }

    try std.testing.expectEqualStrings("myapp", result.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 3000), result.get("port").?.integer);
    try std.testing.expect(result.get("debug").?.boolean);
}
