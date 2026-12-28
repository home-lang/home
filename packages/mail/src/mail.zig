const std = @import("std");

fn hasHeaderInjection(s: []const u8) bool {
    for (s) |c| {
        if (c == '\r' or c == '\n' or c == 0) return true;
    }
    return false;
}

/// Email address with optional display name
pub const Address = struct {
    email: []const u8,
    name: ?[]const u8 = null,

    pub fn format(self: Address, allocator: std.mem.Allocator) ![]const u8 {
        if (hasHeaderInjection(self.email)) return error.HeaderInjection;
        if (self.name) |n| {
            if (hasHeaderInjection(n)) return error.HeaderInjection;
            // Escape backslashes and quotes in RFC 5322 quoted-string display name
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.append(allocator, '"');
            for (n) |c| {
                if (c == '"' or c == '\\') try out.append(allocator, '\\');
                try out.append(allocator, c);
            }
            try out.appendSlice(allocator, "\" <");
            try out.appendSlice(allocator, self.email);
            try out.append(allocator, '>');
            return out.toOwnedSlice(allocator);
        }
        return allocator.dupe(u8, self.email);
    }

    pub fn parse(input: []const u8) Address {
        // Simple parser: "Name" <email> or just email
        if (std.mem.indexOfScalar(u8, input, '<')) |start| {
            if (std.mem.indexOfScalarPos(u8, input, start + 1, '>')) |end| {
                const email = std.mem.trim(u8, input[start + 1 .. end], " ");
                const name_part = std.mem.trim(u8, input[0..start], " \"");
                return .{
                    .email = email,
                    .name = if (name_part.len > 0) name_part else null,
                };
            }
        }
        return .{ .email = std.mem.trim(u8, input, " ") };
    }
};

/// Email attachment
pub const Attachment = struct {
    filename: []const u8,
    content: []const u8,
    mime_type: []const u8 = "application/octet-stream",
    content_id: ?[]const u8 = null, // For inline attachments
};

/// Email message
pub const Message = struct {
    allocator: std.mem.Allocator,
    from: ?Address = null,
    to: std.ArrayListUnmanaged(Address),
    cc: std.ArrayListUnmanaged(Address),
    bcc: std.ArrayListUnmanaged(Address),
    reply_to: ?Address = null,
    subject: ?[]const u8 = null,
    text_body: ?[]const u8 = null,
    html_body: ?[]const u8 = null,
    attachments: std.ArrayListUnmanaged(Attachment),
    headers: std.StringHashMapUnmanaged([]const u8),
    priority: Priority = .normal,

    pub const Priority = enum { low, normal, high };

    pub fn init(allocator: std.mem.Allocator) Message {
        return .{
            .allocator = allocator,
            .to = .empty,
            .cc = .empty,
            .bcc = .empty,
            .attachments = .empty,
            .headers = .empty,
        };
    }

    pub fn deinit(self: *Message) void {
        self.to.deinit(self.allocator);
        self.cc.deinit(self.allocator);
        self.bcc.deinit(self.allocator);
        self.attachments.deinit(self.allocator);
        self.headers.deinit(self.allocator);
    }

    pub fn setFrom(self: *Message, email: []const u8, name: ?[]const u8) *Message {
        self.from = .{ .email = email, .name = name };
        return self;
    }

    pub fn addTo(self: *Message, email: []const u8, name: ?[]const u8) !*Message {
        try self.to.append(self.allocator, .{ .email = email, .name = name });
        return self;
    }

    pub fn addCc(self: *Message, email: []const u8, name: ?[]const u8) !*Message {
        try self.cc.append(self.allocator, .{ .email = email, .name = name });
        return self;
    }

    pub fn addBcc(self: *Message, email: []const u8, name: ?[]const u8) !*Message {
        try self.bcc.append(self.allocator, .{ .email = email, .name = name });
        return self;
    }

    pub fn setReplyTo(self: *Message, email: []const u8, name: ?[]const u8) *Message {
        self.reply_to = .{ .email = email, .name = name };
        return self;
    }

    pub fn setSubject(self: *Message, subject: []const u8) *Message {
        self.subject = subject;
        return self;
    }

    pub fn setText(self: *Message, body: []const u8) *Message {
        self.text_body = body;
        return self;
    }

    pub fn setHtml(self: *Message, body: []const u8) *Message {
        self.html_body = body;
        return self;
    }

    pub fn addAttachment(self: *Message, filename: []const u8, content: []const u8, mime_type: []const u8) !*Message {
        try self.attachments.append(self.allocator, .{
            .filename = filename,
            .content = content,
            .mime_type = mime_type,
        });
        return self;
    }

    pub fn addHeader(self: *Message, name: []const u8, value: []const u8) !*Message {
        if (name.len == 0 or hasHeaderInjection(name) or hasHeaderInjection(value)) {
            return error.HeaderInjection;
        }
        for (name) |c| {
            if (c == ':' or c <= 0x20 or c >= 0x7f) return error.HeaderInjection;
        }
        try self.headers.put(self.allocator, name, value);
        return self;
    }

    pub fn validateHeaders(self: *const Message) !void {
        if (self.from) |f| {
            if (hasHeaderInjection(f.email)) return error.HeaderInjection;
            if (f.name) |n| if (hasHeaderInjection(n)) return error.HeaderInjection;
        }
        for (self.to.items) |addr| {
            if (hasHeaderInjection(addr.email)) return error.HeaderInjection;
            if (addr.name) |n| if (hasHeaderInjection(n)) return error.HeaderInjection;
        }
        for (self.cc.items) |addr| {
            if (hasHeaderInjection(addr.email)) return error.HeaderInjection;
            if (addr.name) |n| if (hasHeaderInjection(n)) return error.HeaderInjection;
        }
        for (self.bcc.items) |addr| {
            if (hasHeaderInjection(addr.email)) return error.HeaderInjection;
            if (addr.name) |n| if (hasHeaderInjection(n)) return error.HeaderInjection;
        }
        if (self.reply_to) |r| {
            if (hasHeaderInjection(r.email)) return error.HeaderInjection;
            if (r.name) |n| if (hasHeaderInjection(n)) return error.HeaderInjection;
        }
        if (self.subject) |s| {
            if (hasHeaderInjection(s)) return error.HeaderInjection;
        }
        var it = self.headers.iterator();
        while (it.next()) |entry| {
            if (hasHeaderInjection(entry.key_ptr.*) or hasHeaderInjection(entry.value_ptr.*)) {
                return error.HeaderInjection;
            }
        }
    }

    pub fn setPriority(self: *Message, priority: Priority) *Message {
        self.priority = priority;
        return self;
    }
};

/// SMTP configuration
pub const SmtpConfig = struct {
    host: []const u8,
    port: u16 = 587,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    encryption: Encryption = .starttls,
    timeout_ms: u32 = 30000,

    pub const Encryption = enum { none, ssl, starttls };

    pub fn gmail(username: []const u8, password: []const u8) SmtpConfig {
        return .{
            .host = "smtp.gmail.com",
            .port = 587,
            .username = username,
            .password = password,
            .encryption = .starttls,
        };
    }

    pub fn outlook(username: []const u8, password: []const u8) SmtpConfig {
        return .{
            .host = "smtp-mail.outlook.com",
            .port = 587,
            .username = username,
            .password = password,
            .encryption = .starttls,
        };
    }

    pub fn mailgun(domain: []const u8, api_key: []const u8) SmtpConfig {
        _ = domain;
        return .{
            .host = "smtp.mailgun.org",
            .port = 587,
            .username = "postmaster",
            .password = api_key,
            .encryption = .starttls,
        };
    }

    pub fn sendgrid(api_key: []const u8) SmtpConfig {
        return .{
            .host = "smtp.sendgrid.net",
            .port = 587,
            .username = "apikey",
            .password = api_key,
            .encryption = .starttls,
        };
    }
};

/// Mail transport interface
pub const Transport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        send: *const fn (ptr: *anyopaque, message: *const Message) anyerror!void,
        deinit: *const fn (ptr: *anyopaque) void,
    };

    pub fn send(self: Transport, message: *const Message) !void {
        return self.vtable.send(self.ptr, message);
    }

    pub fn deinit(self: Transport) void {
        self.vtable.deinit(self.ptr);
    }
};

/// SMTP Transport
pub const SmtpTransport = struct {
    allocator: std.mem.Allocator,
    config: SmtpConfig,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: SmtpConfig) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .config = config,
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.allocator.destroy(self);
    }

    pub fn transport(self: *Self) Transport {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn send(ptr: *anyopaque, message: *const Message) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        _ = self;
        // In a real implementation, this would:
        // 1. Connect to SMTP server
        // 2. Perform EHLO handshake
        // 3. Authenticate if credentials provided
        // 4. Send MAIL FROM, RCPT TO, DATA commands
        // 5. Send message content
        // For now, this is a stub that validates the message

        // Validate message has required fields and no CRLF header injection
        if (message.from == null) return error.NoFromAddress;
        if (message.to.items.len == 0) return error.NoRecipients;
        if (message.subject == null) return error.NoSubject;
        if (message.text_body == null and message.html_body == null) {
            return error.NoBody;
        }
        try message.validateHeaders();
        // SMTP network delivery is not yet wired up; fail explicitly rather
        // than reporting silent delivery success. Use MemoryTransport in tests.
        return error.NotImplemented;
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = Transport.VTable{
        .send = send,
        .deinit = deinitFn,
    };
};

/// Memory transport for testing
pub const MemoryTransport = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sent_messages: std.ArrayListUnmanaged(SentMessage),
    mutex: std.Io.Mutex,

    const Self = @This();

    pub const SentMessage = struct {
        from: []const u8,
        to: []const []const u8,
        subject: []const u8,
        body: []const u8,
        sent_at: i64,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .sent_messages = .empty,
            .mutex = .init,
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        for (self.sent_messages.items) |msg| {
            self.allocator.free(msg.from);
            for (msg.to) |t| {
                self.allocator.free(t);
            }
            self.allocator.free(msg.to);
            self.allocator.free(msg.subject);
            self.allocator.free(msg.body);
        }
        self.sent_messages.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn transport(self: *Self) Transport {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Returns an owned deep-copied snapshot of sent messages so callers
    /// cannot observe UAF or data races if send()/clear() runs concurrently.
    /// Free with `freeSentMessages(allocator, msgs)`.
    pub fn getSentMessages(self: *Self, allocator: std.mem.Allocator) ![]SentMessage {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const copy = try allocator.alloc(SentMessage, self.sent_messages.items.len);
        var built: usize = 0;
        errdefer {
            for (copy[0..built]) |msg| {
                allocator.free(msg.from);
                for (msg.to) |t| allocator.free(t);
                allocator.free(msg.to);
                allocator.free(msg.subject);
                allocator.free(msg.body);
            }
            allocator.free(copy);
        }

        for (self.sent_messages.items, 0..) |msg, idx| {
            const from_copy = try allocator.dupe(u8, msg.from);
            errdefer allocator.free(from_copy);
            const to_copy = try allocator.alloc([]const u8, msg.to.len);
            var to_copied: usize = 0;
            errdefer {
                for (to_copy[0..to_copied]) |t| allocator.free(t);
                allocator.free(to_copy);
            }
            while (to_copied < msg.to.len) : (to_copied += 1) {
                to_copy[to_copied] = try allocator.dupe(u8, msg.to[to_copied]);
            }
            const subject_copy = try allocator.dupe(u8, msg.subject);
            errdefer allocator.free(subject_copy);
            const body_copy = try allocator.dupe(u8, msg.body);

            copy[idx] = .{
                .from = from_copy,
                .to = to_copy,
                .subject = subject_copy,
                .body = body_copy,
                .sent_at = msg.sent_at,
            };
            built += 1;
        }
        return copy;
    }

    pub fn freeSentMessages(allocator: std.mem.Allocator, msgs: []const SentMessage) void {
        for (msgs) |msg| {
            allocator.free(msg.from);
            for (msg.to) |t| allocator.free(t);
            allocator.free(msg.to);
            allocator.free(msg.subject);
            allocator.free(msg.body);
        }
        allocator.free(msgs);
    }

    pub fn clear(self: *Self) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.sent_messages.items) |msg| {
            self.allocator.free(msg.from);
            for (msg.to) |t| {
                self.allocator.free(t);
            }
            self.allocator.free(msg.to);
            self.allocator.free(msg.subject);
            self.allocator.free(msg.body);
        }
        self.sent_messages.clearRetainingCapacity();
    }

    fn send(ptr: *anyopaque, message: *const Message) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        // Validate
        if (message.from == null) return error.NoFromAddress;
        if (message.to.items.len == 0) return error.NoRecipients;
        try message.validateHeaders();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // Copy recipients
        const to_list = try self.allocator.alloc([]const u8, message.to.items.len);
        var copied: usize = 0;
        errdefer {
            for (to_list[0..copied]) |entry| self.allocator.free(entry);
            self.allocator.free(to_list);
        }
        while (copied < message.to.items.len) : (copied += 1) {
            to_list[copied] = try self.allocator.dupe(u8, message.to.items[copied].email);
        }

        const from_copy = try self.allocator.dupe(u8, message.from.?.email);
        errdefer self.allocator.free(from_copy);
        const subject_copy = try self.allocator.dupe(u8, message.subject orelse "");
        errdefer self.allocator.free(subject_copy);
        const body_copy = try self.allocator.dupe(u8, message.text_body orelse message.html_body orelse "");
        errdefer self.allocator.free(body_copy);

        try self.sent_messages.append(self.allocator, .{
            .from = from_copy,
            .to = to_list,
            .subject = subject_copy,
            .body = body_copy,
            .sent_at = std.Io.Clock.real.now(self.io).toSeconds(),
        });
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = Transport.VTable{
        .send = send,
        .deinit = deinitFn,
    };
};

/// Simple template engine for emails
pub const Template = struct {
    allocator: std.mem.Allocator,
    content: []const u8,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, content: []const u8) Self {
        return .{
            .allocator = allocator,
            .content = content,
        };
    }

    /// Render template with variables
    /// Variables are replaced using {{ variable_name }} syntax
    pub fn render(self: Self, variables: std.StringHashMap([]const u8)) ![]const u8 {
        var result: std.ArrayListUnmanaged(u8) = .empty;
        errdefer result.deinit(self.allocator);

        var i: usize = 0;
        while (i < self.content.len) {
            if (i + 1 < self.content.len and
                self.content[i] == '{' and self.content[i + 1] == '{')
            {
                // Find closing }}
                const start = i + 2;
                var end = start;
                while (end + 1 < self.content.len) {
                    if (self.content[end] == '}' and self.content[end + 1] == '}') {
                        break;
                    }
                    end += 1;
                }

                if (end + 1 < self.content.len) {
                    const var_name = std.mem.trim(u8, self.content[start..end], " ");
                    if (variables.get(var_name)) |value| {
                        try result.appendSlice(self.allocator, value);
                    } else {
                        // Keep original if variable not found
                        try result.appendSlice(self.allocator, self.content[i .. end + 2]);
                    }
                    i = end + 2;
                    continue;
                }
            }

            try result.append(self.allocator, self.content[i]);
            i += 1;
        }

        return result.toOwnedSlice(self.allocator);
    }

    /// Render with a struct (field names become variable names)
    pub fn renderStruct(self: Self, data: anytype) ![]const u8 {
        var variables = std.StringHashMap([]const u8).init(self.allocator);
        defer variables.deinit();

        const T = @TypeOf(data);
        const fields = @typeInfo(T).@"struct".fields;

        inline for (fields) |field| {
            const value = @field(data, field.name);
            if (@TypeOf(value) == []const u8) {
                try variables.put(field.name, value);
            }
        }

        return self.render(variables);
    }
};

/// Mailer - high-level interface
pub const Mailer = struct {
    allocator: std.mem.Allocator,
    transport: Transport,
    default_from: ?Address = null,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, transport_impl: Transport) Self {
        return .{
            .allocator = allocator,
            .transport = transport_impl,
        };
    }

    pub fn deinit(self: *Self) void {
        self.transport.deinit();
    }

    pub fn setDefaultFrom(self: *Self, email: []const u8, name: ?[]const u8) void {
        self.default_from = .{ .email = email, .name = name };
    }

    pub fn createMessage(self: *Self) Message {
        var msg = Message.init(self.allocator);
        if (self.default_from) |from| {
            msg.from = from;
        }
        return msg;
    }

    pub fn send(self: *Self, message: *const Message) !void {
        try self.transport.send(message);
    }

    /// Quick send helper
    pub fn sendMail(
        self: *Self,
        to: []const u8,
        subject: []const u8,
        body: []const u8,
    ) !void {
        var msg = self.createMessage();
        defer msg.deinit();

        _ = try msg.addTo(to, null);
        _ = msg.setSubject(subject);
        _ = msg.setText(body);

        try self.send(&msg);
    }
};

// Base64 encoding for attachments
pub const Base64 = struct {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

    pub fn encode(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
        const max_input_len = (std.math.maxInt(usize) / 4) * 3 - 2;
        if (data.len > max_input_len) return error.InputTooLarge;
        const out_len = ((data.len + 2) / 3) * 4;
        var result = try allocator.alloc(u8, out_len);

        var i: usize = 0;
        var j: usize = 0;
        while (i < data.len) {
            const b0 = data[i];
            const b1 = if (i + 1 < data.len) data[i + 1] else 0;
            const b2 = if (i + 2 < data.len) data[i + 2] else 0;

            result[j] = alphabet[b0 >> 2];
            result[j + 1] = alphabet[((b0 & 0x03) << 4) | (b1 >> 4)];
            result[j + 2] = if (i + 1 < data.len) alphabet[((b1 & 0x0f) << 2) | (b2 >> 6)] else '=';
            result[j + 3] = if (i + 2 < data.len) alphabet[b2 & 0x3f] else '=';

            i += 3;
            j += 4;
        }

        return result;
    }
};

// Tests
test "address parsing" {
    const addr1 = Address.parse("test@example.com");
    try std.testing.expectEqualStrings("test@example.com", addr1.email);
    try std.testing.expect(addr1.name == null);

    const addr2 = Address.parse("\"John Doe\" <john@example.com>");
    try std.testing.expectEqualStrings("john@example.com", addr2.email);
    try std.testing.expectEqualStrings("John Doe", addr2.name.?);
}

test "message builder" {
    const allocator = std.testing.allocator;

    var msg = Message.init(allocator);
    defer msg.deinit();

    _ = msg.setFrom("sender@example.com", "Sender");
    _ = try msg.addTo("recipient@example.com", "Recipient");
    _ = msg.setSubject("Test Subject");
    _ = msg.setText("Hello, World!");

    try std.testing.expectEqualStrings("sender@example.com", msg.from.?.email);
    try std.testing.expectEqual(@as(usize, 1), msg.to.items.len);
    try std.testing.expectEqualStrings("Test Subject", msg.subject.?);
}

test "memory transport" {
    const allocator = std.testing.allocator;

    const mem_transport = try MemoryTransport.init(allocator, std.testing.io);
    var mailer = Mailer.init(allocator, mem_transport.transport());
    defer mailer.deinit();

    mailer.setDefaultFrom("noreply@example.com", "Test App");

    var msg = mailer.createMessage();
    defer msg.deinit();

    _ = try msg.addTo("user@example.com", null);
    _ = msg.setSubject("Welcome!");
    _ = msg.setText("Thanks for signing up.");

    try mailer.send(&msg);

    const sent = try mem_transport.getSentMessages(allocator);
    defer MemoryTransport.freeSentMessages(allocator, sent);
    try std.testing.expectEqual(@as(usize, 1), sent.len);
    try std.testing.expectEqualStrings("noreply@example.com", sent[0].from);
    try std.testing.expectEqualStrings("Welcome!", sent[0].subject);
}

test "address parse handles reversed angle brackets and rejects header injection" {
    const weird = Address.parse(">a<b");
    try std.testing.expectEqualStrings(">a<b", weird.email);

    const bad_addr = Address{ .email = "a@b.com\r\nBcc: evil@attacker.com" };
    try std.testing.expectError(error.HeaderInjection, bad_addr.format(std.testing.allocator));
}

test "template rendering" {
    const allocator = std.testing.allocator;

    const template = Template.init(allocator, "Hello, {{ name }}! Your code is {{ code }}.");

    var vars = std.StringHashMap([]const u8).init(allocator);
    defer vars.deinit();
    try vars.put("name", "John");
    try vars.put("code", "ABC123");

    const result = try template.render(vars);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Hello, John! Your code is ABC123.", result);
}

test "base64 encoding" {
    const allocator = std.testing.allocator;

    const encoded = try Base64.encode(allocator, "Hello");
    defer allocator.free(encoded);

    try std.testing.expectEqualStrings("SGVsbG8=", encoded);
}

test "smtp config presets" {
    const gmail = SmtpConfig.gmail("user@gmail.com", "password");
    try std.testing.expectEqualStrings("smtp.gmail.com", gmail.host);
    try std.testing.expectEqual(@as(u16, 587), gmail.port);

    const sendgrid = SmtpConfig.sendgrid("api-key");
    try std.testing.expectEqualStrings("smtp.sendgrid.net", sendgrid.host);
    try std.testing.expectEqualStrings("apikey", sendgrid.username.?);
}
