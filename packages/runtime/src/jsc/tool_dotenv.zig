//! Bun-compatible `.env` loader for the unified `home` CLI runtime (#1141).
//!
//! Mirrors the grammar, precedence, variable expansion, `--env-file` /
//! `--no-env-file` semantics, and `bunfig.toml` env toggle of Bun's
//! `src/dotenv/env_loader.zig`, applying loaded variables directly to the
//! process environment so JS (`process.env`, `Bun.env`, `import.meta.env`),
//! native code (`std.c.getenv`), and child processes all observe the same state.

const std = @import("std");
const builtin = @import("builtin");

const g_io = std.Io.Threaded.global_single_threaded.io();

pub const Suffix = enum {
    development,
    production,
    @"test",
};

pub const Options = struct {
    /// Explicit `--env-file` arguments in command-line order. When non-empty,
    /// default `.env*` discovery is disabled and only these files are loaded.
    env_files: []const []const u8 = &.{},
    /// `--no-env-file` disables default `.env*` loading (explicit `--env-file`
    /// arguments still load, matching Bun).
    no_env_file: bool = false,
    /// Disables default `.env*` loading for package.json scripts so child
    /// `home` / `bun` invocations load their own `.env*` under their own
    /// `NODE_ENV`.
    skip_default_files: bool = false,
    /// `--no-config` skips `bunfig.toml` lookup.
    no_config: bool = false,
    /// Optional explicit `-c` / `--config` path for `bunfig.toml`.
    config_path: ?[]const u8 = null,
    /// When set (for example `.@"test"` in `home test`), forces the default
    /// file suffix regardless of `BUN_ENV` / `NODE_ENV`.
    forced_suffix: ?Suffix = null,
    /// When true (`home test`), sets `NODE_ENV=test` if `NODE_ENV` is not
    /// already defined in the process environment.
    default_node_env_test: bool = false,
};

pub const EnvMap = struct {
    const Entry = struct {
        value: []u8,
        owned_key: bool,
    };

    const MapType = std.StringArrayHashMapUnmanaged(Entry);

    allocator: std.mem.Allocator,
    map: MapType = .empty,

    pub fn init(allocator: std.mem.Allocator) EnvMap {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *EnvMap) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.owned_key) self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.value);
        }
        self.map.deinit(self.allocator);
    }

    pub fn get(self: *const EnvMap, key: []const u8) ?[]const u8 {
        if (comptime builtin.os.tag == .windows) {
            var it = self.map.iterator();
            while (it.next()) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) return entry.value_ptr.value;
            }
            return null;
        }
        return if (self.map.get(key)) |entry| entry.value else null;
    }

    pub fn putOwned(self: *EnvMap, key: []const u8, value: []const u8) !void {
        const owned_val = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_val);
        const gop = try self.map.getOrPut(self.allocator, key);
        if (gop.found_existing) {
            self.allocator.free(gop.value_ptr.value);
            gop.value_ptr.value = owned_val;
            return;
        }
        const owned_key = self.allocator.dupe(u8, key) catch |err| {
            _ = self.map.pop();
            return err;
        };
        gop.key_ptr.* = owned_key;
        gop.value_ptr.* = .{
            .value = owned_val,
            .owned_key = true,
        };
    }

    pub fn loadProcess(self: *EnvMap) !void {
        if (comptime builtin.os.tag == .windows) return self.loadWindowsProcess();
        var i: usize = 0;
        while (std.c.environ[i]) |raw_entry| : (i += 1) {
            const pair = std.mem.span(raw_entry);
            if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
                const key = pair[0..eq];
                const value = pair[eq + 1 ..];
                if (std.mem.eql(u8, key, "__CF_USER_TEXT_ENCODING")) continue;
                if (key.len > 0) try self.putOwned(key, value);
            } else if (pair.len > 0) {
                try self.putOwned(pair, "");
            }
        }
    }

    /// Variables that are already set must win over `.env` files here too.
    fn loadWindowsProcess(self: *EnvMap) !void {
        const k32 = struct {
            extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*:0]u16;
            extern "kernel32" fn FreeEnvironmentStringsW(block: [*:0]u16) callconv(.winapi) c_int;
        };
        const block = k32.GetEnvironmentStringsW() orelse return;
        defer _ = k32.FreeEnvironmentStringsW(block);
        var rest: [*:0]const u16 = block;
        while (rest[0] != 0) {
            const entry = std.mem.span(rest);
            rest += entry.len + 1;
            const pair = try std.unicode.wtf16LeToWtf8Alloc(self.allocator, entry);
            defer self.allocator.free(pair);
            // Names such as `=C:` hold per-drive directories, not variables.
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            if (eq > 0) try self.putOwned(pair[0..eq], pair[eq + 1 ..]);
        }
    }

    pub fn count(self: *const EnvMap) usize {
        return self.map.count();
    }
};

pub const Parser = struct {
    pos: usize = 0,
    src: []const u8,
    value_buffer: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,

    const whitespace_chars = "\t\x0B\x0C \xA0\n\r";

    fn isWhitespace(ch: u8) bool {
        return std.mem.indexOfScalar(u8, whitespace_chars, ch) != null;
    }

    fn skipLine(self: *Parser) void {
        if (std.mem.indexOfAny(u8, self.src[self.pos..], "\n\r")) |i| {
            self.pos += i + 1;
        } else {
            self.pos = self.src.len;
        }
    }

    fn skipWhitespaces(self: *Parser) void {
        var i = self.pos;
        while (i < self.src.len) : (i += 1) {
            if (!isWhitespace(self.src[i])) break;
        }
        self.pos = i;
    }

    fn parseKey(self: *Parser, comptime check_export: bool) ?[]const u8 {
        if (comptime check_export) self.skipWhitespaces();
        const start = self.pos;
        var end = start;
        while (end < self.src.len) : (end += 1) {
            switch (self.src[end]) {
                'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => continue,
                else => break,
            }
        }
        if (end < self.src.len and start < end) {
            self.pos = end;
            self.skipWhitespaces();
            if (self.pos < self.src.len) {
                if (comptime check_export) {
                    if (end < self.pos and std.mem.eql(u8, self.src[start..end], "export")) {
                        if (self.parseKey(false)) |key| return key;
                    }
                }
                switch (self.src[self.pos]) {
                    '=' => {
                        self.pos += 1;
                        return self.src[start..end];
                    },
                    ':' => {
                        const next = self.pos + 1;
                        if (next < self.src.len and isWhitespace(self.src[next])) {
                            self.pos += 2;
                            return self.src[start..end];
                        }
                    },
                    else => {},
                }
            }
        }
        self.pos = start;
        return null;
    }

    fn parseQuoted(self: *Parser, comptime quote: u8) !?[]const u8 {
        std.debug.assert(self.src[self.pos] == quote);
        const start = self.pos;
        self.value_buffer.clearRetainingCapacity();
        var end = start + 1;
        while (end < self.src.len) : (end += 1) {
            switch (self.src[end]) {
                '\\' => {
                    if (end + 1 < self.src.len) end += 1;
                },
                quote => {
                    end += 1;
                    self.pos = end;
                    self.skipWhitespaces();
                    if (self.pos >= self.src.len or
                        self.src[self.pos] == '#' or
                        std.mem.indexOfScalar(u8, self.src[end..self.pos], '\n') != null or
                        std.mem.indexOfScalar(u8, self.src[end..self.pos], '\r') != null)
                    {
                        var i = start;
                        while (i < end) {
                            switch (self.src[i]) {
                                '\\' => if (comptime quote == '"') {
                                    if (i + 1 < end) {
                                        switch (self.src[i + 1]) {
                                            'n' => {
                                                try self.value_buffer.append(self.allocator, '\n');
                                                i += 2;
                                            },
                                            'r' => {
                                                try self.value_buffer.append(self.allocator, '\r');
                                                i += 2;
                                            },
                                            else => {
                                                try self.value_buffer.appendSlice(self.allocator, self.src[i..][0..2]);
                                                i += 2;
                                            },
                                        }
                                    } else {
                                        try self.value_buffer.append(self.allocator, '\\');
                                        i += 1;
                                    }
                                } else {
                                    try self.value_buffer.append(self.allocator, '\\');
                                    i += 1;
                                },
                                '\r' => {
                                    i += 1;
                                    if (i >= end or self.src[i] != '\n') {
                                        try self.value_buffer.append(self.allocator, '\n');
                                    }
                                },
                                else => |c| {
                                    try self.value_buffer.append(self.allocator, c);
                                    i += 1;
                                },
                            }
                        }
                        return self.value_buffer.items;
                    }
                    self.pos = start;
                },
                else => {},
            }
        }
        return null;
    }

    fn parseValue(self: *Parser) ![]const u8 {
        const start = self.pos;
        self.skipWhitespaces();
        var end = self.pos;
        if (end >= self.src.len) return self.src[self.src.len..];
        switch (self.src[end]) {
            inline '`', '"', '\'' => |quote| {
                if (try self.parseQuoted(quote)) |value| {
                    return value[1 .. value.len - 1];
                }
            },
            else => {},
        }
        end = start;
        while (end < self.src.len) : (end += 1) {
            switch (self.src[end]) {
                '#', '\r', '\n' => break,
                else => {},
            }
        }
        self.pos = end;
        return std.mem.trim(u8, self.src[start..end], whitespace_chars);
    }

    fn expandValue(self: *Parser, map: *const EnvMap, value: []const u8) !?[]const u8 {
        if (value.len < 2) return null;

        self.value_buffer.clearRetainingCapacity();

        var pos = value.len - 2;
        var last = value.len;
        while (true) {
            if (value[pos] == '$') {
                if (pos > 0 and value[pos - 1] == '\\') {
                    try self.value_buffer.insertSlice(self.allocator, 0, value[pos..last]);
                    pos -= 1;
                    last = pos;
                } else {
                    var end = if (value[pos + 1] == '{') pos + 2 else pos + 1;
                    const key_start = end;
                    while (end < value.len) : (end += 1) {
                        switch (value[end]) {
                            'a'...'z', 'A'...'Z', '0'...'9', '_' => continue,
                            else => break,
                        }
                    }
                    const lookup_value = map.get(value[key_start..end]);
                    const default_value = if (std.mem.startsWith(u8, value[end..], ":-")) blk: {
                        end += 2;
                        const value_start = end;
                        while (end < value.len) : (end += 1) {
                            switch (value[end]) {
                                '}', '\\' => break,
                                else => continue,
                            }
                        }
                        break :blk value[value_start..end];
                    } else "";
                    if (end < value.len and value[end] == '}') end += 1;
                    try self.value_buffer.insertSlice(self.allocator, 0, value[end..last]);
                    try self.value_buffer.insertSlice(self.allocator, 0, lookup_value orelse default_value);
                    last = pos;
                }
            }
            if (pos == 0) {
                if (last == value.len) return null;
                break;
            }
            pos -= 1;
        }
        if (last > 0) {
            try self.value_buffer.insertSlice(self.allocator, 0, value[0..last]);
        }
        return self.value_buffer.items;
    }

    pub fn parseInto(
        allocator: std.mem.Allocator,
        map: *EnvMap,
        src: []const u8,
        value_buffer: *std.ArrayListUnmanaged(u8),
        comptime override: bool,
        comptime expand: bool,
    ) !void {
        value_buffer.clearRetainingCapacity();
        var parser = Parser{
            .src = src,
            .value_buffer = value_buffer,
            .allocator = allocator,
        };
        const initial_count = map.map.count();
        while (parser.pos < parser.src.len) {
            const key = parser.parseKey(true) orelse {
                parser.skipLine();
                continue;
            };
            const value = try parser.parseValue();
            const owned_val = try allocator.dupe(u8, value);
            errdefer allocator.free(owned_val);

            const gop = try map.map.getOrPut(allocator, key);
            if (gop.found_existing) {
                if (gop.index < initial_count) {
                    if (comptime !override) {
                        allocator.free(owned_val);
                        continue;
                    }
                }
                allocator.free(gop.value_ptr.value);
                gop.value_ptr.value = owned_val;
            } else {
                const owned_key = allocator.dupe(u8, key) catch |err| {
                    _ = map.map.pop();
                    return err;
                };
                gop.key_ptr.* = owned_key;
                gop.value_ptr.* = .{
                    .value = owned_val,
                    .owned_key = true,
                };
            }
        }
        if (comptime expand) {
            for (map.map.values()[initial_count..]) |*entry| {
                if (try parser.expandValue(map, entry.value)) |expanded| {
                    const owned_val = try allocator.dupe(u8, expanded);
                    allocator.free(entry.value);
                    entry.value = owned_val;
                }
            }
        }
    }
};

fn readRegularFileAlloc(allocator: std.mem.Allocator, file_path: []const u8) !?[]u8 {
    var file = std.Io.Dir.cwd().openFile(g_io, file_path, .{}) catch return null;
    defer file.close(g_io);
    const stat = file.stat(g_io) catch return null;
    if (stat.kind != .file or stat.size == 0) return null;
    const size: usize = @intCast(stat.size);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);
    var total: usize = 0;
    while (total < size) {
        const n = file.readPositionalAll(g_io, buf[total..], total) catch {
            allocator.free(buf);
            return null;
        };
        if (n == 0) break;
        total += n;
    }
    if (total != size) {
        const trimmed = try allocator.realloc(buf, total);
        return trimmed;
    }
    return buf;
}

fn loadFileIntoMap(
    allocator: std.mem.Allocator,
    map: *EnvMap,
    loaded_paths: *std.StringHashMapUnmanaged(void),
    file_path: []const u8,
    value_buffer: *std.ArrayListUnmanaged(u8),
) !void {
    if (loaded_paths.contains(file_path)) return;
    const key = try allocator.dupe(u8, file_path);
    loaded_paths.put(allocator, key, {}) catch |err| {
        allocator.free(key);
        return err;
    };
    const contents = (try readRegularFileAlloc(allocator, file_path)) orelse return;
    defer allocator.free(contents);
    try Parser.parseInto(allocator, map, contents, value_buffer, false, true);
}

fn loadExplicitFiles(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    map: *EnvMap,
    loaded_paths: *std.StringHashMapUnmanaged(void),
    env_files: []const []const u8,
    value_buffer: *std.ArrayListUnmanaged(u8),
) !void {
    var i: usize = env_files.len;
    while (i > 0) : (i -= 1) {
        const arg_value = std.mem.trim(u8, env_files[i - 1], " ");
        if (arg_value.len == 0) continue;
        var iter = std.mem.splitBackwardsScalar(u8, arg_value, ',');
        while (iter.next()) |raw_part| {
            const file_path = raw_part;
            if (file_path.len == 0) continue;
            const resolved = if (std.fs.path.isAbsolute(file_path))
                try allocator.dupe(u8, file_path)
            else
                try std.fs.path.resolve(allocator, &.{ cwd, file_path });
            defer allocator.free(resolved);
            try loadFileIntoMap(allocator, map, loaded_paths, resolved, value_buffer);
        }
    }
}

pub fn detectSuffix(map: *const EnvMap) Suffix {
    const env = map.get("BUN_ENV") orelse map.get("NODE_ENV") orelse return .development;
    if (std.mem.eql(u8, env, "production")) return .production;
    if (std.mem.eql(u8, env, "test")) return .@"test";
    return .development;
}

fn loadDefaultFiles(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    map: *EnvMap,
    loaded_paths: *std.StringHashMapUnmanaged(void),
    suffix: Suffix,
    value_buffer: *std.ArrayListUnmanaged(u8),
) !void {
    const local_env_name: []const u8 = switch (suffix) {
        .development => ".env.development.local",
        .production => ".env.production.local",
        .@"test" => ".env.test.local",
    };
    const mode_env_name: []const u8 = switch (suffix) {
        .development => ".env.development",
        .production => ".env.production",
        .@"test" => ".env.test",
    };

    const candidates_non_test = [_][]const u8{
        local_env_name,
        ".env.local",
        mode_env_name,
        ".env",
    };
    const candidates_test = [_][]const u8{
        local_env_name,
        mode_env_name,
        ".env",
    };
    const candidates: []const []const u8 = if (suffix == .@"test") &candidates_test else &candidates_non_test;

    for (candidates) |name| {
        const full = try std.fs.path.join(allocator, &.{ cwd, name });
        defer allocator.free(full);
        try loadFileIntoMap(allocator, map, loaded_paths, full, value_buffer);
    }
}

/// Checks `bunfig.toml` (or an explicit `--config` file) for `env = false`
/// or `[env]\nfile = false`.
pub fn bunfigDisablesDotEnv(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    no_config: bool,
    config_path: ?[]const u8,
) bool {
    if (no_config) return false;
    const path = if (config_path) |cp|
        (if (std.fs.path.isAbsolute(cp))
            allocator.dupe(u8, cp) catch return false
        else
            std.fs.path.resolve(allocator, &.{ cwd, cp }) catch return false)
    else
        std.fs.path.join(allocator, &.{ cwd, "bunfig.toml" }) catch return false;
    defer allocator.free(path);

    const bytes = (readRegularFileAlloc(allocator, path) catch return false) orelse return false;
    defer allocator.free(bytes);

    return parseBunfigDisablesDotEnv(bytes);
}

fn parseBunfigDisablesDotEnv(src: []const u8) bool {
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw_line| {
        const without_cr = std.mem.trimEnd(u8, raw_line, "\r");
        const uncommented = if (std.mem.indexOfScalar(u8, without_cr, '#')) |hash|
            without_cr[0..hash]
        else
            without_cr;
        const line = std.mem.trim(u8, uncommented, " \t");
        if (line.len == 0) continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            section = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (section.len == 0 and std.mem.eql(u8, key, "env")) {
            if (std.mem.eql(u8, val, "false")) return true;
            if (std.mem.eql(u8, val, "true")) return false;
        } else if (std.mem.eql(u8, section, "env") and std.mem.eql(u8, key, "file")) {
            if (std.mem.eql(u8, val, "false")) return true;
            if (std.mem.eql(u8, val, "true")) return false;
        }
    }
    return false;
}

fn setProcessEnv(allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    if (key.len == 0 or std.mem.indexOfScalar(u8, key, '=') != null or std.mem.indexOfScalar(u8, key, 0) != null) return;
    if (std.mem.indexOfScalar(u8, value, 0) != null) return;
    const key_z = try allocator.dupeSentinel(u8, key, 0);
    defer allocator.free(key_z);
    const val_z = try allocator.dupeSentinel(u8, value, 0);
    defer allocator.free(val_z);

    if (comptime builtin.os.tag == .windows) {
        const win_c = struct {
            extern "c" fn _putenv_s(name: [*:0]const u8, val: [*:0]const u8) c_int;
        };
        _ = win_c._putenv_s(key_z.ptr, val_z.ptr);
    } else {
        const posix_c = struct {
            extern "c" fn setenv(name: [*:0]const u8, val: [*:0]const u8, overwrite: c_int) c_int;
        };
        _ = posix_c.setenv(key_z.ptr, val_z.ptr, 1);
    }
}

/// Load `.env*` files according to `opts` and apply every newly loaded variable
/// directly to the OS process environment.
pub fn loadAndApply(allocator: std.mem.Allocator, cwd: []const u8, opts: Options) !void {
    var map = EnvMap.init(allocator);
    defer map.deinit();

    try map.loadProcess();
    const initial_process_count = map.count();

    if (opts.default_node_env_test and map.get("NODE_ENV") == null) {
        try map.putOwned("NODE_ENV", "test");
    }

    var loaded_paths: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = loaded_paths.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        loaded_paths.deinit(allocator);
    }

    var value_buffer: std.ArrayListUnmanaged(u8) = .empty;
    defer value_buffer.deinit(allocator);

    if (opts.env_files.len > 0) {
        try loadExplicitFiles(allocator, cwd, &map, &loaded_paths, opts.env_files, &value_buffer);
    } else if (!opts.no_env_file and !opts.skip_default_files and !bunfigDisablesDotEnv(allocator, cwd, opts.no_config, opts.config_path)) {
        const suffix = opts.forced_suffix orelse detectSuffix(&map);
        try loadDefaultFiles(allocator, cwd, &map, &loaded_paths, suffix, &value_buffer);
    }

    const keys = map.map.keys();
    const values = map.map.values();
    for (initial_process_count..keys.len) |idx| {
        try setProcessEnv(allocator, keys[idx], values[idx].value);
    }
}

test "dotenv: basic assignments, colon syntax, export prefix, comments, and invalid lines" {
    const T = std.testing;
    var map = EnvMap.init(T.allocator);
    defer map.deinit();
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);

    const src =
        \\# full line comment
        \\FOO=bar
        \\SPACED =  hello world  
        \\COLON: colon value
        \\export EXPORTED = yes
        \\export = literal_export
        \\INLINE=val#comment
        \\QUOTED='bar' # trailing comment
        \\...INVALID_LINE
        \\BARE_INVALID
        \\EMPTY=
        \\AFTER_INVALID=ok
    ;
    try Parser.parseInto(T.allocator, &map, src, &buf, false, true);

    try T.expectEqualStrings("bar", map.get("FOO").?);
    try T.expectEqualStrings("hello world", map.get("SPACED").?);
    try T.expectEqualStrings("colon value", map.get("COLON").?);
    try T.expectEqualStrings("yes", map.get("EXPORTED").?);
    try T.expectEqualStrings("literal_export", map.get("export").?);
    try T.expectEqualStrings("val", map.get("INLINE").?);
    try T.expectEqualStrings("bar", map.get("QUOTED").?);
    try T.expectEqualStrings("", map.get("EMPTY").?);
    try T.expectEqualStrings("ok", map.get("AFTER_INVALID").?);
    try T.expect(map.get("BARE_INVALID") == null);
}

test "dotenv: quotes, multiline values, CRLF normalization, and escapes match Bun" {
    const T = std.testing;
    var map = EnvMap.init(T.allocator);
    defer map.deinit();
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);

    const src =
        "FOO=hello\r\n" ++
        "DOUBLE=\"a\\nb\\rc\\\"d\\$FOO\"\r\n" ++
        "SINGLE='line1\r\rline2 $FOO \\$FOO'\r\n" ++
        "BACKTICK=`${FOO} \\$FOO`\r\n" ++
        "ZERO=''\r\n";
    try Parser.parseInto(T.allocator, &map, src, &buf, false, true);

    try T.expectEqualStrings("hello", map.get("FOO").?);
    try T.expectEqualStrings("a\nb\rc\\\"d$FOO", map.get("DOUBLE").?);
    try T.expectEqualStrings("line1\n\nline2 hello $FOO", map.get("SINGLE").?);
    try T.expectEqualStrings("hello $FOO", map.get("BACKTICK").?);
    try T.expectEqualStrings("", map.get("ZERO").?);
}

test "dotenv: variable expansion with defaults and process-env precedence" {
    const T = std.testing;
    var map = EnvMap.init(T.allocator);
    defer map.deinit();
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);

    // Pre-existing process env wins and stays unexpanded.
    try map.putOwned("INHERITED", "$FOO");
    try map.putOwned("OVERRIDDEN", "from_process");

    const src =
        \\OVERRIDDEN=from_file
        \\DUP=first
        \\DUP=second
        \\FOO=foo
        \\BAR=$FOO bar
        \\MOO=${FOO} ${BAR:-fail} ${MISSING:-fallback}
        \\ESC=\$FOO
    ;
    try Parser.parseInto(T.allocator, &map, src, &buf, false, true);

    try T.expectEqualStrings("$FOO", map.get("INHERITED").?);
    try T.expectEqualStrings("from_process", map.get("OVERRIDDEN").?);
    try T.expectEqualStrings("second", map.get("DUP").?);
    try T.expectEqualStrings("foo", map.get("FOO").?);
    try T.expectEqualStrings("foo bar", map.get("BAR").?);
    try T.expectEqualStrings("foo foo bar fallback", map.get("MOO").?);
    try T.expectEqualStrings("$FOO", map.get("ESC").?);
}

test "dotenv: default file precedence across development, production, and test modes" {
    const T = std.testing;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();

    const fixtures = [_][2][]const u8{
        .{ ".env", "FROM_BASE=1\nWIN=base\nLOC_WIN=base\nMODE_WIN=base\n" },
        .{ ".env.local", "FROM_LOCAL=1\nLOC_WIN=local\nWIN=local\n" },
        .{ ".env.development", "FROM_DEV=1\nMODE_WIN=dev\nWIN=dev\n" },
        .{ ".env.development.local", "FROM_DEV_LOCAL=1\nWIN=dev_local\n" },
        .{ ".env.production", "FROM_PROD=1\nMODE_WIN=prod\nWIN=prod\n" },
        .{ ".env.production.local", "FROM_PROD_LOCAL=1\nWIN=prod_local\n" },
        .{ ".env.test", "FROM_TEST=1\nMODE_WIN=test\nWIN=test\n" },
        .{ ".env.test.local", "FROM_TEST_LOCAL=1\nWIN=test_local\n" },
    };
    for (fixtures) |f| {
        var file = try tmp.dir.createFile(g_io, f[0], .{});
        defer file.close(g_io);
        try file.writeStreamingAll(g_io, f[1]);
    }
    const dir_path = try tmp.dir.realPathFileAlloc(g_io, ".", T.allocator);
    defer T.allocator.free(dir_path);

    // Development mode
    {
        var map = EnvMap.init(T.allocator);
        defer map.deinit();
        var loaded: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = loaded.keyIterator();
            while (it.next()) |k| T.allocator.free(k.*);
            loaded.deinit(T.allocator);
        }
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(T.allocator);
        try loadDefaultFiles(T.allocator, dir_path, &map, &loaded, .development, &buf);
        try T.expectEqualStrings("dev_local", map.get("WIN").?);
        try T.expectEqualStrings("local", map.get("LOC_WIN").?);
        try T.expectEqualStrings("dev", map.get("MODE_WIN").?);
        try T.expectEqualStrings("1", map.get("FROM_LOCAL").?);
        try T.expect(map.get("FROM_PROD") == null);
        try T.expect(map.get("FROM_TEST") == null);
    }

    // Production mode
    {
        var map = EnvMap.init(T.allocator);
        defer map.deinit();
        var loaded: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = loaded.keyIterator();
            while (it.next()) |k| T.allocator.free(k.*);
            loaded.deinit(T.allocator);
        }
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(T.allocator);
        try loadDefaultFiles(T.allocator, dir_path, &map, &loaded, .production, &buf);
        try T.expectEqualStrings("prod_local", map.get("WIN").?);
        try T.expectEqualStrings("local", map.get("LOC_WIN").?);
        try T.expectEqualStrings("prod", map.get("MODE_WIN").?);
        try T.expect(map.get("FROM_DEV") == null);
        try T.expect(map.get("FROM_TEST") == null);
    }

    // Test mode: .env.local must be skipped!
    {
        var map = EnvMap.init(T.allocator);
        defer map.deinit();
        var loaded: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = loaded.keyIterator();
            while (it.next()) |k| T.allocator.free(k.*);
            loaded.deinit(T.allocator);
        }
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(T.allocator);
        try loadDefaultFiles(T.allocator, dir_path, &map, &loaded, .@"test", &buf);
        try T.expectEqualStrings("test_local", map.get("WIN").?);
        try T.expectEqualStrings("base", map.get("LOC_WIN").?);
        try T.expect(map.get("FROM_LOCAL") == null);
        try T.expectEqualStrings("test", map.get("MODE_WIN").?);
        try T.expect(map.get("FROM_DEV") == null);
        try T.expect(map.get("FROM_PROD") == null);
    }
}

test "dotenv: explicit --env-file comma lists, reverse priority, and bunfig toggle" {
    const T = std.testing;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();

    for ([_][2][]const u8{
        .{ ".env", "DEFAULT=yes\n" },
        .{ ".env.a", "A=1\nSHARED=from_a\n" },
        .{ ".env.b", "B=2\nSHARED=from_b\n" },
        .{ ".env.c", "C=3\nSHARED=from_c\n" },
    }) |f| {
        var file = try tmp.dir.createFile(g_io, f[0], .{});
        defer file.close(g_io);
        try file.writeStreamingAll(g_io, f[1]);
    }
    const dir_path = try tmp.dir.realPathFileAlloc(g_io, ".", T.allocator);
    defer T.allocator.free(dir_path);

    var map = EnvMap.init(T.allocator);
    defer map.deinit();
    var loaded: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = loaded.keyIterator();
        while (it.next()) |k| T.allocator.free(k.*);
        loaded.deinit(T.allocator);
    }
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);

    try loadExplicitFiles(T.allocator, dir_path, &map, &loaded, &.{ ".env.a,.env.b", ".env.c", ".env.missing" }, &buf);
    try T.expect(map.get("DEFAULT") == null);
    try T.expectEqualStrings("1", map.get("A").?);
    try T.expectEqualStrings("2", map.get("B").?);
    try T.expectEqualStrings("3", map.get("C").?);
    try T.expectEqualStrings("from_c", map.get("SHARED").?);

    try T.expect(parseBunfigDisablesDotEnv("env = false\n"));
    try T.expect(!parseBunfigDisablesDotEnv("env = true\n"));
    try T.expect(parseBunfigDisablesDotEnv("[env]\nfile = false\n"));
    try T.expect(!parseBunfigDisablesDotEnv("[env]\nfile = true\n"));
}

test "dotenv: loadAndApply updates process environment" {
    const T = std.testing;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();

    {
        var file = try tmp.dir.createFile(g_io, ".env.apply", .{});
        defer file.close(g_io);
        try file.writeStreamingAll(g_io, "HOME_DOTENV_UNIT_APPLIED=hello_apply\n");
    }
    const dir_path = try tmp.dir.realPathFileAlloc(g_io, ".", T.allocator);
    defer T.allocator.free(dir_path);

    try loadAndApply(T.allocator, dir_path, .{
        .env_files = &.{".env.apply"},
    });
    const raw = std.c.getenv("HOME_DOTENV_UNIT_APPLIED") orelse return error.TestUnexpectedResult;
    try T.expectEqualStrings("hello_apply", std.mem.span(raw));
}
