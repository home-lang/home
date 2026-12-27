const std = @import("std");
const aws = @import("aws.zig");

/// SNS message attributes
pub const MessageAttribute = struct {
    data_type: []const u8, // String, Number, Binary
    string_value: ?[]const u8 = null,
    binary_value: ?[]const u8 = null,
};

/// Publish result
pub const PublishResult = struct {
    message_id: []const u8,
    sequence_number: ?[]const u8 = null, // For FIFO topics
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PublishResult) void {
        self.allocator.free(self.message_id);
        if (self.sequence_number) |sn| self.allocator.free(sn);
    }
};

/// Topic attributes
pub const TopicAttributes = struct {
    topic_arn: []const u8,
    display_name: ?[]const u8 = null,
    delivery_policy: ?[]const u8 = null,
    effective_delivery_policy: ?[]const u8 = null,
    subscriptions_confirmed: u32 = 0,
    subscriptions_pending: u32 = 0,
    subscriptions_deleted: u32 = 0,

    pub fn deinit(self: *TopicAttributes, allocator: std.mem.Allocator) void {
        allocator.free(self.topic_arn);
        if (self.display_name) |d| allocator.free(d);
        if (self.delivery_policy) |d| allocator.free(d);
        if (self.effective_delivery_policy) |d| allocator.free(d);
    }
};

/// Subscription
pub const Subscription = struct {
    subscription_arn: []const u8,
    owner: []const u8,
    protocol: []const u8,
    endpoint: []const u8,
    topic_arn: []const u8,
};

/// SNS protocols
pub const Protocol = enum {
    http,
    https,
    email,
    email_json,
    sms,
    sqs,
    application,
    lambda,
    firehose,

    pub fn toString(self: Protocol) []const u8 {
        return switch (self) {
            .http => "http",
            .https => "https",
            .email => "email",
            .email_json => "email-json",
            .sms => "sms",
            .sqs => "sqs",
            .application => "application",
            .lambda => "lambda",
            .firehose => "firehose",
        };
    }
};

/// SNS client
pub const Client = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    config: aws.Config,
    signer: aws.Signer,

    const Self = @This();
    const SERVICE = "sns";

    pub fn init(io: std.Io, allocator: std.mem.Allocator, config: aws.Config) Self {
        return .{
            .io = io,
            .allocator = allocator,
            .config = config,
            .signer = aws.Signer.init(allocator, config.credentials, config.region.toString(), SERVICE),
        };
    }

    /// Publish a message to a topic
    pub fn publish(self: *Self, topic_arn: []const u8, message: []const u8) !PublishResult {
        return self.publishWithOptions(topic_arn, message, .{});
    }

    pub const PublishOptions = struct {
        subject: ?[]const u8 = null,
        message_structure: ?[]const u8 = null, // "json" for per-protocol messages
        message_attributes: ?std.StringHashMap(MessageAttribute) = null,
        message_group_id: ?[]const u8 = null, // For FIFO topics
        message_deduplication_id: ?[]const u8 = null,
    };

    pub fn publishWithOptions(
        self: *Self,
        topic_arn: []const u8,
        message: []const u8,
        options: PublishOptions,
    ) !PublishResult {
        _ = options;
        _ = message;
        _ = topic_arn;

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

    /// Publish to a phone number (SMS)
    pub fn publishSms(self: *Self, phone_number: []const u8, message: []const u8) !PublishResult {
        _ = self;
        _ = phone_number;
        _ = message;
        return error.NotImplemented;
    }

    /// Create a new topic
    pub fn createTopic(self: *Self, name: []const u8) ![]const u8 {
        _ = self;
        _ = name;
        return error.NotImplemented;
    }

    /// Delete a topic
    pub fn deleteTopic(self: *Self, topic_arn: []const u8) !void {
        _ = self;
        _ = topic_arn;
        return error.NotImplemented;
    }

    /// List all topics
    pub fn listTopics(_: *Self) ![][]const u8 {
        return error.NotImplemented;
    }

    /// Subscribe to a topic
    pub fn subscribe(
        self: *Self,
        topic_arn: []const u8,
        protocol: Protocol,
        endpoint: []const u8,
    ) ![]const u8 {
        _ = self;
        _ = endpoint;
        _ = protocol;
        _ = topic_arn;
        return error.NotImplemented;
    }

    /// Confirm a subscription
    pub fn confirmSubscription(
        self: *Self,
        topic_arn: []const u8,
        token: []const u8,
    ) ![]const u8 {
        _ = self;
        _ = token;
        _ = topic_arn;
        return error.NotImplemented;
    }

    /// Unsubscribe from a topic
    pub fn unsubscribe(self: *Self, subscription_arn: []const u8) !void {
        _ = self;
        _ = subscription_arn;
        return error.NotImplemented;
    }

    /// List subscriptions for a topic
    pub fn listSubscriptionsByTopic(_: *Self, _: []const u8) ![]Subscription {
        return error.NotImplemented;
    }

    /// Get topic attributes
    pub fn getTopicAttributes(self: *Self, topic_arn: []const u8) !TopicAttributes {
        _ = self;
        _ = topic_arn;
        return error.NotImplemented;
    }

    /// Set topic attributes
    pub fn setTopicAttributes(
        self: *Self,
        topic_arn: []const u8,
        attribute_name: []const u8,
        attribute_value: []const u8,
    ) !void {
        _ = self;
        _ = topic_arn;
        _ = attribute_name;
        _ = attribute_value;
        return error.NotImplemented;
    }

    /// Create a platform endpoint for push notifications
    pub fn createPlatformEndpoint(
        self: *Self,
        platform_application_arn: []const u8,
        token: []const u8,
    ) ![]const u8 {
        _ = self;
        _ = token;
        _ = platform_application_arn;
        return error.NotImplemented;
    }

    /// Delete a platform endpoint
    pub fn deleteEndpoint(self: *Self, endpoint_arn: []const u8) !void {
        _ = self;
        _ = endpoint_arn;
        return error.NotImplemented;
    }

    /// Publish to an endpoint (push notification)
    pub fn publishToEndpoint(
        self: *Self,
        endpoint_arn: []const u8,
        message: []const u8,
    ) !PublishResult {
        _ = self;
        _ = endpoint_arn;
        _ = message;
        return error.NotImplemented;
    }

    fn getHost(self: *Self, buf: *[128]u8) []const u8 {
        if (self.config.endpoint) |ep| return ep;
        return std.fmt.bufPrint(buf, "sns.{s}.amazonaws.com", .{self.config.region.toString()}) catch "sns.us-east-1.amazonaws.com";
    }
};

// Tests
test "sns client init" {
    const creds = aws.Credentials.init("key", "secret");
    const config = aws.Config.init(creds, .us_east_1);
    const allocator = std.testing.allocator;

    var client = Client.init(std.testing.io, allocator, config);
    _ = &client;
}

test "sns publish and create topic fail closed without live transport" {
    const creds = aws.Credentials.init("key", "secret");
    const config = aws.Config.init(creds, .us_east_1);
    const allocator = std.testing.allocator;

    var client = Client.init(std.testing.io, allocator, config);
    try std.testing.expectError(error.NotImplemented, client.publish("arn:aws:sns:us-east-1:123:test", "Hello"));
    try std.testing.expectError(error.NotImplemented, client.createTopic("my-topic"));
}
