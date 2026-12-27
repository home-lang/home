const std = @import("std");
const notifications = @import("../notifications.zig");
const NotificationResult = notifications.NotificationResult;
const Recipient = notifications.Recipient;
const Attachment = notifications.Attachment;
const Priority = notifications.Priority;

/// Email driver types
pub const EmailDriverType = enum {
    sendgrid,
    mailgun,
    ses,
    smtp,
    postmark,
    mailtrap,
    resend,
    memory, // For testing
};

/// Email message structure
pub const EmailMessage = struct {
    to: []const Recipient,
    from: Recipient,
    subject: []const u8,
    html: ?[]const u8 = null,
    text: ?[]const u8 = null,
    cc: ?[]const Recipient = null,
    bcc: ?[]const Recipient = null,
    reply_to: ?Recipient = null,
    attachments: ?[]const Attachment = null,
    headers: ?std.StringHashMap([]const u8) = null,
    template_id: ?[]const u8 = null,
    template_data: ?std.StringHashMap([]const u8) = null,
    priority: Priority = .normal,
    tags: ?[]const []const u8 = null,

    pub fn init(to: []const Recipient, from: Recipient, subject: []const u8) EmailMessage {
        return .{
            .to = to,
            .from = from,
            .subject = subject,
        };
    }

    pub fn withHtml(self: EmailMessage, html: []const u8) EmailMessage {
        var msg = self;
        msg.html = html;
        return msg;
    }

    pub fn withText(self: EmailMessage, text: []const u8) EmailMessage {
        var msg = self;
        msg.text = text;
        return msg;
    }

    pub fn withTemplate(self: EmailMessage, template_id: []const u8) EmailMessage {
        var msg = self;
        msg.template_id = template_id;
        return msg;
    }
};

/// Email driver configuration
pub const EmailConfig = struct {
    driver_type: EmailDriverType,
    api_key: ?[]const u8 = null,
    api_secret: ?[]const u8 = null,
    domain: ?[]const u8 = null,
    region: ?[]const u8 = null,
    host: ?[]const u8 = null,
    port: u16 = 587,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    use_tls: bool = true,
    timeout_ms: u32 = 30000,
    max_retries: u32 = 3,

    pub fn sendgrid(api_key: []const u8) EmailConfig {
        return .{
            .driver_type = .sendgrid,
            .api_key = api_key,
        };
    }

    pub fn mailgun(api_key: []const u8, domain: []const u8) EmailConfig {
        return .{
            .driver_type = .mailgun,
            .api_key = api_key,
            .domain = domain,
        };
    }

    pub fn ses(access_key: []const u8, secret_key: []const u8, region: []const u8) EmailConfig {
        return .{
            .driver_type = .ses,
            .api_key = access_key,
            .api_secret = secret_key,
            .region = region,
        };
    }

    pub fn smtp(host: []const u8, port: u16, username: ?[]const u8, password: ?[]const u8) EmailConfig {
        return .{
            .driver_type = .smtp,
            .host = host,
            .port = port,
            .username = username,
            .password = password,
        };
    }

    pub fn postmark(api_key: []const u8) EmailConfig {
        return .{
            .driver_type = .postmark,
            .api_key = api_key,
        };
    }

    pub fn mailtrap(api_key: []const u8) EmailConfig {
        return .{
            .driver_type = .mailtrap,
            .api_key = api_key,
        };
    }

    pub fn resend(api_key: []const u8) EmailConfig {
        return .{
            .driver_type = .resend,
            .api_key = api_key,
        };
    }

    pub fn memory() EmailConfig {
        return .{
            .driver_type = .memory,
        };
    }
};

/// Email driver interface
pub const EmailDriver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    wrapper_allocator: ?std.mem.Allocator = null,

    pub const VTable = struct {
        send: *const fn (ptr: *anyopaque, message: EmailMessage) NotificationResult,
        sendBatch: *const fn (ptr: *anyopaque, messages: []const EmailMessage) std.mem.Allocator.Error![]NotificationResult,
        deinit: *const fn (ptr: *anyopaque) void,
        getDriverName: *const fn () []const u8,
    };

    pub fn send(self: *EmailDriver, message: EmailMessage) NotificationResult {
        return self.vtable.send(self.ptr, message);
    }

    pub fn sendBatch(self: *EmailDriver, messages: []const EmailMessage) std.mem.Allocator.Error![]NotificationResult {
        return self.vtable.sendBatch(self.ptr, messages);
    }

    pub fn deinit(self: *EmailDriver) void {
        const wrapper_alloc = self.wrapper_allocator;
        self.vtable.deinit(self.ptr);
        if (wrapper_alloc) |alloc| {
            alloc.destroy(self);
        }
    }

    pub fn getDriverName(self: *EmailDriver) []const u8 {
        return self.vtable.getDriverName();
    }
};

/// SendGrid email driver implementation
pub const SendGridDriver = struct {
    allocator: std.mem.Allocator,
    config: EmailConfig,
    sent_count: usize = 0,
    owned_strings: std.ArrayList([]u8) = .empty,

    const Self = @This();
    const SENDGRID_API_URL = "https://api.sendgrid.com/v3/mail/send";

    pub fn init(allocator: std.mem.Allocator, config: EmailConfig) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
            .owned_strings = .empty,
        };
        return self;
    }

    fn storeOwnedString(self: *Self, s: []const u8) ?[]const u8 {
        return notifications.storeBoundedString(self.allocator, &self.owned_strings, s);
    }

    pub fn driver(self: *Self) EmailDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .send = send,
                .sendBatch = sendBatch,
                .deinit = deinit,
                .getDriverName = getDriverName,
            },
        };
    }

    fn send(ptr: *anyopaque, message: EmailMessage) NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));

        // Build SendGrid API request body
        const json_body = buildSendGridPayload(self.allocator, message) catch |err| {
            return NotificationResult.err("sendgrid", @errorName(err));
        };
        defer self.allocator.free(json_body);

        const api_key = self.config.api_key orelse {
            return NotificationResult.err("sendgrid", "API key not configured");
        };
        if (!notifications.isValidHeaderValue(api_key)) {
            return NotificationResult.err("sendgrid", "Invalid API key");
        }

        // Prepare authorization header
        var auth_buf: [512]u8 = undefined;
        defer std.crypto.secureZero(u8, &auth_buf);
        const auth_header = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{api_key}) catch {
            return NotificationResult.err("sendgrid", "Failed to build auth header");
        };

        var resp = notifications.httpFetch(self.allocator, .POST, SENDGRID_API_URL, json_body, &[_]std.http.Header{
            .{ .name = "Authorization", .value = auth_header },
            .{ .name = "Content-Type", .value = "application/json" },
        }) catch {
            return NotificationResult.err("sendgrid", "Request failed");
        };
        defer resp.deinit(self.allocator);

        const status = @intFromEnum(resp.status);
        if (status >= 200 and status < 300) {
            self.sent_count += 1;
            return NotificationResult.ok("sendgrid", null);
        } else {
            var error_msg_buf: [256]u8 = undefined;
            const formatted = std.fmt.bufPrint(&error_msg_buf, "HTTP {d}: {s}", .{ status, resp.body[0..@min(resp.body.len, 100)] }) catch "Request failed";
            const error_msg = self.storeOwnedString(formatted) orelse "Request failed";
            return NotificationResult.err("sendgrid", error_msg);
        }
    }

    fn buildSendGridPayload(allocator: std.mem.Allocator, message: EmailMessage) ![]u8 {
        if (message.to.len == 0) return error.NoRecipients;
        if (message.text == null and message.html == null and message.template_id == null) {
            return error.NoContent;
        }

        // Build SendGrid v3 API JSON payload
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();

        const writer = &aw.writer;

        try writer.writeAll("{\"personalizations\":[{\"to\":[");

        // Recipients
        for (message.to, 0..) |recipient, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.writeAll("{\"email\":\"");
            try writeJsonEscaped(writer, recipient.address);
            try writer.writeAll("\"");
            if (recipient.name) |name| {
                try writer.writeAll(",\"name\":\"");
                try writeJsonEscaped(writer, name);
                try writer.writeAll("\"");
            }
            try writer.writeAll("}");
        }
        try writer.writeAll("]");

        // CC (omit empty array)
        if (message.cc) |cc_list| {
            if (cc_list.len > 0) {
                try writer.writeAll(",\"cc\":[");
                for (cc_list, 0..) |cc, i| {
                    if (i > 0) try writer.writeAll(",");
                    try writer.writeAll("{\"email\":\"");
                    try writeJsonEscaped(writer, cc.address);
                    try writer.writeAll("\"");
                    if (cc.name) |name| {
                        try writer.writeAll(",\"name\":\"");
                        try writeJsonEscaped(writer, name);
                        try writer.writeAll("\"");
                    }
                    try writer.writeAll("}");
                }
                try writer.writeAll("]");
            }
        }

        // BCC (omit empty array)
        if (message.bcc) |bcc_list| {
            if (bcc_list.len > 0) {
                try writer.writeAll(",\"bcc\":[");
                for (bcc_list, 0..) |bcc, i| {
                    if (i > 0) try writer.writeAll(",");
                    try writer.writeAll("{\"email\":\"");
                    try writeJsonEscaped(writer, bcc.address);
                    try writer.writeAll("\"");
                    if (bcc.name) |name| {
                        try writer.writeAll(",\"name\":\"");
                        try writeJsonEscaped(writer, name);
                        try writer.writeAll("\"");
                    }
                    try writer.writeAll("}");
                }
                try writer.writeAll("]");
            }
        }

        // Dynamic template data
        if (message.template_data) |tpl_data| {
            if (tpl_data.count() > 0) {
                try writer.writeAll(",\"dynamic_template_data\":{");
                var it = tpl_data.iterator();
                var first = true;
                while (it.next()) |entry| {
                    if (!first) try writer.writeAll(",");
                    first = false;
                    try writer.writeAll("\"");
                    try writeJsonEscaped(writer, entry.key_ptr.*);
                    try writer.writeAll("\":\"");
                    try writeJsonEscaped(writer, entry.value_ptr.*);
                    try writer.writeAll("\"");
                }
                try writer.writeAll("}");
            }
        }

        try writer.writeAll("}],\"from\":{\"email\":\"");
        try writeJsonEscaped(writer, message.from.address);
        try writer.writeAll("\"");
        if (message.from.name) |name| {
            try writer.writeAll(",\"name\":\"");
            try writeJsonEscaped(writer, name);
            try writer.writeAll("\"");
        }
        try writer.writeAll("}");

        if (message.reply_to) |rt| {
            try writer.writeAll(",\"reply_to\":{\"email\":\"");
            try writeJsonEscaped(writer, rt.address);
            try writer.writeAll("\"");
            if (rt.name) |name| {
                try writer.writeAll(",\"name\":\"");
                try writeJsonEscaped(writer, name);
                try writer.writeAll("\"");
            }
            try writer.writeAll("}");
        }

        try writer.writeAll(",\"subject\":\"");
        try writeJsonEscaped(writer, message.subject);
        try writer.writeAll("\"");

        if (message.template_id) |tid| {
            try writer.writeAll(",\"template_id\":\"");
            try writeJsonEscaped(writer, tid);
            try writer.writeAll("\"");
        }

        if (message.text != null or message.html != null) {
            try writer.writeAll(",\"content\":[");
            var has_content = false;
            if (message.text) |text| {
                try writer.writeAll("{\"type\":\"text/plain\",\"value\":\"");
                try writeJsonEscaped(writer, text);
                try writer.writeAll("\"}");
                has_content = true;
            }
            if (message.html) |html| {
                if (has_content) try writer.writeAll(",");
                try writer.writeAll("{\"type\":\"text/html\",\"value\":\"");
                try writeJsonEscaped(writer, html);
                try writer.writeAll("\"}");
            }
            try writer.writeAll("]");
        }

        if (message.headers) |hdrs| {
            if (hdrs.count() > 0) {
                try writer.writeAll(",\"headers\":{");
                var it = hdrs.iterator();
                var first = true;
                while (it.next()) |entry| {
                    if (!notifications.isValidHeaderName(entry.key_ptr.*) or !notifications.isValidHeaderValue(entry.value_ptr.*)) {
                        return error.InvalidHeaderValue;
                    }
                    if (!first) try writer.writeAll(",");
                    first = false;
                    try writer.writeAll("\"");
                    try writeJsonEscaped(writer, entry.key_ptr.*);
                    try writer.writeAll("\":\"");
                    try writeJsonEscaped(writer, entry.value_ptr.*);
                    try writer.writeAll("\"");
                }
                try writer.writeAll("}");
            }
        }

        if (message.attachments) |atts| {
            if (atts.len > 0) {
                try writer.writeAll(",\"attachments\":[");
                for (atts, 0..) |att, i| {
                    if (i > 0) try writer.writeAll(",");
                    const enc_len = std.base64.standard.Encoder.calcSize(att.content.len);
                    const b64 = try allocator.alloc(u8, enc_len);
                    defer allocator.free(b64);
                    _ = std.base64.standard.Encoder.encode(b64, att.content);
                    try writer.writeAll("{\"content\":\"");
                    try writer.writeAll(b64);
                    try writer.writeAll("\",\"filename\":\"");
                    try writeJsonEscaped(writer, att.filename);
                    try writer.writeAll("\",\"type\":\"");
                    try writeJsonEscaped(writer, att.content_type);
                    try writer.writeAll("\"}");
                }
                try writer.writeAll("]");
            }
        }

        if (message.tags) |tags| {
            if (tags.len > 0) {
                try writer.writeAll(",\"categories\":[");
                for (tags, 0..) |tag, i| {
                    if (i > 0) try writer.writeAll(",");
                    try writer.writeAll("\"");
                    try writeJsonEscaped(writer, tag);
                    try writer.writeAll("\"");
                }
                try writer.writeAll("]");
            }
        }

        try writer.writeAll("}");

        return aw.toOwnedSlice();
    }

    fn writeJsonEscaped(writer: anytype, str: []const u8) !void {
        for (str) |c| {
            switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                else => {
                    if (c < 0x20) {
                        var buf: [6]u8 = undefined;
                        const hex = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch continue;
                        try writer.writeAll(hex);
                    } else {
                        try writer.writeByte(c);
                    }
                },
            }
        }
    }

    fn sendBatch(ptr: *anyopaque, messages: []const EmailMessage) std.mem.Allocator.Error![]NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const results = try self.allocator.alloc(NotificationResult, messages.len);

        for (messages, 0..) |msg, i| {
            results[i] = send(ptr, msg);
        }

        return results;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        for (self.owned_strings.items) |s| {
            self.allocator.free(s);
        }
        self.owned_strings.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn getDriverName() []const u8 {
        return "sendgrid";
    }
};

/// Mailgun email driver implementation
pub const MailgunDriver = struct {
    allocator: std.mem.Allocator,
    config: EmailConfig,
    sent_count: usize = 0,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: EmailConfig) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
        };
        return self;
    }

    pub fn driver(self: *Self) EmailDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .send = send,
                .sendBatch = sendBatch,
                .deinit = deinit,
                .getDriverName = getDriverName,
            },
        };
    }

    fn send(ptr: *anyopaque, message: EmailMessage) NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        _ = message;

        // POST https://api.mailgun.net/v3/{domain}/messages
        _ = self;
        return NotificationResult.err("mailgun", "Mailgun driver not implemented");
    }

    fn sendBatch(ptr: *anyopaque, messages: []const EmailMessage) std.mem.Allocator.Error![]NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const results = try self.allocator.alloc(NotificationResult, messages.len);

        for (messages, 0..) |msg, i| {
            results[i] = send(ptr, msg);
        }

        return results;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.allocator.destroy(self);
    }

    fn getDriverName() []const u8 {
        return "mailgun";
    }
};

/// AWS SES email driver implementation
pub const SesDriver = struct {
    allocator: std.mem.Allocator,
    config: EmailConfig,
    sent_count: usize = 0,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: EmailConfig) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
        };
        return self;
    }

    pub fn driver(self: *Self) EmailDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .send = send,
                .sendBatch = sendBatch,
                .deinit = deinit,
                .getDriverName = getDriverName,
            },
        };
    }

    fn send(ptr: *anyopaque, message: EmailMessage) NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        _ = message;

        // AWS SES API call would go here
        _ = self;
        return NotificationResult.err("ses", "AWS SES driver not implemented");
    }

    fn sendBatch(ptr: *anyopaque, messages: []const EmailMessage) std.mem.Allocator.Error![]NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const results = try self.allocator.alloc(NotificationResult, messages.len);

        for (messages, 0..) |msg, i| {
            results[i] = send(ptr, msg);
        }

        return results;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.allocator.destroy(self);
    }

    fn getDriverName() []const u8 {
        return "ses";
    }
};

/// SMTP email driver implementation
pub const SmtpDriver = struct {
    allocator: std.mem.Allocator,
    config: EmailConfig,
    sent_count: usize = 0,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: EmailConfig) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
        };
        return self;
    }

    pub fn driver(self: *Self) EmailDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .send = send,
                .sendBatch = sendBatch,
                .deinit = deinit,
                .getDriverName = getDriverName,
            },
        };
    }

    fn send(ptr: *anyopaque, message: EmailMessage) NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        _ = message;

        // SMTP connection and send would go here
        _ = self;
        return NotificationResult.err("smtp", "SMTP driver not implemented");
    }

    fn sendBatch(ptr: *anyopaque, messages: []const EmailMessage) std.mem.Allocator.Error![]NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const results = try self.allocator.alloc(NotificationResult, messages.len);

        for (messages, 0..) |msg, i| {
            results[i] = send(ptr, msg);
        }

        return results;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.allocator.destroy(self);
    }

    fn getDriverName() []const u8 {
        return "smtp";
    }
};

/// Postmark email driver implementation
pub const PostmarkDriver = struct {
    allocator: std.mem.Allocator,
    config: EmailConfig,
    sent_count: usize = 0,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: EmailConfig) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
        };
        return self;
    }

    pub fn driver(self: *Self) EmailDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .send = send,
                .sendBatch = sendBatch,
                .deinit = deinit,
                .getDriverName = getDriverName,
            },
        };
    }

    fn send(ptr: *anyopaque, message: EmailMessage) NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        _ = message;

        // POST https://api.postmarkapp.com/email
        _ = self;
        return NotificationResult.err("postmark", "Postmark driver not implemented");
    }

    fn sendBatch(ptr: *anyopaque, messages: []const EmailMessage) std.mem.Allocator.Error![]NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const results = try self.allocator.alloc(NotificationResult, messages.len);

        for (messages, 0..) |msg, i| {
            results[i] = send(ptr, msg);
        }

        return results;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.allocator.destroy(self);
    }

    fn getDriverName() []const u8 {
        return "postmark";
    }
};

/// Resend email driver implementation
pub const ResendDriver = struct {
    allocator: std.mem.Allocator,
    config: EmailConfig,
    sent_count: usize = 0,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: EmailConfig) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
        };
        return self;
    }

    pub fn driver(self: *Self) EmailDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .send = send,
                .sendBatch = sendBatch,
                .deinit = deinit,
                .getDriverName = getDriverName,
            },
        };
    }

    fn send(ptr: *anyopaque, message: EmailMessage) NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        _ = message;

        // POST https://api.resend.com/emails
        _ = self;
        return NotificationResult.err("resend", "Resend driver not implemented");
    }

    fn sendBatch(ptr: *anyopaque, messages: []const EmailMessage) std.mem.Allocator.Error![]NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const results = try self.allocator.alloc(NotificationResult, messages.len);

        for (messages, 0..) |msg, i| {
            results[i] = send(ptr, msg);
        }

        return results;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.allocator.destroy(self);
    }

    fn getDriverName() []const u8 {
        return "resend";
    }
};

/// Memory email driver for testing
pub const MemoryDriver = struct {
    allocator: std.mem.Allocator,
    sent_messages: std.ArrayList(EmailMessage),

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .sent_messages = .empty,
        };
        return self;
    }

    pub fn driver(self: *Self) EmailDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .send = send,
                .sendBatch = sendBatch,
                .deinit = deinit,
                .getDriverName = getDriverName,
            },
        };
    }

    fn send(ptr: *anyopaque, message: EmailMessage) NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.sent_messages.append(self.allocator, message) catch {
            return NotificationResult.err("memory", "Failed to store message");
        };
        return NotificationResult.ok("memory", "mem_msg_12345");
    }

    fn sendBatch(ptr: *anyopaque, messages: []const EmailMessage) std.mem.Allocator.Error![]NotificationResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const results = try self.allocator.alloc(NotificationResult, messages.len);

        for (messages, 0..) |msg, i| {
            results[i] = send(ptr, msg);
        }

        return results;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.sent_messages.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn getDriverName() []const u8 {
        return "memory";
    }

    /// Get all sent messages (for testing)
    pub fn getSentMessages(self: *Self) []const EmailMessage {
        return self.sent_messages.items;
    }

    /// Clear all sent messages (for testing)
    pub fn clearMessages(self: *Self) void {
        self.sent_messages.clearRetainingCapacity();
    }
};

/// Create an email driver based on configuration
pub fn createDriver(allocator: std.mem.Allocator, config: EmailConfig) !*EmailDriver {
    const driver_ptr = try allocator.create(EmailDriver);
    errdefer allocator.destroy(driver_ptr);

    switch (config.driver_type) {
        .sendgrid => {
            const sg = try SendGridDriver.init(allocator, config);
            driver_ptr.* = sg.driver();
        },
        .mailgun => {
            const mg = try MailgunDriver.init(allocator, config);
            driver_ptr.* = mg.driver();
        },
        .ses => {
            const ses = try SesDriver.init(allocator, config);
            driver_ptr.* = ses.driver();
        },
        .smtp => {
            const smtp = try SmtpDriver.init(allocator, config);
            driver_ptr.* = smtp.driver();
        },
        .postmark => {
            const pm = try PostmarkDriver.init(allocator, config);
            driver_ptr.* = pm.driver();
        },
        .mailtrap => {
            // Mailtrap uses SMTP
            const mt = try SmtpDriver.init(allocator, config);
            driver_ptr.* = mt.driver();
        },
        .resend => {
            const rs = try ResendDriver.init(allocator, config);
            driver_ptr.* = rs.driver();
        },
        .memory => {
            const mem = try MemoryDriver.init(allocator);
            driver_ptr.* = mem.driver();
        },
    }
    driver_ptr.wrapper_allocator = allocator;

    return driver_ptr;
}

// Tests
test "email message creation" {
    const recipients = [_]Recipient{Recipient.init("test@example.com")};
    const msg = EmailMessage.init(
        &recipients,
        Recipient.withName("sender@example.com", "Sender"),
        "Test Subject",
    ).withHtml("<h1>Hello</h1>").withText("Hello");

    try std.testing.expectEqualStrings("Test Subject", msg.subject);
    try std.testing.expectEqualStrings("<h1>Hello</h1>", msg.html.?);
    try std.testing.expectEqualStrings("Hello", msg.text.?);
}

test "email config creation" {
    const sg_config = EmailConfig.sendgrid("api_key_123");
    try std.testing.expect(sg_config.driver_type == .sendgrid);
    try std.testing.expectEqualStrings("api_key_123", sg_config.api_key.?);

    const smtp_config = EmailConfig.smtp("mail.example.com", 587, "user", "pass");
    try std.testing.expect(smtp_config.driver_type == .smtp);
    try std.testing.expectEqual(@as(u16, 587), smtp_config.port);
}

test "memory driver send" {
    const allocator = std.testing.allocator;
    const mem_driver = try MemoryDriver.init(allocator);
    defer mem_driver.allocator.destroy(mem_driver);
    defer mem_driver.sent_messages.deinit(allocator);

    var driver = mem_driver.driver();

    const recipients = [_]Recipient{Recipient.init("test@example.com")};
    const msg = EmailMessage.init(
        &recipients,
        Recipient.init("sender@example.com"),
        "Test",
    );

    const result = driver.send(msg);
    try std.testing.expect(result.success);
    try std.testing.expectEqualStrings("memory", result.provider);
    try std.testing.expectEqual(@as(usize, 1), mem_driver.getSentMessages().len);
}

test "createDriver frees wrapper without leak and escapes SendGrid payload" {
    const allocator = std.testing.allocator;
    const driver = try createDriver(allocator, EmailConfig.memory());
    defer driver.deinit();

    const recipients = [_]Recipient{Recipient.withName("user\"@example.com", "Alice \"Bob\"")};
    const msg = EmailMessage.init(
        &recipients,
        Recipient.withName("from\"@example.com", "From\nName"),
        "Subj",
    ).withText("Hello");
    const payload = try SendGridDriver.buildSendGridPayload(allocator, msg);
    defer allocator.free(payload);

    try std.testing.expect(std.mem.indexOf(u8, payload, "user\\\"@example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "From\\nName") != null);
}
