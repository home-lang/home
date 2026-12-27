const std = @import("std");
const hash = @import("hash.zig");
const compat = @import("compat.zig");

/// Helper to get current timestamp
fn getTimestamp() i64 {
    return compat.timestamp();
}

/// JWT Token structure
pub const Token = struct {
    header: Header,
    payload: Payload,
    signature: []const u8,

    pub const Header = struct {
        alg: Algorithm = .HS256,
        typ: []const u8 = "JWT",
    };

    pub const Payload = struct {
        // Standard claims
        iss: ?[]const u8 = null, // Issuer
        sub: ?[]const u8 = null, // Subject (usually user ID)
        aud: ?[]const u8 = null, // Audience
        exp: ?i64 = null, // Expiration time
        nbf: ?i64 = null, // Not before
        iat: ?i64 = null, // Issued at
        jti: ?[]const u8 = null, // JWT ID

        // Custom claims stored separately
        custom: ?std.StringHashMap([]const u8) = null,
    };

    pub const Algorithm = enum {
        HS256,
        HS384,
        HS512,

        pub fn toString(self: Algorithm) []const u8 {
            return switch (self) {
                .HS256 => "HS256",
                .HS384 => "HS384",
                .HS512 => "HS512",
            };
        }

        pub fn fromString(s: []const u8) ?Algorithm {
            if (std.mem.eql(u8, s, "HS256")) return .HS256;
            if (std.mem.eql(u8, s, "HS384")) return .HS384;
            if (std.mem.eql(u8, s, "HS512")) return .HS512;
            return null;
        }
    };
};

/// JWT Manager for creating and verifying tokens
pub const Jwt = struct {
    allocator: std.mem.Allocator,
    secret: []const u8,
    issuer: ?[]const u8,
    default_ttl: i64, // seconds

    const Self = @This();

    pub const Config = struct {
        secret: []const u8,
        issuer: ?[]const u8 = null,
        default_ttl: i64 = 3600, // 1 hour
    };

    pub const MIN_SECRET_LEN: usize = 32;

    pub fn init(allocator: std.mem.Allocator, config: Config) Self {
        return .{
            .allocator = allocator,
            .secret = config.secret,
            .issuer = config.issuer,
            .default_ttl = config.default_ttl,
        };
    }

    pub fn initChecked(allocator: std.mem.Allocator, config: Config) !Self {
        if (config.secret.len < MIN_SECRET_LEN) return error.WeakSecret;
        if (config.default_ttl <= 0) return error.InvalidTtl;
        return init(allocator, config);
    }

    pub const MAX_TOKEN_LEN: usize = 16 * 1024;

    fn signPartsStack(self: *const Self, header_b64: []const u8, payload_b64: []const u8, out_b64: *[43]u8) []const u8 {
        var mac = std.crypto.auth.hmac.sha2.HmacSha256.init(self.secret);
        mac.update(header_b64);
        mac.update(".");
        mac.update(payload_b64);
        var digest: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &digest);
        mac.final(&digest);
        return std.base64.url_safe_no_pad.Encoder.encode(out_b64, &digest);
    }

    /// Create a JWT token for a subject (usually user ID)
    pub fn create(self: *Self, subject: []const u8) ![]const u8 {
        return self.createWithClaims(subject, null);
    }

    /// Create a JWT token with custom claims
    pub fn createWithClaims(self: *Self, subject: []const u8, custom_claims: ?std.StringHashMap([]const u8)) ![]const u8 {
        if (self.secret.len < MIN_SECRET_LEN) return error.WeakSecret;
        if (self.default_ttl <= 0) return error.InvalidTtl;
        const now = getTimestamp();
        const exp = std.math.add(i64, now, self.default_ttl) catch return error.ExpirationOverflow;

        // Build header JSON
        const header_json = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}";

        // Build payload JSON dynamically with full JSON escaping to prevent
        // claim injection and fixed-buffer overflow panics.
        var payload_list = std.ArrayList(u8).empty;
        defer payload_list.deinit(self.allocator);

        try payload_list.appendSlice(self.allocator, "{\"sub\":");
        try appendJsonEscapedString(self.allocator, &payload_list, subject);
        try payload_list.print(self.allocator, ",\"iat\":{d},\"exp\":{d}", .{ now, exp });

        // Issuer
        if (self.issuer) |iss| {
            try payload_list.appendSlice(self.allocator, ",\"iss\":");
            try appendJsonEscapedString(self.allocator, &payload_list, iss);
        }

        // Custom claims (reject reserved RFC 7519 registered claim overrides)
        if (custom_claims) |claims| {
            var iter = claims.iterator();
            while (iter.next()) |entry| {
                const k = entry.key_ptr.*;
                if (std.mem.eql(u8, k, "sub") or std.mem.eql(u8, k, "iat") or
                    std.mem.eql(u8, k, "exp") or std.mem.eql(u8, k, "iss") or
                    std.mem.eql(u8, k, "nbf") or std.mem.eql(u8, k, "aud") or
                    std.mem.eql(u8, k, "jti")) continue;
                try payload_list.append(self.allocator, ',');
                try appendJsonEscapedString(self.allocator, &payload_list, k);
                try payload_list.append(self.allocator, ':');
                try appendJsonEscapedString(self.allocator, &payload_list, entry.value_ptr.*);
            }
        }

        try payload_list.append(self.allocator, '}');
        const payload_json = payload_list.items;

        // Base64url encode header and payload
        const header_b64 = try base64UrlEncode(self.allocator, header_json);
        defer self.allocator.free(header_b64);

        const payload_b64 = try base64UrlEncode(self.allocator, payload_json);
        defer self.allocator.free(payload_b64);

        // Stream HMAC-SHA256 directly without allocating an intermediate signing_input buffer
        var sig_buf: [43]u8 = undefined;
        const signature = self.signPartsStack(header_b64, payload_b64, &sig_buf);

        // Combine into final token
        return std.fmt.allocPrint(self.allocator, "{s}.{s}.{s}", .{ header_b64, payload_b64, signature });
    }

    /// Verify and decode a JWT token
    pub fn verify(self: *Self, token: []const u8) !VerifyResult {
        if (self.secret.len < MIN_SECRET_LEN) return error.WeakSecret;
        if (token.len == 0 or token.len > MAX_TOKEN_LEN) return error.InvalidToken;

        // Split token into parts
        var parts = std.mem.splitScalar(u8, token, '.');

        const header_b64 = parts.next() orelse return error.InvalidToken;
        const payload_b64 = parts.next() orelse return error.InvalidToken;
        const signature_b64 = parts.next() orelse return error.InvalidToken;

        // Verify no extra parts
        if (parts.next() != null) return error.InvalidToken;

        // Verify signature first (constant time, zero heap allocation)
        var expected_sig_buf: [43]u8 = undefined;
        const expected_sig = self.signPartsStack(header_b64, payload_b64, &expected_sig_buf);

        if (!hash.constantTimeCompare(signature_b64, expected_sig)) {
            return error.InvalidSignature;
        }

        // Decode and validate header algorithm (`alg` must be strictly "HS256"; reject RFC 7515 `crit`).
        const header_json = try base64UrlDecode(self.allocator, header_b64);
        defer self.allocator.free(header_json);
        var parsed_header = std.json.parseFromSlice(std.json.Value, self.allocator, header_json, .{}) catch return error.InvalidToken;
        defer parsed_header.deinit();
        if (parsed_header.value != .object) return error.InvalidToken;
        if (parsed_header.value.object.get("crit") != null) return error.InvalidToken;
        const alg_val = parsed_header.value.object.get("alg") orelse return error.InvalidToken;
        if (alg_val != .string or !std.mem.eql(u8, alg_val.string, "HS256")) {
            return error.InvalidToken;
        }

        // Decode and strictly parse payload JSON
        const payload_json = try base64UrlDecode(self.allocator, payload_b64);
        defer self.allocator.free(payload_json);
        var parsed_payload = std.json.parseFromSlice(std.json.Value, self.allocator, payload_json, .{}) catch return error.InvalidToken;
        defer parsed_payload.deinit();
        if (parsed_payload.value != .object) return error.InvalidToken;
        const obj = parsed_payload.value.object;

        const now = getTimestamp();

        // Enforce issuer match when configured
        if (self.issuer) |expected_iss| {
            const iss_val = obj.get("iss") orelse return error.InvalidToken;
            if (iss_val != .string or !std.mem.eql(u8, iss_val.string, expected_iss)) {
                return error.InvalidToken;
            }
        }

        // Enforce not-before (`nbf`) when present
        if (obj.get("nbf")) |nbf_val| {
            const nbf: i64 = switch (nbf_val) {
                .integer => |v| v,
                else => return error.InvalidToken,
            };
            if (now < nbf) return error.InvalidToken;
        }

        // Require and enforce expiration (`exp`); RFC 7519 §4.1.4 rejects now >= exp
        const exp_val = obj.get("exp") orelse return error.TokenExpired;
        const exp: i64 = switch (exp_val) {
            .integer => |v| v,
            else => return error.InvalidToken,
        };
        if (exp <= now) {
            return error.TokenExpired;
        }

        var result = VerifyResult{
            .valid = true,
            .subject = null,
            .expires_at = exp,
            .issued_at = null,
        };
        errdefer if (result.subject) |s| self.allocator.free(s);

        if (obj.get("sub")) |sub_val| {
            if (sub_val != .string) return error.InvalidToken;
            result.subject = try self.allocator.dupe(u8, sub_val.string);
        }

        if (obj.get("iat")) |iat_val| {
            if (iat_val != .integer) return error.InvalidToken;
            result.issued_at = iat_val.integer;
        }

        return result;
    }

    /// Refresh a token (create new one with same subject)
    pub fn refresh(self: *Self, token: []const u8) ![]const u8 {
        const result = try self.verify(token);
        defer if (result.subject) |s| self.allocator.free(s);

        if (result.subject) |subject| {
            return self.create(subject);
        }
        return error.InvalidToken;
    }

    fn sign(self: *Self, data: []const u8) ![]const u8 {
        if (self.secret.len < MIN_SECRET_LEN) return error.WeakSecret;
        var mac: [32]u8 = undefined;
        var hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(self.secret);
        hmac.update(data);
        hmac.final(&mac);

        return base64UrlEncode(self.allocator, &mac);
    }
};

pub const VerifyResult = struct {
    valid: bool,
    subject: ?[]const u8,
    expires_at: ?i64,
    issued_at: ?i64,
};

/// Base64url encode (no padding)
fn base64UrlEncode(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    const encoded_len = std.base64.url_safe_no_pad.Encoder.calcSize(data.len);
    const encoded = try allocator.alloc(u8, encoded_len);

    _ = std.base64.url_safe_no_pad.Encoder.encode(encoded, data);
    return encoded;
}

/// Base64url decode
fn base64UrlDecode(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    const decoded_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(data) catch return error.InvalidEncoding;
    const decoded = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(decoded);

    std.base64.url_safe_no_pad.Decoder.decode(decoded, data) catch return error.InvalidEncoding;
    return decoded;
}

fn appendJsonEscapedString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
            else => if (c < 0x20) {
                try out.print(allocator, "\\u{x:0>4}", .{c});
            } else {
                try out.append(allocator, c);
            },
        }
    }
    try out.append(allocator, '"');
}

/// Extract a string value from simple JSON
fn extractJsonString(json: []const u8, key: []const u8) ?[]const u8 {
    // Key length is bounded to avoid bufPrint overflow on attacker-controlled input.
    if (key.len > 120) return null;

    // Look for "key":"value"
    var search_buf: [128]u8 = undefined;
    const search = std.fmt.bufPrint(&search_buf, "\"{s}\":\"", .{key}) catch return null;

    const start_pos = std.mem.indexOf(u8, json, search) orelse return null;
    const value_start = start_pos + search.len;
    if (value_start >= json.len) return null;

    const value_end = std.mem.indexOfScalarPos(u8, json, value_start, '"') orelse return null;

    return json[value_start..value_end];
}

/// Extract a number value from simple JSON
fn extractJsonNumber(json: []const u8, key: []const u8) ?i64 {
    if (key.len > 122) return null;

    // Look for "key":number
    var search_buf: [128]u8 = undefined;
    const search = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;

    const start_pos = std.mem.indexOf(u8, json, search) orelse return null;
    const value_start = start_pos + search.len;

    // Find end of number
    var value_end = value_start;
    while (value_end < json.len) : (value_end += 1) {
        const c = json[value_end];
        if (c != '-' and (c < '0' or c > '9')) break;
    }

    if (value_end == value_start) return null;

    return std.fmt.parseInt(i64, json[value_start..value_end], 10) catch null;
}

// Tests
test "jwt create and verify" {
    const allocator = std.testing.allocator;

    var jwt = Jwt.init(allocator, .{
        .secret = "super-secret-key-with-at-least-32-bytes!",
        .issuer = "test-app",
        .default_ttl = 3600,
    });

    // Create token
    const token = try jwt.create("user-123");
    defer allocator.free(token);

    // Verify it has three parts
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next(); // header
    _ = parts.next(); // payload
    _ = parts.next(); // signature
    try std.testing.expect(parts.next() == null);

    // Verify token
    const result = try jwt.verify(token);
    defer if (result.subject) |s| allocator.free(s);

    try std.testing.expect(result.valid);
    try std.testing.expectEqualStrings("user-123", result.subject.?);
    try std.testing.expect(result.expires_at != null);
}

test "jwt invalid signature" {
    const allocator = std.testing.allocator;

    var jwt = Jwt.init(allocator, .{
        .secret = "secret-1-padded-to-at-least-32-bytes-long",
    });

    var jwt2 = Jwt.init(allocator, .{
        .secret = "secret-2-padded-to-at-least-32-bytes-long",
    });

    const token = try jwt.create("user-123");
    defer allocator.free(token);

    // Should fail with different secret
    const result = jwt2.verify(token);
    try std.testing.expectError(error.InvalidSignature, result);
}

test "base64url encoding" {
    const allocator = std.testing.allocator;

    const original = "Hello, World!";
    const encoded = try base64UrlEncode(allocator, original);
    defer allocator.free(encoded);

    const decoded = try base64UrlDecode(allocator, encoded);
    defer allocator.free(decoded);

    try std.testing.expectEqualStrings(original, decoded);
}
