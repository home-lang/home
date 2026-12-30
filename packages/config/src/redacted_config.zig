//! Secret-safe `Redacted(T)` wrapper and multi-layer accumulated config error
//! collector (RFC 0003 Wave 2).
//!
//! Ensures API keys, passwords, and tokens never accidentally appear in
//! formatted logs or validation diagnostics, while reporting every invalid or
//! missing setting across all config layers in a single pass.

const std = @import("std");

pub const REDACTED_LITERAL: []const u8 = "[REDACTED]";

/// Wrapper that prevents accidental printing/logging of secret values.
/// Callers must invoke `.expose()` explicitly where the raw secret is needed.
pub fn Redacted(comptime T: type) type {
    return struct {
        const Self = @This();
        secret_inner: T,

        pub fn init(value: T) Self {
            return .{ .secret_inner = value };
        }

        /// Explicitly unwrap the secret value at the exact point of use.
        pub fn expose(self: Self) T {
            return self.secret_inner;
        }

        /// Safe display string for logs, diagnostics, and debug views.
        pub fn redactedText(_: Self) []const u8 {
            return REDACTED_LITERAL;
        }

        /// Custom `std.fmt` formatter — ALWAYS emits `[REDACTED]`.
        pub fn format(_: Self, writer: anytype) !void {
            try writer.writeAll(REDACTED_LITERAL);
        }
    };
}

pub const ConfigLayer = enum {
    defaults,
    file,
    env,
    cli,

    pub fn name(self: ConfigLayer) []const u8 {
        return switch (self) {
            .defaults => "defaults",
            .file => "file",
            .env => "env",
            .cli => "cli",
        };
    }
};

pub const ConfigIssue = struct {
    layer: ConfigLayer,
    key: []u8,
    message: []u8,

    pub fn deinit(self: *ConfigIssue, allocator: std.mem.Allocator) void {
        allocator.free(self.key);
        allocator.free(self.message);
    }
};

/// Accumulates validation issues across defaults -> file -> env -> CLI layers
/// so users fix every config problem in one run instead of whack-a-mole.
pub const ConfigErrorCollector = struct {
    allocator: std.mem.Allocator,
    issues: std.ArrayList(ConfigIssue) = .empty,

    pub fn init(allocator: std.mem.Allocator) ConfigErrorCollector {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ConfigErrorCollector) void {
        for (self.issues.items) |*issue| issue.deinit(self.allocator);
        self.issues.deinit(self.allocator);
    }

    pub fn add(
        self: *ConfigErrorCollector,
        layer: ConfigLayer,
        key: []const u8,
        message: []const u8,
    ) !void {
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const msg_copy = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(msg_copy);
        try self.issues.append(self.allocator, .{
            .layer = layer,
            .key = key_copy,
            .message = msg_copy,
        });
    }

    /// Add an error for a secret field without ever interpolating its raw value.
    pub fn addSecretIssue(
        self: *ConfigErrorCollector,
        layer: ConfigLayer,
        key: []const u8,
        reason: []const u8,
    ) !void {
        const msg = try std.fmt.allocPrint(self.allocator, "{s} (value: {s})", .{ reason, REDACTED_LITERAL });
        defer self.allocator.free(msg);
        try self.add(layer, key, msg);
    }

    pub fn hasErrors(self: *const ConfigErrorCollector) bool {
        return self.issues.items.len > 0;
    }

    pub fn formatReportAlloc(self: *const ConfigErrorCollector, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.issues.items) |issue| {
            const line = try std.fmt.allocPrint(
                allocator,
                "[{s}] {s}: {s}\n",
                .{ issue.layer.name(), issue.key, issue.message },
            );
            defer allocator.free(line);
            try out.appendSlice(allocator, line);
        }
        return out.toOwnedSlice(allocator);
    }
};

test "redacted_config: never leaks secret text in format or accumulated reports" {
    const alloc = std.testing.allocator;
    const raw_secret = "sk-live-super-secret-9999";
    const token = Redacted([]const u8).init(raw_secret);

    try std.testing.expectEqualStrings(raw_secret, token.expose());
    try std.testing.expectEqualStrings("[REDACTED]", token.redactedText());

    const formatted = try std.fmt.allocPrint(alloc, "api_key={f}", .{token});
    defer alloc.free(formatted);
    try std.testing.expectEqualStrings("api_key=[REDACTED]", formatted);
    try std.testing.expect(std.mem.indexOf(u8, formatted, raw_secret) == null);

    var errs = ConfigErrorCollector.init(alloc);
    defer errs.deinit();

    try errs.add(.file, "server.port", "must be between 1 and 65535");
    try errs.addSecretIssue(.env, "API_TOKEN", "must be at least 32 characters");
    try errs.add(.cli, "--workers", "must be >= 1");

    try std.testing.expect(errs.hasErrors());
    try std.testing.expectEqual(@as(usize, 3), errs.issues.items.len);

    const report = try errs.formatReportAlloc(alloc);
    defer alloc.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "[file] server.port") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "[env] API_TOKEN: must be at least 32 characters (value: [REDACTED])") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "[cli] --workers") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, raw_secret) == null);
}
