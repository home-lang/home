const std = @import("std");
const session = @import("../session.zig");
const compat = @import("../compat.zig");

/// Cookie-based session driver (encrypted client-side sessions)
/// Note: This stores session data in cookies, encrypted with a secret key
pub const CookieDriver = struct {
    allocator: std.mem.Allocator,
    secret_key: [32]u8,
    pending_data: ?[]const u8, // Data to be written to cookie

    const Self = @This();

    pub const min_secret_key_len: usize = 32;
    pub const max_cookie_encoded_bytes: usize = 8192;

    pub fn init(allocator: std.mem.Allocator, secret_key: []const u8) !*Self {
        if (secret_key.len < min_secret_key_len) return error.WeakSecretKey;

        const self = try allocator.create(Self);

        // Derive 32-byte AEAD key using HKDF-SHA256
        const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
        var prk = Hkdf.extract("home-session-cookie-v1", secret_key);
        defer std.crypto.secureZero(u8, &prk);
        var key: [32]u8 = undefined;
        Hkdf.expand(&key, "cookie-aead-key", prk);

        self.* = .{
            .allocator = allocator,
            .secret_key = key,
            .pending_data = null,
        };
        std.crypto.secureZero(u8, &key);
        return self;
    }

    pub fn deinit(self: *Self) void {
        if (self.pending_data) |data| {
            self.allocator.free(data);
        }
        std.crypto.secureZero(u8, &self.secret_key);
        self.allocator.destroy(self);
    }

    pub fn driver(self: *Self) session.SessionDriver {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Get the encrypted cookie value to send to client
    pub fn getCookieValue(self: *Self) ?[]const u8 {
        return self.pending_data;
    }

    /// Set cookie data received from client
    pub fn setCookieData(self: *Self, data: []const u8) !void {
        const duped = try self.allocator.dupe(u8, data);
        if (self.pending_data) |old| {
            self.allocator.free(old);
        }
        self.pending_data = duped;
    }

    fn appendEscapedField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
        for (s) |c| {
            switch (c) {
                '\\' => try out.appendSlice(allocator, "\\\\"),
                '\n' => try out.appendSlice(allocator, "\\n"),
                '\r' => try out.appendSlice(allocator, "\\r"),
                '=' => try out.appendSlice(allocator, "\\e"),
                else => try out.append(allocator, c),
            }
        }
    }

    fn unescapeField(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
                switch (s[i]) {
                    '\\' => try out.append(allocator, '\\'),
                    'n' => try out.append(allocator, '\n'),
                    'r' => try out.append(allocator, '\r'),
                    'e' => try out.append(allocator, '='),
                    else => try out.append(allocator, s[i]),
                }
            } else {
                try out.append(allocator, s[i]);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    const AAD_PREFIX = "home-session-cookie-v1:";

    fn buildAad(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ AAD_PREFIX, id });
    }

    fn read(ptr: *anyopaque, id: []const u8) anyerror!?session.SessionData {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const encrypted = self.pending_data orelse return null;
        if (encrypted.len == 0 or encrypted.len > max_cookie_encoded_bytes) return null;

        // Decode base64
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(encrypted) catch return null;
        const decoded = try self.allocator.alloc(u8, decoded_len);
        defer self.allocator.free(decoded);

        std.base64.standard.Decoder.decode(decoded, encrypted) catch return null;

        if (decoded.len < 12 + 16) return null; // nonce + tag minimum

        // Decrypt (using ChaCha20-Poly1305 with version + session ID AAD binding)
        const nonce: [12]u8 = decoded[0..12].*;
        const tag: [16]u8 = decoded[decoded.len - 16 ..][0..16].*;
        const ciphertext = decoded[12 .. decoded.len - 16];

        const aad = try buildAad(self.allocator, id);
        defer self.allocator.free(aad);

        const plaintext = try self.allocator.alloc(u8, ciphertext.len);
        defer {
            std.crypto.secureZero(u8, plaintext);
            self.allocator.free(plaintext);
        }

        std.crypto.aead.chacha_poly.ChaCha20Poly1305.decrypt(
            plaintext,
            ciphertext,
            tag,
            aad,
            nonce,
            self.secret_key,
        ) catch return null;

        // Parse session data using unambiguous metadata (`m:`) and data (`d:`) prefixes.
        var data = session.SessionData.init(self.allocator);
        errdefer data.deinit();

        var lines = std.mem.splitScalar(u8, plaintext, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;

            if (std.mem.startsWith(u8, line, "m:created_at=")) {
                data.created_at = std.fmt.parseInt(i64, line["m:created_at=".len..], 10) catch 0;
                continue;
            }
            if (std.mem.startsWith(u8, line, "m:last_activity=")) {
                data.last_activity = std.fmt.parseInt(i64, line["m:last_activity=".len..], 10) catch 0;
                continue;
            }
            if (!std.mem.startsWith(u8, line, "d:")) continue;

            const payload = line[2..];
            const eq_pos = std.mem.indexOf(u8, payload, "=") orelse continue;
            const key = payload[0..eq_pos];
            const rest = payload[eq_pos + 1 ..];

            const colon_pos = std.mem.indexOf(u8, rest, ":") orelse continue;
            const type_str = rest[0..colon_pos];
            const value_str = rest[colon_pos + 1 ..];

            const key_copy = try unescapeField(self.allocator, key);
            errdefer self.allocator.free(key_copy);

            const value: session.SessionData.Value = if (std.mem.eql(u8, type_str, "s")) blk: {
                break :blk .{ .string = try unescapeField(self.allocator, value_str) };
            } else if (std.mem.eql(u8, type_str, "i")) blk: {
                break :blk .{ .int = std.fmt.parseInt(i64, value_str, 10) catch 0 };
            } else if (std.mem.eql(u8, type_str, "b")) blk: {
                break :blk .{ .bool = std.mem.eql(u8, value_str, "true") };
            } else if (std.mem.eql(u8, type_str, "f")) blk: {
                break :blk .{ .float = std.fmt.parseFloat(f64, value_str) catch 0.0 };
            } else blk: {
                break :blk .null;
            };
            errdefer if (value == .string) self.allocator.free(value.string);

            // Free any displaced entry on duplicate keys without leaking
            try data.data.ensureUnusedCapacity(1);
            if (data.data.fetchRemove(key_copy)) |old| {
                self.allocator.free(old.key);
                if (old.value == .string) {
                    self.allocator.free(old.value.string);
                }
            }
            data.data.putAssumeCapacity(key_copy, value);
        }

        return data;
    }

    fn write(ptr: *anyopaque, id: []const u8, data: session.SessionData) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        // Serialize session data dynamically with unambiguous `m:` / `d:` prefixes
        // and escaping to prevent namespace collisions and newline injection.
        var plaintext_list = std.ArrayList(u8).empty;
        defer {
            std.crypto.secureZero(u8, plaintext_list.items);
            plaintext_list.deinit(self.allocator);
        }

        try plaintext_list.print(self.allocator, "m:created_at={d}\nm:last_activity={d}\n", .{ data.created_at, data.last_activity });

        var iter = data.data.iterator();
        while (iter.next()) |entry| {
            try plaintext_list.appendSlice(self.allocator, "d:");
            try appendEscapedField(self.allocator, &plaintext_list, entry.key_ptr.*);
            switch (entry.value_ptr.*) {
                .string => |s| {
                    try plaintext_list.appendSlice(self.allocator, "=s:");
                    try appendEscapedField(self.allocator, &plaintext_list, s);
                    try plaintext_list.append(self.allocator, '\n');
                },
                .int => |i| try plaintext_list.print(self.allocator, "=i:{d}\n", .{i}),
                .bool => |b| try plaintext_list.print(self.allocator, "=b:{s}\n", .{if (b) "true" else "false"}),
                .float => |f| try plaintext_list.print(self.allocator, "=f:{d}\n", .{f}),
                .null => try plaintext_list.appendSlice(self.allocator, "=n:\n"),
            }
        }

        const plaintext = plaintext_list.items;

        // Encrypt with version + session ID AAD binding
        const aad = try buildAad(self.allocator, id);
        defer self.allocator.free(aad);

        var nonce: [12]u8 = undefined;
        try compat.randomSecure(&nonce);

        const ciphertext = try self.allocator.alloc(u8, plaintext.len);
        defer self.allocator.free(ciphertext);

        var tag: [16]u8 = undefined;

        std.crypto.aead.chacha_poly.ChaCha20Poly1305.encrypt(
            ciphertext,
            &tag,
            plaintext,
            aad,
            nonce,
            self.secret_key,
        );

        // Combine: nonce + ciphertext + tag
        const total_len = 12 + ciphertext.len + 16;
        var combined = try self.allocator.alloc(u8, total_len);
        defer self.allocator.free(combined);

        @memcpy(combined[0..12], &nonce);
        @memcpy(combined[12 .. 12 + ciphertext.len], ciphertext);
        @memcpy(combined[12 + ciphertext.len ..], &tag);

        // Base64 encode
        const encoded_len = std.base64.standard.Encoder.calcSize(total_len);
        const encoded = try self.allocator.alloc(u8, encoded_len);

        _ = std.base64.standard.Encoder.encode(encoded, combined);

        // Store for cookie
        if (self.pending_data) |old| {
            self.allocator.free(old);
        }
        self.pending_data = encoded;
    }

    fn destroy(ptr: *anyopaque, id: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        _ = id;

        if (self.pending_data) |old| {
            self.allocator.free(old);
        }
        self.pending_data = null;
    }

    fn gc(ptr: *anyopaque, max_lifetime: i64) anyerror!void {
        _ = ptr;
        _ = max_lifetime;
        // Cookie sessions don't need GC - they expire on the client
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = session.SessionDriver.VTable{
        .read = read,
        .write = write,
        .destroy = destroy,
        .gc = gc,
        .deinit = deinitFn,
    };
};

// Tests
test "cookie driver encryption" {
    const allocator = std.testing.allocator;

    const drv = try CookieDriver.init(allocator, "my-secret-key-for-testing-32-bytes!!");
    defer drv.deinit();

    var d = drv.driver();

    // Create session data
    var data = session.SessionData.init(allocator);
    const key = try allocator.dupe(u8, "user_id");
    try data.data.put(key, .{ .int = 123 });

    // Write (encrypt)
    try d.write("ignored", data);
    data.deinit();

    // Verify we have encrypted data
    const cookie_value = drv.getCookieValue();
    try std.testing.expect(cookie_value != null);
    try std.testing.expect(cookie_value.?.len > 0);

    // Read back (decrypt)
    const read_data = try d.read("ignored");
    try std.testing.expect(read_data != null);

    var rd = read_data.?;
    defer rd.deinit();

    const value = rd.data.get("user_id");
    try std.testing.expect(value != null);
    try std.testing.expectEqual(@as(i64, 123), value.?.asInt().?);

    const tampered = try allocator.dupe(u8, cookie_value.?);
    defer allocator.free(tampered);
    const tamper_index = tampered.len / 2;
    tampered[tamper_index] = if (tampered[tamper_index] == 'A') 'B' else 'A';
    try drv.setCookieData(tampered);
    try std.testing.expect((try d.read("ignored")) == null);
}
