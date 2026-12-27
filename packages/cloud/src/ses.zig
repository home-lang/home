const std = @import("std");
const aws = @import("aws.zig");

/// Email destination
pub const Destination = struct {
    to_addresses: []const []const u8 = &.{},
    cc_addresses: []const []const u8 = &.{},
    bcc_addresses: []const []const u8 = &.{},
};

/// Email message content
pub const Content = struct {
    data: []const u8,
    charset: []const u8 = "UTF-8",
};

/// Email body
pub const Body = struct {
    text: ?Content = null,
    html: ?Content = null,
};

/// Email message
pub const EmailMessage = struct {
    subject: Content,
    body: Body,
};

/// Send email result
pub const SendEmailResult = struct {
    message_id: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *SendEmailResult) void {
        self.allocator.free(self.message_id);
    }
};

/// Send raw email result
pub const SendRawEmailResult = struct {
    message_id: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *SendRawEmailResult) void {
        self.allocator.free(self.message_id);
    }
};

/// Template data for templated emails
pub const TemplateData = struct {
    template_name: []const u8,
    template_data: []const u8, // JSON string
};

/// SES client
pub const Client = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    config: aws.Config,
    signer: aws.Signer,

    const Self = @This();
    const SERVICE = "ses";

    pub fn init(io: std.Io, allocator: std.mem.Allocator, config: aws.Config) Self {
        return .{
            .io = io,
            .allocator = allocator,
            .config = config,
            .signer = aws.Signer.init(allocator, config.credentials, config.region.toString(), SERVICE),
        };
    }

    /// Send an email using SES
    pub fn sendEmail(
        self: *Self,
        source: []const u8,
        destination: Destination,
        message: EmailMessage,
    ) !SendEmailResult {
        _ = message;
        _ = destination;
        _ = source;

        const timestamp = std.Io.Clock.real.now(self.io).toSeconds();
        var host_buf: [128]u8 = undefined;
        const host = self.getHost(&host_buf);

        var signed = try self.signer.sign(
            "POST",
            "/",
            "",
            &[_][2][]const u8{
                .{ "Content-Type", "application/x-www-form-urlencoded" },
                .{ "Host", host },
            },
            "",
            timestamp,
        );
        defer signed.deinit();

        return error.NotImplemented;
    }

    /// Send a raw email (MIME format)
    pub fn sendRawEmail(self: *Self, raw_message: []const u8) !SendRawEmailResult {
        _ = self;
        _ = raw_message;
        return error.NotImplemented;
    }

    /// Send a templated email
    pub fn sendTemplatedEmail(
        self: *Self,
        source: []const u8,
        destination: Destination,
        template_data: TemplateData,
    ) !SendEmailResult {
        _ = self;
        _ = template_data;
        _ = destination;
        _ = source;
        return error.NotImplemented;
    }

    /// Send bulk templated emails
    pub fn sendBulkTemplatedEmail(
        _: *Self,
        _: []const u8,
        _: []const u8,
        _: []const struct { destination: Destination, replacement_data: []const u8 },
    ) ![]SendEmailResult {
        return error.NotImplemented;
    }

    /// Verify an email address
    pub fn verifyEmailIdentity(self: *Self, email_address: []const u8) !void {
        _ = self;
        _ = email_address;
        return error.NotImplemented;
    }

    /// Verify a domain
    pub fn verifyDomainIdentity(self: *Self, domain: []const u8) ![]const u8 {
        _ = self;
        _ = domain;
        return error.NotImplemented;
    }

    /// List verified identities
    pub fn listIdentities(_: *Self) ![][]const u8 {
        return error.NotImplemented;
    }

    /// Delete an identity
    pub fn deleteIdentity(self: *Self, identity: []const u8) !void {
        _ = self;
        _ = identity;
        return error.NotImplemented;
    }

    /// Get send quota
    pub fn getSendQuota(self: *Self) !SendQuota {
        _ = self;
        return error.NotImplemented;
    }

    /// Create an email template
    pub fn createTemplate(
        self: *Self,
        template_name: []const u8,
        subject_part: []const u8,
        html_part: ?[]const u8,
        text_part: ?[]const u8,
    ) !void {
        _ = self;
        _ = template_name;
        _ = subject_part;
        _ = html_part;
        _ = text_part;
        return error.NotImplemented;
    }

    /// Update an email template
    pub fn updateTemplate(
        self: *Self,
        template_name: []const u8,
        subject_part: []const u8,
        html_part: ?[]const u8,
        text_part: ?[]const u8,
    ) !void {
        _ = self;
        _ = template_name;
        _ = subject_part;
        _ = html_part;
        _ = text_part;
        return error.NotImplemented;
    }

    /// Delete an email template
    pub fn deleteTemplate(self: *Self, template_name: []const u8) !void {
        _ = self;
        _ = template_name;
        return error.NotImplemented;
    }

    fn getHost(self: *Self, buf: *[128]u8) []const u8 {
        if (self.config.endpoint) |ep| return ep;
        return std.fmt.bufPrint(buf, "email.{s}.amazonaws.com", .{self.config.region.toString()}) catch "email.us-east-1.amazonaws.com";
    }
};

/// Send quota information
pub const SendQuota = struct {
    max_24_hour_send: f64,
    max_send_rate: f64,
    sent_last_24_hours: f64,
};

// Tests
test "ses client init" {
    const creds = aws.Credentials.init("key", "secret");
    const config = aws.Config.init(creds, .us_east_1);
    const allocator = std.testing.allocator;

    var client = Client.init(std.testing.io, allocator, config);
    _ = &client;
}

test "ses send email fails closed without live transport" {
    const creds = aws.Credentials.init("key", "secret");
    const config = aws.Config.init(creds, .us_east_1);
    const allocator = std.testing.allocator;

    var client = Client.init(std.testing.io, allocator, config);

    try std.testing.expectError(error.NotImplemented, client.sendEmail(
        "sender@example.com",
        .{ .to_addresses = &[_][]const u8{"recipient@example.com"} },
        .{
            .subject = .{ .data = "Test Subject" },
            .body = .{ .text = .{ .data = "Hello World" } },
        },
    ));
}
