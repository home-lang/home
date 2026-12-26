// Security Context - SELinux-style security labels
// Format: user:role:type:level

const std = @import("std");

/// Security context components (similar to SELinux)
pub const SecurityContext = struct {
    user: []const u8, // Security user (e.g., "system_u", "user_u")
    role: []const u8, // Security role (e.g., "system_r", "user_r")
    type_label: []const u8, // Type/domain (e.g., "httpd_t", "user_t")
    level: []const u8, // MLS/MCS level (e.g., "s0", "s0-s0:c0.c1023")

    /// Parse security context from string (user:role:type:level)
    pub fn parse(allocator: std.mem.Allocator, context_str: []const u8) !SecurityContext {
        var parts = std.mem.splitScalar(u8, context_str, ':');

        const user = parts.next() orelse return error.InvalidContext;
        const role = parts.next() orelse return error.InvalidContext;
        const type_label = parts.next() orelse return error.InvalidContext;
        if (user.len == 0 or role.len == 0 or type_label.len == 0) {
            return error.InvalidContext;
        }
        // Preserve full MLS/MCS level including categories after ':' (e.g. "s0-s0:c0.c1023")
        const rest = parts.rest();
        const level = if (rest.len > 0) rest else "s0";

        return create(allocator, user, role, type_label, level);
    }

    /// Create a new security context
    pub fn create(
        allocator: std.mem.Allocator,
        user: []const u8,
        role: []const u8,
        type_label: []const u8,
        level: []const u8,
    ) !SecurityContext {
        const owned_user = try allocator.dupe(u8, user);
        errdefer allocator.free(owned_user);
        const owned_role = try allocator.dupe(u8, role);
        errdefer allocator.free(owned_role);
        const owned_type = try allocator.dupe(u8, type_label);
        errdefer allocator.free(owned_type);
        const owned_level = try allocator.dupe(u8, level);
        return .{
            .user = owned_user,
            .role = owned_role,
            .type_label = owned_type,
            .level = owned_level,
        };
    }

    /// Format context as string (user:role:type:level)
    pub fn toString(self: SecurityContext, allocator: std.mem.Allocator) ![]u8 {
        return try std.fmt.allocPrint(
            allocator,
            "{s}:{s}:{s}:{s}",
            .{ self.user, self.role, self.type_label, self.level },
        );
    }

    /// Free allocated memory
    pub fn deinit(self: *SecurityContext, allocator: std.mem.Allocator) void {
        allocator.free(self.user);
        allocator.free(self.role);
        allocator.free(self.type_label);
        allocator.free(self.level);
    }

    /// Check if two contexts match (wildcards supported)
    pub fn matches(self: SecurityContext, other: SecurityContext) bool {
        return (std.mem.eql(u8, self.user, "*") or std.mem.eql(u8, self.user, other.user)) and
            (std.mem.eql(u8, self.role, "*") or std.mem.eql(u8, self.role, other.role)) and
            (std.mem.eql(u8, self.type_label, "*") or std.mem.eql(u8, self.type_label, other.type_label)) and
            (std.mem.eql(u8, self.level, "*") or std.mem.eql(u8, self.level, other.level));
    }

    /// Clone a context
    pub fn clone(self: SecurityContext, allocator: std.mem.Allocator) !SecurityContext {
        return create(allocator, self.user, self.role, self.type_label, self.level);
    }
};

/// Common security contexts
pub const Contexts = struct {
    /// System context (highest privilege)
    pub fn system(allocator: std.mem.Allocator) !SecurityContext {
        return SecurityContext.create(allocator, "system_u", "system_r", "system_t", "s0");
    }

    /// User context (normal user)
    pub fn user(allocator: std.mem.Allocator) !SecurityContext {
        return SecurityContext.create(allocator, "user_u", "user_r", "user_t", "s0");
    }

    /// Guest context (restricted user)
    pub fn guest(allocator: std.mem.Allocator) !SecurityContext {
        return SecurityContext.create(allocator, "guest_u", "guest_r", "guest_t", "s0");
    }

    /// Service context (daemon/service)
    pub fn service(allocator: std.mem.Allocator, name: []const u8) !SecurityContext {
        const type_label = try std.fmt.allocPrint(allocator, "{s}_t", .{name});
        defer allocator.free(type_label);
        return SecurityContext.create(allocator, "system_u", "system_r", type_label, "s0");
    }

    /// Unconfined context (no restrictions)
    pub fn unconfined(allocator: std.mem.Allocator) !SecurityContext {
        return SecurityContext.create(allocator, "unconfined_u", "unconfined_r", "unconfined_t", "s0");
    }
};

/// Security level comparison for MLS (Multi-Level Security)
pub const Level = struct {
    sensitivity: u8,
    categories: std.AutoHashMap(u16, void),

    pub fn init(allocator: std.mem.Allocator) Level {
        return .{
            .sensitivity = 0,
            .categories = std.AutoHashMap(u16, void).init(allocator),
        };
    }

    pub fn deinit(self: *Level) void {
        self.categories.deinit();
    }

    /// Parse level string (e.g., "s0", "s0:c0.c3", "s0:c42", "s0-s1:c0.c1023")
    pub fn parse(allocator: std.mem.Allocator, level_str: []const u8) !Level {
        var level = Level.init(allocator);
        errdefer level.deinit();

        // Fail closed: require valid 's<digits>' sensitivity prefix
        if (level_str.len < 2 or level_str[0] != 's') {
            return error.InvalidLevel;
        }
        var pos: usize = 1;
        while (pos < level_str.len and std.ascii.isDigit(level_str[pos])) : (pos += 1) {}
        if (pos == 1) return error.InvalidLevel;
        level.sensitivity = try std.fmt.parseInt(u8, level_str[1..pos], 10);

        // Optional MLS range upper bound (e.g. "-s1")
        if (pos < level_str.len and level_str[pos] == '-') {
            pos += 1;
            if (pos >= level_str.len or level_str[pos] != 's') return error.InvalidLevel;
            pos += 1;
            const hi_start = pos;
            while (pos < level_str.len and std.ascii.isDigit(level_str[pos])) : (pos += 1) {}
            if (pos == hi_start) return error.InvalidLevel;
            _ = try std.fmt.parseInt(u8, level_str[hi_start..pos], 10);
        }

        // Only end-of-string or ':' category separator may follow
        if (pos < level_str.len) {
            if (level_str[pos] != ':') return error.InvalidLevel;
            const cat_list = level_str[pos + 1 ..];
            if (cat_list.len == 0) return error.InvalidLevel;
            var cat_parts = std.mem.splitScalar(u8, cat_list, ',');
            while (cat_parts.next()) |raw_part| {
                const part = std.mem.trim(u8, raw_part, " \t");
                if (part.len < 2 or part[0] != 'c') return error.InvalidLevel;

                if (std.mem.indexOf(u8, part, ".c")) |range_sep| {
                    const start_cat = try std.fmt.parseInt(u16, part[1..range_sep], 10);
                    const end_cat = try std.fmt.parseInt(u16, part[range_sep + 2 ..], 10);
                    if (end_cat < start_cat) return error.InvalidLevel;

                    // Guard u16 overflow when end_cat == 65535
                    var cat: u16 = start_cat;
                    while (true) {
                        try level.categories.put(cat, {});
                        if (cat == end_cat) break;
                        cat += 1;
                    }
                } else {
                    const cat = try std.fmt.parseInt(u16, part[1..], 10);
                    try level.categories.put(cat, {});
                }
            }
        }

        return level;
    }

    /// Check if this level dominates another (for MLS enforcement)
    pub fn dominates(self: Level, other: Level) bool {
        if (self.sensitivity < other.sensitivity) return false;

        // Check if all of other's categories are in self's categories
        var iter = other.categories.keyIterator();
        while (iter.next()) |cat| {
            if (!self.categories.contains(cat.*)) return false;
        }

        return true;
    }
};

test "security context creation" {
    const testing = std.testing;

    var ctx = try SecurityContext.create(testing.allocator, "user_u", "user_r", "user_t", "s0");
    defer ctx.deinit(testing.allocator);

    try testing.expectEqualStrings("user_u", ctx.user);
    try testing.expectEqualStrings("user_r", ctx.role);
    try testing.expectEqualStrings("user_t", ctx.type_label);
    try testing.expectEqualStrings("s0", ctx.level);
}

test "security context parsing" {
    const testing = std.testing;

    var ctx = try SecurityContext.parse(testing.allocator, "system_u:system_r:httpd_t:s0");
    defer ctx.deinit(testing.allocator);

    try testing.expectEqualStrings("system_u", ctx.user);
    try testing.expectEqualStrings("system_r", ctx.role);
    try testing.expectEqualStrings("httpd_t", ctx.type_label);
    try testing.expectEqualStrings("s0", ctx.level);
}

test "security context creation and parsing release partial allocations" {
    const checks = struct {
        fn createAndDestroy(allocator: std.mem.Allocator) !void {
            var ctx = try SecurityContext.create(allocator, "user_u", "user_r", "user_t", "s0");
            defer ctx.deinit(allocator);
        }

        fn parseAndDestroy(allocator: std.mem.Allocator) !void {
            var ctx = try SecurityContext.parse(allocator, "user_u:user_r:user_t:s0");
            defer ctx.deinit(allocator);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checks.createAndDestroy, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checks.parseAndDestroy, .{});
}

test "security context matching" {
    const testing = std.testing;

    var ctx1 = try SecurityContext.create(testing.allocator, "user_u", "user_r", "user_t", "s0");
    defer ctx1.deinit(testing.allocator);

    var ctx2 = try SecurityContext.create(testing.allocator, "user_u", "user_r", "user_t", "s0");
    defer ctx2.deinit(testing.allocator);

    var ctx_wildcard = try SecurityContext.create(testing.allocator, "*", "*", "user_t", "*");
    defer ctx_wildcard.deinit(testing.allocator);

    try testing.expect(ctx1.matches(ctx2));
    try testing.expect(ctx_wildcard.matches(ctx1));
}

test "common contexts" {
    const testing = std.testing;

    var sys_ctx = try Contexts.system(testing.allocator);
    defer sys_ctx.deinit(testing.allocator);

    var user_ctx = try Contexts.user(testing.allocator);
    defer user_ctx.deinit(testing.allocator);

    try testing.expectEqualStrings("system_t", sys_ctx.type_label);
    try testing.expectEqualStrings("user_t", user_ctx.type_label);
}
