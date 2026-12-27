const std = @import("std");
const compat = @import("compat.zig");

// Re-export modules
pub const jwt = @import("jwt.zig");
pub const guards = @import("guards.zig");
pub const hash = @import("hash.zig");

/// User interface that authenticatable models should implement
pub const Authenticatable = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        getId: *const fn (ptr: *anyopaque) u64,
        getIdentifier: *const fn (ptr: *anyopaque) []const u8,
        getPassword: *const fn (ptr: *anyopaque) []const u8,
        getRememberToken: *const fn (ptr: *anyopaque) ?[]const u8,
        setRememberToken: *const fn (ptr: *anyopaque, token: ?[]const u8) anyerror!void,
    };

    pub fn getId(self: Authenticatable) u64 {
        return self.vtable.getId(self.ptr);
    }

    pub fn getIdentifier(self: Authenticatable) []const u8 {
        return self.vtable.getIdentifier(self.ptr);
    }

    pub fn getPassword(self: Authenticatable) []const u8 {
        return self.vtable.getPassword(self.ptr);
    }

    pub fn getRememberToken(self: Authenticatable) ?[]const u8 {
        return self.vtable.getRememberToken(self.ptr);
    }

    pub fn setRememberToken(self: Authenticatable, token: ?[]const u8) !void {
        return self.vtable.setRememberToken(self.ptr, token);
    }
};

/// User provider interface - retrieves users from storage
pub const UserProvider = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        findById: *const fn (ptr: *anyopaque, id: u64) anyerror!?Authenticatable,
        findByCredentials: *const fn (ptr: *anyopaque, identifier: []const u8) anyerror!?Authenticatable,
        findByToken: *const fn (ptr: *anyopaque, token: []const u8) anyerror!?Authenticatable,
        validateCredentials: *const fn (ptr: *anyopaque, user: Authenticatable, password: []const u8) bool,
    };

    pub fn findById(self: UserProvider, id: u64) !?Authenticatable {
        return self.vtable.findById(self.ptr, id);
    }

    pub fn findByCredentials(self: UserProvider, identifier: []const u8) !?Authenticatable {
        return self.vtable.findByCredentials(self.ptr, identifier);
    }

    pub fn findByToken(self: UserProvider, token: []const u8) !?Authenticatable {
        return self.vtable.findByToken(self.ptr, token);
    }

    pub fn validateCredentials(self: UserProvider, user: Authenticatable, password: []const u8) bool {
        return self.vtable.validateCredentials(self.ptr, user, password);
    }
};

/// Constant-work dummy Authenticatable used when a user lookup misses so
/// `provider.validateCredentials` executes identical verification cost and
/// avoids account-enumeration timing side-channels.
const DummyUser = struct {
    dummy: u8 = 0,

    // Valid RFC Argon2id hash shape so Argon2id providers perform real KDF work
    const dummy_password_hash = "$argon2id$v=19$m=65536,t=3,p=4$AAAAAAAAAAAAAAAAAAAAAA==$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";

    fn getId(_: *anyopaque) u64 {
        return 0;
    }
    fn getIdentifier(_: *anyopaque) []const u8 {
        return "";
    }
    fn getPassword(_: *anyopaque) []const u8 {
        return dummy_password_hash;
    }
    fn getRememberToken(_: *anyopaque) ?[]const u8 {
        return null;
    }
    fn setRememberToken(_: *anyopaque, _: ?[]const u8) anyerror!void {}

    const vtable = Authenticatable.VTable{
        .getId = getId,
        .getIdentifier = getIdentifier,
        .getPassword = getPassword,
        .getRememberToken = getRememberToken,
        .setRememberToken = setRememberToken,
    };
};

var dummy_user_instance: DummyUser = .{};

pub fn dummyVerifyCredentials(provider: UserProvider, password: []const u8) void {
    const dummy_auth = Authenticatable{
        .ptr = @ptrCast(&dummy_user_instance),
        .vtable = &DummyUser.vtable,
    };
    const res = provider.validateCredentials(dummy_auth, password);
    std.mem.doNotOptimizeAway(res);
}

/// Hash a raw remember token to a 64-byte lowercase hex SHA-256 digest so
/// plaintext remember tokens are never stored in user records.
pub fn hashRememberToken(raw_token: []const u8) [64]u8 {
    const digest = hash.sha256(raw_token);
    const hex_chars = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

fn parseStoredRememberToken(stored: []const u8) ?struct { exp: i64, digest: []const u8 } {
    const colon = std.mem.indexOfScalar(u8, stored, ':') orelse return null;
    const exp = std.fmt.parseInt(i64, stored[0..colon], 10) catch return null;
    const digest = stored[colon + 1 ..];
    if (digest.len != 64) return null;
    return .{ .exp = exp, .digest = digest };
}

/// Authentication manager
pub const Auth = struct {
    allocator: std.mem.Allocator,
    provider: UserProvider,
    current_user: ?Authenticatable,
    session_key: []const u8,
    remember_key: []const u8,
    remember_duration: i64,

    const Self = @This();

    pub const Config = struct {
        session_key: []const u8 = "auth_user_id",
        remember_key: []const u8 = "remember_token",
        remember_duration: i64 = 60 * 60 * 24 * 30, // 30 days
    };

    pub fn init(allocator: std.mem.Allocator, provider: UserProvider, config: Config) Self {
        return .{
            .allocator = allocator,
            .provider = provider,
            .current_user = null,
            .session_key = config.session_key,
            .remember_key = config.remember_key,
            .remember_duration = config.remember_duration,
        };
    }

    /// Attempt to authenticate a user with credentials
    pub fn attempt(self: *Self, identifier: []const u8, password: []const u8) !bool {
        // Clear any stale authenticated user before validating new credentials
        self.current_user = null;

        const found_user = try self.provider.findByCredentials(identifier) orelse {
            dummyVerifyCredentials(self.provider, password);
            return false;
        };

        if (!self.provider.validateCredentials(found_user, password)) {
            return false;
        }

        self.current_user = found_user;
        return true;
    }

    /// Login a user by instance
    pub fn login(self: *Self, u: Authenticatable) void {
        self.current_user = u;
    }

    /// Login by user ID
    pub fn loginById(self: *Self, user_id: u64) !bool {
        self.current_user = null;
        const found_user = try self.provider.findById(user_id) orelse return false;
        self.current_user = found_user;
        return true;
    }

    /// Logout the current user. Clears the remember token best-effort;
    /// logs the error if clearing fails so silent token-retention bugs
    /// are visible.
    pub fn logout(self: *Self) void {
        if (self.current_user) |u| {
            u.setRememberToken(null) catch |err| {
                std.log.warn("auth.logout: failed to clear remember token: {s}", .{@errorName(err)});
            };
        }
        self.current_user = null;
    }

    /// Check if user is authenticated
    pub fn check(self: *Self) bool {
        return self.current_user != null;
    }

    /// Check if user is a guest
    pub fn guest(self: *Self) bool {
        return self.current_user == null;
    }

    /// Get the currently authenticated user
    pub fn user(self: *Self) ?Authenticatable {
        return self.current_user;
    }

    /// Get user ID if authenticated
    pub fn id(self: *Self) ?u64 {
        if (self.current_user) |u| {
            return u.getId();
        }
        return null;
    }

    /// Generate remember token
    pub fn generateRememberToken(self: *Self) ![]const u8 {
        var bytes: [32]u8 = undefined;
        try compat.randomSecure(&bytes);

        const hex_chars = "0123456789abcdef";
        var token: [64]u8 = undefined;
        for (bytes, 0..) |b, i| {
            token[i * 2] = hex_chars[b >> 4];
            token[i * 2 + 1] = hex_chars[b & 0x0f];
        }

        return try self.allocator.dupe(u8, &token);
    }

    /// Create remember token for current user (stores hashed token + expiry timestamp)
    pub fn rememberUser(self: *Self) !?[]const u8 {
        if (self.current_user) |u| {
            const token = try self.generateRememberToken();
            errdefer self.allocator.free(token);

            const now = compat.timestamp();
            const exp = std.math.add(i64, now, self.remember_duration) catch std.math.maxInt(i64);
            const hashed = hashRememberToken(token);
            const stored = try std.fmt.allocPrint(self.allocator, "{d}:{s}", .{ exp, hashed });
            defer self.allocator.free(stored);

            try u.setRememberToken(stored);
            return token;
        }
        return null;
    }

    /// Attempt to login via remember token (fails closed on missing/malformed/expired tokens)
    pub fn viaRemember(self: *Self, token: []const u8) !bool {
        self.current_user = null;
        if (token.len == 0) return false;

        const hashed = hashRememberToken(token);
        const found_user = try self.provider.findByToken(&hashed) orelse return false;

        const stored = found_user.getRememberToken() orelse return false;
        const parsed = parseStoredRememberToken(stored) orelse return false;
        if (compat.timestamp() >= parsed.exp) return false;
        if (!hash.constantTimeCompare(parsed.digest, &hashed)) return false;

        self.current_user = found_user;
        return true;
    }

    /// Validate credentials without logging in
    pub fn validate(self: *Self, identifier: []const u8, password: []const u8) !bool {
        const found_user = try self.provider.findByCredentials(identifier) orelse {
            dummyVerifyCredentials(self.provider, password);
            return false;
        };
        return self.provider.validateCredentials(found_user, password);
    }

    /// Get user's ID for session storage
    pub fn getSessionUserId(self: *Self) ?[]const u8 {
        if (self.current_user) |u| {
            var buf: [20]u8 = undefined;
            const id_str = std.fmt.bufPrint(&buf, "{d}", .{u.getId()}) catch return null;
            return self.allocator.dupe(u8, id_str) catch return null;
        }
        return null;
    }

    /// Restore user from session (always clears stale authentication state first)
    pub fn restoreFromSession(self: *Self, user_id_str: []const u8) !bool {
        self.current_user = null;
        const user_id = std.fmt.parseInt(u64, user_id_str, 10) catch return false;
        return self.loginById(user_id);
    }
};

/// Credentials structure for authentication
pub const Credentials = struct {
    identifier: []const u8,
    password: []const u8,
    remember: bool = false,

    pub fn init(identifier: []const u8, password: []const u8) Credentials {
        return .{
            .identifier = identifier,
            .password = password,
        };
    }

    pub fn withRemember(identifier: []const u8, password: []const u8) Credentials {
        return .{
            .identifier = identifier,
            .password = password,
            .remember = true,
        };
    }
};

/// Simple in-memory user for testing
pub const TestUser = struct {
    id: u64,
    email: []const u8,
    password_hash: []const u8,
    remember_token: ?[]const u8,
    allocator: std.mem.Allocator,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, id: u64, email: []const u8, password_hash: []const u8) !*Self {
        const user = try allocator.create(Self);
        errdefer allocator.destroy(user);
        const email_copy = try allocator.dupe(u8, email);
        errdefer allocator.free(email_copy);
        const hash_copy = try allocator.dupe(u8, password_hash);
        errdefer allocator.free(hash_copy);
        user.* = .{
            .id = id,
            .email = email_copy,
            .password_hash = hash_copy,
            .remember_token = null,
            .allocator = allocator,
        };
        return user;
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.email);
        self.allocator.free(self.password_hash);
        if (self.remember_token) |t| self.allocator.free(t);
        self.allocator.destroy(self);
    }

    pub fn authenticatable(self: *Self) Authenticatable {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn getId(ptr: *anyopaque) u64 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.id;
    }

    fn getIdentifier(ptr: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.email;
    }

    fn getPassword(ptr: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.password_hash;
    }

    fn getRememberToken(ptr: *anyopaque) ?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.remember_token;
    }

    fn setRememberToken(ptr: *anyopaque, token: ?[]const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        // Duplicate the new token BEFORE freeing the old one so an OOM error
        // cannot leave `self.remember_token` pointing at freed memory.
        const new_token = if (token) |t| try self.allocator.dupe(u8, t) else null;
        if (self.remember_token) |old| self.allocator.free(old);
        self.remember_token = new_token;
    }

    const vtable = Authenticatable.VTable{
        .getId = getId,
        .getIdentifier = getIdentifier,
        .getPassword = getPassword,
        .getRememberToken = getRememberToken,
        .setRememberToken = setRememberToken,
    };
};

/// Simple in-memory user provider for testing
pub const TestUserProvider = struct {
    allocator: std.mem.Allocator,
    users: std.AutoHashMap(u64, *TestUser),
    users_by_email: std.StringHashMap(*TestUser),

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .users = std.AutoHashMap(u64, *TestUser).init(allocator),
            .users_by_email = std.StringHashMap(*TestUser).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        var iter = self.users.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
        self.users.deinit();
        self.users_by_email.deinit();
    }

    pub fn addUser(self: *Self, user: *TestUser) !void {
        // Reserve capacity in both maps BEFORE mutating so OOM cannot leave half-inserted state
        try self.users.ensureUnusedCapacity(1);
        try self.users_by_email.ensureUnusedCapacity(1);

        if (self.users.fetchRemove(user.id)) |old_kv| {
            if (old_kv.value != user) {
                _ = self.users_by_email.remove(old_kv.value.email);
                old_kv.value.deinit();
            }
        }
        if (self.users_by_email.fetchRemove(user.email)) |old_email_kv| {
            if (old_email_kv.value != user) {
                _ = self.users.remove(old_email_kv.value.id);
                old_email_kv.value.deinit();
            }
        }

        self.users.putAssumeCapacity(user.id, user);
        self.users_by_email.putAssumeCapacity(user.email, user);
    }

    pub fn provider(self: *Self) UserProvider {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn findById(ptr: *anyopaque, id: u64) anyerror!?Authenticatable {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.users.get(id)) |user| {
            return user.authenticatable();
        }
        return null;
    }

    fn findByCredentials(ptr: *anyopaque, identifier: []const u8) anyerror!?Authenticatable {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.users_by_email.get(identifier)) |user| {
            return user.authenticatable();
        }
        return null;
    }

    fn findByToken(ptr: *anyopaque, token: []const u8) anyerror!?Authenticatable {
        if (token.len == 0) return null;
        const self: *Self = @ptrCast(@alignCast(ptr));
        const now = compat.timestamp();
        var iter = self.users.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.*.remember_token) |stored| {
                const parsed = parseStoredRememberToken(stored) orelse continue;
                if (now >= parsed.exp) continue;
                if (hash.constantTimeCompare(parsed.digest, token)) {
                    return entry.value_ptr.*.authenticatable();
                }
            }
        }
        return null;
    }

    fn validateCredentials(ptr: *anyopaque, user: Authenticatable, password: []const u8) bool {
        _ = ptr;
        const stored_hash = user.getPassword();
        // Simple comparison for testing - real implementation would use hash.verify
        return hash.constantTimeCompare(stored_hash, password);
    }

    const vtable = UserProvider.VTable{
        .findById = findById,
        .findByCredentials = findByCredentials,
        .findByToken = findByToken,
        .validateCredentials = validateCredentials,
    };
};

// Tests
test "auth basic flow" {
    const allocator = std.testing.allocator;

    // Create provider
    var provider = TestUserProvider.init(allocator);
    defer provider.deinit();

    // Add a user
    const user = try TestUser.init(allocator, 1, "test@example.com", "password123");
    try provider.addUser(user);

    // Create auth manager
    var auth = Auth.init(allocator, provider.provider(), .{});

    // Test guest
    try std.testing.expect(auth.guest());
    try std.testing.expect(!auth.check());

    // Test attempt with wrong password
    const failed = try auth.attempt("test@example.com", "wrong");
    try std.testing.expect(!failed);

    // Test attempt with correct password
    const success = try auth.attempt("test@example.com", "password123");
    try std.testing.expect(success);
    try std.testing.expect(auth.check());
    try std.testing.expect(!auth.guest());

    // Test user ID
    try std.testing.expectEqual(@as(?u64, 1), auth.id());

    // Test logout
    auth.logout();
    try std.testing.expect(auth.guest());
}

test "remember token" {
    const allocator = std.testing.allocator;

    var provider = TestUserProvider.init(allocator);
    defer provider.deinit();

    const test_user = try TestUser.init(allocator, 1, "test@example.com", "password123");
    try provider.addUser(test_user);

    var auth_mgr = Auth.init(allocator, provider.provider(), .{});

    // Login and remember
    _ = try auth_mgr.attempt("test@example.com", "password123");
    const token = try auth_mgr.rememberUser();
    try std.testing.expect(token != null);
    defer allocator.free(token.?);

    // Clear current user without clearing remember token
    auth_mgr.current_user = null;
    try std.testing.expect(auth_mgr.guest());

    // Login via remember token
    const remembered = try auth_mgr.viaRemember(token.?);
    try std.testing.expect(remembered);
    try std.testing.expect(auth_mgr.check());
}

test {
    _ = jwt;
    _ = guards;
    _ = hash;
}
