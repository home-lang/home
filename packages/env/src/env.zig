// Home Programming Language - Environment Variables
// Cross-platform environment variable access and manipulation

const std = @import("std");
const dotenv = @import("dotenv.zig");
const parser = @import("parser.zig");

pub const DotEnv = dotenv.DotEnv;
pub const ParseError = parser.ParseError;
pub const secure = @import("secure.zig");
pub const cli = @import("cli.zig");
pub const PosixEnv = @import("posix_env.zig");

const builtin = @import("builtin");

// Get environment variable value
pub fn get(allocator: std.mem.Allocator, key: []const u8) !?[]const u8 {
    if (comptime builtin.os.tag == .windows) {
        // On Windows, use Environ API (no libc dependency)
        const environ: std.process.Environ = .{ .block = .{ .use_global = true } };
        return environ.getAlloc(allocator, key) catch |err| switch (err) {
            error.EnvironmentVariableMissing => null,
            else => |e| return e,
        };
    } else if (comptime builtin.os.tag == .linux and !builtin.link_libc) {
        // On static Linux without libc, scan `std.os.environ` directly.
        if (key.len == 0 or std.mem.indexOfAny(u8, key, "=\x00") != null) return error.InvalidEnvironmentKey;
        for (std.os.environ) |entry| {
            const slice = std.mem.span(entry);
            if (slice.len > key.len and slice[key.len] == '=' and
                std.mem.eql(u8, slice[0..key.len], key))
            {
                return try allocator.dupe(u8, slice[key.len + 1 ..]);
            }
        }
        return null;
    } else {
        // On POSIX (macOS etc.), use C getenv directly
        return try PosixEnv.get(allocator, key);
    }
}

// Get environment variable or return default
pub fn getOrDefault(allocator: std.mem.Allocator, key: []const u8, default: []const u8) ![]const u8 {
    if (try get(allocator, key)) |value| {
        return value;
    }
    return try allocator.dupe(u8, default);
}

// Set environment variable
pub fn set(key: []const u8, value: []const u8) !void {
    // Zig doesn't have direct setenv, we need to use platform-specific calls
    if (@import("builtin").os.tag == .windows) {
        return error.NotImplemented; // Windows requires different approach
    }

    try PosixEnv.set(std.heap.page_allocator, key, value);
}

// Unset environment variable
pub fn unset(key: []const u8) !void {
    if (@import("builtin").os.tag == .windows) {
        return error.NotImplemented;
    }

    try PosixEnv.unset(std.heap.page_allocator, key);
}

// Check if environment variable exists
pub fn has(key: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const value = get(allocator, key) catch return false;
    return value != null;
}

// Get all environment variables
pub fn getAll(allocator: std.mem.Allocator) !std.process.EnvMap {
    return try std.process.getEnvMap(allocator);
}

// Parse environment variable as specific type
pub const Parse = struct {
    // Parse as integer
    pub fn asInt(comptime T: type, allocator: std.mem.Allocator, key: []const u8) !?T {
        const value = try get(allocator, key) orelse return null;
        defer allocator.free(value);
        return try std.fmt.parseInt(T, value, 10);
    }

    // Parse as integer with default
    pub fn asIntOrDefault(comptime T: type, allocator: std.mem.Allocator, key: []const u8, default: T) !T {
        return (try asInt(T, allocator, key)) orelse default;
    }

    // Parse as float
    pub fn asFloat(comptime T: type, allocator: std.mem.Allocator, key: []const u8) !?T {
        const value = try get(allocator, key) orelse return null;
        defer allocator.free(value);
        return try std.fmt.parseFloat(T, value);
    }

    // Parse as float with default
    pub fn asFloatOrDefault(comptime T: type, allocator: std.mem.Allocator, key: []const u8, default: T) !T {
        return (try asFloat(T, allocator, key)) orelse default;
    }

    // Parse as boolean (accepts: true/false, 1/0, yes/no, on/off)
    pub fn asBool(allocator: std.mem.Allocator, key: []const u8) !?bool {
        const value = try get(allocator, key) orelse return null;
        defer allocator.free(value);

        const lower = try std.ascii.allocLowerString(allocator, value);
        defer allocator.free(lower);

        if (std.mem.eql(u8, lower, "true") or
            std.mem.eql(u8, lower, "1") or
            std.mem.eql(u8, lower, "yes") or
            std.mem.eql(u8, lower, "on"))
        {
            return true;
        }

        if (std.mem.eql(u8, lower, "false") or
            std.mem.eql(u8, lower, "0") or
            std.mem.eql(u8, lower, "no") or
            std.mem.eql(u8, lower, "off"))
        {
            return false;
        }

        return error.InvalidBooleanValue;
    }

    // Parse as boolean with default
    pub fn asBoolOrDefault(allocator: std.mem.Allocator, key: []const u8, default: bool) !bool {
        return (try asBool(allocator, key)) orelse default;
    }

    // Parse as array (delimiter-separated)
    pub fn asArray(allocator: std.mem.Allocator, key: []const u8, delimiter: []const u8) !?[][]const u8 {
        if (delimiter.len == 0) return error.InvalidDelimiter;
        const value = try get(allocator, key) orelse return null;
        defer allocator.free(value);

        var list = std.ArrayList([]const u8).empty;
        errdefer {
            for (list.items) |item| allocator.free(item);
            list.deinit(allocator);
        }

        var iter = std.mem.splitSequence(u8, value, delimiter);
        while (iter.next()) |item| {
            const trimmed = std.mem.trim(u8, item, " \t\r\n");
            if (trimmed.len > 0) {
                const duped = try allocator.dupe(u8, trimmed);
                errdefer allocator.free(duped);
                try list.append(allocator, duped);
            }
        }

        return try list.toOwnedSlice(allocator);
    }

    // Parse as JSON (returns an owned `std.json.Parsed(T)` so caller can safely
    // access parsed strings after the raw env buffer is freed and `deinit()` cleanly).
    pub fn asJson(comptime T: type, allocator: std.mem.Allocator, key: []const u8) !?std.json.Parsed(T) {
        const value = try get(allocator, key) orelse return null;
        defer allocator.free(value);

        return try std.json.parseFromSlice(T, allocator, value, .{ .allocate = .alloc_always });
    }
};

// Expand environment variables in a string (supports ${VAR}, $VAR, and $$ literal escape)
pub fn expand(allocator: std.mem.Allocator, template: []const u8) ![]const u8 {
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);

    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '$') {
            i += 1;
            if (i >= template.len) {
                try result.append(allocator, '$');
                break;
            }
            if (template[i] == '$') {
                // `$$` escapes a literal `$`
                try result.append(allocator, '$');
                i += 1;
                continue;
            }

            var var_name: []const u8 = undefined;
            var end_idx: usize = undefined;

            if (template[i] == '{') {
                // ${VAR} syntax
                i += 1;
                const start = i;
                while (i < template.len and template[i] != '}') : (i += 1) {}
                if (i >= template.len) return error.UnterminatedVariable;
                var_name = template[start..i];
                end_idx = i + 1;
            } else {
                // $VAR syntax
                const start = i;
                while (i < template.len and (std.ascii.isAlphanumeric(template[i]) or template[i] == '_')) : (i += 1) {}
                var_name = template[start..i];
                end_idx = i;
            }

            if (var_name.len > 0) {
                if (try get(allocator, var_name)) |value| {
                    defer allocator.free(value);
                    try result.appendSlice(allocator, value);
                }
            }

            i = end_idx;
        } else {
            try result.append(allocator, template[i]);
            i += 1;
        }
    }

    return try result.toOwnedSlice(allocator);
}

// Validation helpers
pub const Validate = struct {
    // Require environment variable to exist
    pub fn require(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
        const value = try get(allocator, key) orelse return error.RequiredEnvironmentVariableNotFound;
        return value;
    }

    // Require multiple environment variables
    pub fn requireAll(allocator: std.mem.Allocator, keys: []const []const u8) !std.StringHashMap([]const u8) {
        var map = std.StringHashMap([]const u8).init(allocator);
        errdefer {
            var iter = map.valueIterator();
            while (iter.next()) |value| {
                allocator.free(value.*);
            }
            map.deinit();
        }

        for (keys) |key| {
            const value = try require(allocator, key);
            errdefer allocator.free(value);
            if (map.getPtr(key)) |old| {
                allocator.free(old.*);
                old.* = value;
            } else {
                try map.put(key, value);
            }
        }

        return map;
    }

    fn globMatch(value: []const u8, pattern: []const u8) bool {
        var vi: usize = 0;
        var pi: usize = 0;
        var star_pi: ?usize = null;
        var star_vi: usize = 0;
        while (vi < value.len) {
            if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == value[vi])) {
                vi += 1;
                pi += 1;
            } else if (pi < pattern.len and pattern[pi] == '*') {
                star_pi = pi;
                star_vi = vi;
                pi += 1;
            } else if (star_pi) |sp| {
                pi = sp + 1;
                star_vi += 1;
                vi = star_vi;
            } else {
                return false;
            }
        }
        while (pi < pattern.len and pattern[pi] == '*') {
            pi += 1;
        }
        return pi == pattern.len;
    }

    // Validate environment variable matches full glob pattern (`*` and `?`)
    pub fn matches(allocator: std.mem.Allocator, key: []const u8, pattern: []const u8) !bool {
        const value = try get(allocator, key) orelse return false;
        defer allocator.free(value);

        return globMatch(value, pattern);
    }

    // Validate environment variable is in allowed list
    pub fn oneOf(allocator: std.mem.Allocator, key: []const u8, allowed: []const []const u8) !bool {
        const value = try get(allocator, key) orelse return false;
        defer allocator.free(value);

        for (allowed) |option| {
            if (std.mem.eql(u8, value, option)) {
                return true;
            }
        }

        return false;
    }
};

test "env get and set" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test get non-existent variable
    const value = try get(allocator, "HOME_TEST_VAR_DOES_NOT_EXIST");
    try testing.expectEqual(@as(?[]const u8, null), value);

    // Test has
    try testing.expect(!has("HOME_TEST_VAR_DOES_NOT_EXIST"));
}

test "env getOrDefault" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try getOrDefault(allocator, "HOME_TEST_VAR_DOES_NOT_EXIST", "default_value");
    defer allocator.free(value);

    try testing.expectEqualStrings("default_value", value);
}

test "env parse int" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test default value
    const value = try Parse.asIntOrDefault(i32, allocator, "HOME_TEST_INT_VAR", 42);
    try testing.expectEqual(@as(i32, 42), value);
}

test "env parse bool" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test default value
    const value = try Parse.asBoolOrDefault(allocator, "HOME_TEST_BOOL_VAR", true);
    try testing.expect(value);
}

test "env expand variables" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test with non-existent variables (should be empty)
    const result1 = try expand(allocator, "Hello ${USER_DOES_NOT_EXIST}!");
    defer allocator.free(result1);
    try testing.expectEqualStrings("Hello !", result1);

    const result2 = try expand(allocator, "No variables here");
    defer allocator.free(result2);
    try testing.expectEqualStrings("No variables here", result2);
}

test "env validate require with missing var" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Test require with missing variable
    const result = Validate.require(allocator, "HOME_TEST_MISSING_VAR");
    try testing.expectError(error.RequiredEnvironmentVariableNotFound, result);
}

test {
    std.testing.refAllDecls(dotenv);
    std.testing.refAllDecls(dotenv.DotEnv);
    std.testing.refAllDecls(parser);
    std.testing.refAllDecls(secure);
    std.testing.refAllDecls(secure.SecureKey);
    std.testing.refAllDecls(secure.SecureEnv);
    std.testing.refAllDecls(cli);
}
