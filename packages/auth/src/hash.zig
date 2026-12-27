const std = @import("std");
const compat = @import("compat.zig");

/// Password hashing using Argon2
pub const Hash = struct {
    allocator: std.mem.Allocator,
    config: Config,

    const Self = @This();

    pub const Config = struct {
        // Argon2 parameters
        time_cost: u32 = 3, // iterations
        memory_cost: u32 = 65536, // 64 MB in KB
        parallelism: u8 = 4, // threads
        hash_length: u32 = 32, // output length
    };

    pub fn init(allocator: std.mem.Allocator, config: Config) Self {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    const MIN_SALT_LEN: usize = 16;
    const MAX_SALT_LEN: usize = 64;
    const MIN_HASH_LEN: usize = 16;
    const MAX_HASH_LEN: usize = 128;
    const MIN_P: u8 = 1;
    const MAX_P: u8 = 16;
    const MIN_T: u32 = 1;
    const MAX_T: u32 = 16;
    const MAX_M: u32 = 262144;

    fn areParamsValid(m: u32, t: u32, p: u8) bool {
        if (p < MIN_P or p > MAX_P) return false;
        if (t < MIN_T or t > MAX_T) return false;
        if (m < @as(u32, p) * 8 or m > MAX_M) return false;
        return true;
    }

    /// Hash a password
    pub fn make(self: *Self, password: []const u8) ![]const u8 {
        // Generate random salt
        var salt: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &salt);
        try compat.randomSecure(&salt);

        return self.hashWithSalt(password, &salt);
    }

    /// Hash with a specific salt (for testing)
    pub fn hashWithSalt(self: *Self, password: []const u8, salt: []const u8) ![]const u8 {
        if (salt.len < MIN_SALT_LEN or salt.len > MAX_SALT_LEN) return error.InvalidSalt;
        if (self.config.hash_length < MIN_HASH_LEN or self.config.hash_length > MAX_HASH_LEN) return error.InvalidHashLength;
        if (!areParamsValid(self.config.memory_cost, self.config.time_cost, self.config.parallelism)) {
            return error.InvalidParameters;
        }

        var hash_buf: [MAX_HASH_LEN]u8 = undefined;
        defer std.crypto.secureZero(u8, &hash_buf);
        const hash_slice = hash_buf[0..self.config.hash_length];

        // Use Argon2id with full bounded salt (no 16-byte truncation)
        std.crypto.pwhash.argon2.kdf(
            self.allocator,
            hash_slice,
            password,
            salt,
            .{
                .t = self.config.time_cost,
                .m = self.config.memory_cost,
                .p = self.config.parallelism,
            },
            .argon2id,
            compat.io(),
        ) catch return error.HashingFailed;

        // Format: $argon2id$v=19$m=65536,t=3,p=4$<salt>$<hash>
        const salt_b64 = try base64Encode(self.allocator, salt);
        defer self.allocator.free(salt_b64);

        const hash_b64 = try base64Encode(self.allocator, hash_slice);
        defer {
            std.crypto.secureZero(u8, hash_b64);
            self.allocator.free(hash_b64);
        }

        return std.fmt.allocPrint(
            self.allocator,
            "$argon2id$v=19$m={d},t={d},p={d}${s}${s}",
            .{
                self.config.memory_cost,
                self.config.time_cost,
                self.config.parallelism,
                salt_b64,
                hash_b64,
            },
        );
    }

    /// Verify a password against a hash
    pub fn verify(self: *Self, password: []const u8, hash_str: []const u8) bool {
        // Parse the hash string
        const params = parseHashString(hash_str) orelse return false;

        // Decode salt from base64
        const salt = base64Decode(self.allocator, params.salt) catch return false;
        defer {
            std.crypto.secureZero(u8, salt);
            self.allocator.free(salt);
        }

        if (salt.len < MIN_SALT_LEN or salt.len > MAX_SALT_LEN) return false;

        // Decode expected hash
        const expected_hash = base64Decode(self.allocator, params.hash) catch return false;
        defer {
            std.crypto.secureZero(u8, expected_hash);
            self.allocator.free(expected_hash);
        }

        if (expected_hash.len < MIN_HASH_LEN or expected_hash.len > MAX_HASH_LEN) return false;

        // Compute hash with same parameters, full salt, and output length
        var computed_buf: [MAX_HASH_LEN]u8 = undefined;
        defer std.crypto.secureZero(u8, &computed_buf);
        const computed = computed_buf[0..expected_hash.len];
        std.crypto.pwhash.argon2.kdf(
            self.allocator,
            computed,
            password,
            salt,
            .{
                .t = params.t,
                .m = params.m,
                .p = params.p,
            },
            .argon2id,
            compat.io(),
        ) catch return false;

        // Constant-time comparison
        return constantTimeCompare(computed, expected_hash);
    }

    /// Check if a hash needs to be rehashed (parameters or output hash length changed)
    pub fn needsRehash(self: *Self, hash_str: []const u8) bool {
        const params = parseHashString(hash_str) orelse return true;
        if (params.t != self.config.time_cost or
            params.m != self.config.memory_cost or
            params.p != self.config.parallelism)
        {
            return true;
        }
        const decoded_hash = base64Decode(self.allocator, params.hash) catch return true;
        defer {
            std.crypto.secureZero(u8, decoded_hash);
            self.allocator.free(decoded_hash);
        }
        return decoded_hash.len != self.config.hash_length;
    }
};

const HashParams = struct {
    m: u32,
    t: u32,
    p: u8,
    salt: []const u8,
    hash: []const u8,
};

fn parseHashString(hash_str: []const u8) ?HashParams {
    // Format: $argon2id$v=19$m=65536,t=3,p=4$<salt>$<hash>
    if (!std.mem.startsWith(u8, hash_str, "$argon2id$")) return null;

    var parts = std.mem.splitScalar(u8, hash_str[1..], '$');

    const algo = parts.next() orelse return null;
    if (!std.mem.eql(u8, algo, "argon2id")) return null;

    const version = parts.next() orelse return null;
    if (!std.mem.eql(u8, version, "v=19")) return null;

    // Parse and strictly bound parameters to prevent OOM/CPU DoS from attacker hashes.
    const params_str = parts.next() orelse return null;
    var m: ?u32 = null;
    var t: ?u32 = null;
    var p: ?u8 = null;

    var param_iter = std.mem.splitScalar(u8, params_str, ',');
    while (param_iter.next()) |param| {
        if (std.mem.startsWith(u8, param, "m=")) {
            m = std.fmt.parseInt(u32, param[2..], 10) catch return null;
        } else if (std.mem.startsWith(u8, param, "t=")) {
            t = std.fmt.parseInt(u32, param[2..], 10) catch return null;
        } else if (std.mem.startsWith(u8, param, "p=")) {
            p = std.fmt.parseInt(u8, param[2..], 10) catch return null;
        } else {
            return null;
        }
    }

    const m_val = m orelse return null;
    const t_val = t orelse return null;
    const p_val = p orelse return null;
    // Enforce Argon2id RFC bounds and upper DoS caps using shared validation constants.
    if (!Hash.areParamsValid(m_val, t_val, p_val)) return null;

    // Get salt
    const salt = parts.next() orelse return null;
    if (salt.len == 0 or salt.len > 128) return null;

    // Get hash
    const hash = parts.next() orelse return null;
    if (hash.len == 0 or hash.len > 256) return null;

    // Reject trailing extra segments
    if (parts.next() != null) return null;

    return HashParams{
        .m = m_val,
        .t = t_val,
        .p = p_val,
        .salt = salt,
        .hash = hash,
    };
}

fn base64Encode(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const encoded_len = std.base64.standard.Encoder.calcSize(data.len);
    const encoded = try allocator.alloc(u8, encoded_len);
    _ = std.base64.standard.Encoder.encode(encoded, data);
    return encoded;
}

fn base64Decode(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data) catch return error.InvalidBase64;
    const decoded = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(decoded);
    std.base64.standard.Decoder.decode(decoded, data) catch return error.InvalidBase64;
    return decoded;
}

pub fn constantTimeCompare(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a.len == 0) return true;
    if (a.len == 32) {
        return std.crypto.timing_safe.eql([32]u8, a[0..32].*, b[0..32].*);
    }
    if (a.len == 64) {
        return std.crypto.timing_safe.eql([64]u8, a[0..64].*, b[0..64].*);
    }
    return std.crypto.timing_safe.compare(u8, a, b, .big) == .eq;
}

/// Simple SHA256-based hash for non-password use cases
pub fn sha256(data: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &hash, .{});
    return hash;
}

/// Simple HMAC-SHA256
pub fn hmacSha256(key: []const u8, data: []const u8) [32]u8 {
    var mac: [32]u8 = undefined;
    var hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(key);
    hmac.update(data);
    hmac.final(&mac);
    return mac;
}

// Tests
test "hash and verify" {
    const allocator = std.testing.allocator;

    var hasher = Hash.init(allocator, .{
        .time_cost = 1, // Low for testing
        .memory_cost = 4096, // Low for testing
        .parallelism = 1,
    });

    // Hash password
    const hash_result = try hasher.make("my-password");
    defer allocator.free(hash_result);

    // Verify correct password
    try std.testing.expect(hasher.verify("my-password", hash_result));

    // Verify wrong password
    try std.testing.expect(!hasher.verify("wrong-password", hash_result));
}

test "needs rehash" {
    const allocator = std.testing.allocator;

    var hasher = Hash.init(allocator, .{
        .time_cost = 1,
        .memory_cost = 4096,
        .parallelism = 1,
    });

    const hash_result = try hasher.make("password");
    defer allocator.free(hash_result);

    // Same parameters - no rehash needed
    try std.testing.expect(!hasher.needsRehash(hash_result));

    // Change parameters
    hasher.config.time_cost = 2;
    try std.testing.expect(hasher.needsRehash(hash_result));
}

test "sha256" {
    const hash_result = sha256("hello");
    try std.testing.expectEqual(@as(usize, 32), hash_result.len);
}

test "hmac sha256" {
    const mac = hmacSha256("key", "data");
    try std.testing.expectEqual(@as(usize, 32), mac.len);
}
