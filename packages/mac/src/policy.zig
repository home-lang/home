// Policy Management - Access control rules and policy enforcement

const std = @import("std");
const context = @import("context.zig");
const SecurityContext = context.SecurityContext;

/// Access operation types
pub const Operation = enum {
    // File operations
    read,
    write,
    execute,
    append,
    create,
    delete,
    rename,
    chmod,
    chown,

    // Network operations
    connect,
    bind,
    listen,
    accept,
    send,
    recv,

    // Process operations
    fork,
    exec,
    kill,
    ptrace,
    setuid,
    setgid,

    // IPC operations
    signal,
    mmap,
    shm_create,
    shm_attach,

    // System operations
    mount,
    umount,
    syslog,
    reboot,

    pub fn toString(self: Operation) []const u8 {
        return @tagName(self);
    }
};

/// Policy decision
pub const Decision = enum {
    allow,
    deny,
    audit_allow, // Allow but log
    audit_deny, // Deny and log
};

/// Policy rule
pub const Rule = struct {
    subject: SecurityContext, // Who (source domain)
    object: SecurityContext, // What (target type)
    operation: Operation, // How (access type)
    decision: Decision, // Allow/Deny
    priority: u8 = 50, // Rule priority (higher = more important)

    pub fn matches(
        self: Rule,
        subj: SecurityContext,
        obj: SecurityContext,
        op: Operation,
    ) bool {
        return self.subject.matches(subj) and
            self.object.matches(obj) and
            self.operation == op;
    }
};

/// Policy database
pub const Policy = struct {
    allocator: std.mem.Allocator,
    rules: std.ArrayList(Rule),
    default_decision: Decision,

    pub fn init(allocator: std.mem.Allocator) !*Policy {
        const policy = try allocator.create(Policy);
        policy.* = .{
            .allocator = allocator,
            .rules = .empty,
            .default_decision = .deny,
        };
        return policy;
    }

    pub fn deinit(self: *Policy) void {
        // Free all context strings in rules
        for (self.rules.items) |*rule| {
            rule.subject.deinit(self.allocator);
            rule.object.deinit(self.allocator);
        }
        self.rules.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn appendRuleUnsorted(self: *Policy, rule: Rule) !void {
        var subject = try rule.subject.clone(self.allocator);
        errdefer subject.deinit(self.allocator);
        var object = try rule.object.clone(self.allocator);
        errdefer object.deinit(self.allocator);
        const owned_rule = Rule{
            .subject = subject,
            .object = object,
            .operation = rule.operation,
            .decision = rule.decision,
            .priority = rule.priority,
        };
        try self.rules.append(self.allocator, owned_rule);
    }

    /// Add a policy rule
    pub fn addRule(self: *Policy, rule: Rule) !void {
        try self.appendRuleUnsorted(rule);

        // Sort rules by priority (highest first)
        std.mem.sort(Rule, self.rules.items, {}, rulePriorityDesc);
    }

    fn rulePriorityDesc(_: void, a: Rule, b: Rule) bool {
        return a.priority > b.priority;
    }

    /// Find matching rule for access request
    pub fn findRule(
        self: *Policy,
        subject: SecurityContext,
        object: SecurityContext,
        operation: Operation,
    ) ?Rule {
        // Return first matching rule (highest priority)
        for (self.rules.items) |rule| {
            if (rule.matches(subject, object, operation)) {
                return rule;
            }
        }
        return null;
    }

    /// Evaluate access decision
    pub fn evaluate(
        self: *Policy,
        subject: SecurityContext,
        object: SecurityContext,
        operation: Operation,
    ) Decision {
        if (self.findRule(subject, object, operation)) |rule| {
            return rule.decision;
        }
        return self.default_decision;
    }

    /// Load policy from file
    pub fn loadFromFile(self: *Policy, io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
        // Io.Limit rejects a file that reaches the limit. Allow exactly 10 MiB,
        // as the previous readToEndAlloc maximum did, but reject the next byte.
        const content = try dir.readFileAlloc(io, path, self.allocator, .limited(10 * 1024 * 1024 + 1));
        defer self.allocator.free(content);

        try self.parsePolicy(content);
    }

    /// Parse policy text (fail-closed: returns error.InvalidPolicyRule on any malformed rule
    /// rather than silently dropping a typo'd `deny` rule, and sorts once after loading).
    fn parsePolicy(self: *Policy, content: []const u8) !void {
        var lines = std.mem.splitScalar(u8, content, '\n');

        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");

            // Skip empty lines and comments
            if (trimmed.len == 0 or trimmed[0] == '#') continue;

            var parts = std.mem.tokenizeAny(u8, trimmed, " \t");

            // Parse decision
            const decision_str = parts.next() orelse return error.InvalidPolicyRule;
            const decision = if (std.mem.eql(u8, decision_str, "allow"))
                Decision.allow
            else if (std.mem.eql(u8, decision_str, "deny"))
                Decision.deny
            else if (std.mem.eql(u8, decision_str, "audit_allow"))
                Decision.audit_allow
            else if (std.mem.eql(u8, decision_str, "audit_deny"))
                Decision.audit_deny
            else
                return error.InvalidPolicyRule;

            // Parse subject, object, operation
            const subject_str = parts.next() orelse return error.InvalidPolicyRule;
            const object_str = parts.next() orelse return error.InvalidPolicyRule;
            const operation_str = parts.next() orelse return error.InvalidPolicyRule;

            // Parse priority (optional)
            const priority: u8 = if (parts.next()) |p|
                std.fmt.parseInt(u8, p, 10) catch return error.InvalidPolicyRule
            else
                50;

            // Reject unexpected trailing tokens
            if (parts.next() != null) return error.InvalidPolicyRule;

            // Parse operation
            const operation = std.meta.stringToEnum(Operation, operation_str) orelse return error.InvalidPolicyRule;

            // Parse contexts
            var subject = try SecurityContext.parse(self.allocator, subject_str);
            defer subject.deinit(self.allocator);

            var object = try SecurityContext.parse(self.allocator, object_str);
            defer object.deinit(self.allocator);

            // Append without re-sorting on every rule (O(N log N) once at end)
            try self.appendRuleUnsorted(.{
                .subject = subject,
                .object = object,
                .operation = operation,
                .decision = decision,
                .priority = priority,
            });
        }

        std.mem.sort(Rule, self.rules.items, {}, rulePriorityDesc);
    }

    /// Save policy to file
    pub fn saveToFile(self: *Policy, io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
        var buffer: std.Io.Writer.Allocating = .init(self.allocator);
        defer buffer.deinit();
        const writer = &buffer.writer;

        try writer.writeAll("# MAC Policy File\n");
        try writer.writeAll("# Format: decision subject object operation [priority]\n\n");

        for (self.rules.items) |rule| {
            const subject_str = try rule.subject.toString(self.allocator);
            defer self.allocator.free(subject_str);

            const object_str = try rule.object.toString(self.allocator);
            defer self.allocator.free(object_str);

            const decision_str = switch (rule.decision) {
                .allow => "allow",
                .deny => "deny",
                .audit_allow => "audit_allow",
                .audit_deny => "audit_deny",
            };

            try writer.print("{s} {s} {s} {s} {d}\n", .{
                decision_str,
                subject_str,
                object_str,
                rule.operation.toString(),
                rule.priority,
            });
        }

        try dir.writeFile(io, .{ .sub_path = path, .data = buffer.written() });
    }

    /// Clear all rules
    pub fn clear(self: *Policy) void {
        for (self.rules.items) |*rule| {
            rule.subject.deinit(self.allocator);
            rule.object.deinit(self.allocator);
        }
        self.rules.clearRetainingCapacity();
    }

    /// Get rule count
    pub fn count(self: *Policy) usize {
        return self.rules.items.len;
    }
};

/// Policy builder for easier policy creation
pub const PolicyBuilder = struct {
    allocator: std.mem.Allocator,
    policy: *Policy,

    pub fn init(allocator: std.mem.Allocator) !PolicyBuilder {
        return .{
            .allocator = allocator,
            .policy = try Policy.init(allocator),
        };
    }

    /// Allow operation
    pub fn allow(
        self: *PolicyBuilder,
        subject: []const u8,
        object: []const u8,
        operation: Operation,
    ) !*PolicyBuilder {
        var subj = try SecurityContext.parse(self.allocator, subject);
        defer subj.deinit(self.allocator);
        var obj = try SecurityContext.parse(self.allocator, object);
        defer obj.deinit(self.allocator);

        try self.policy.addRule(.{
            .subject = subj,
            .object = obj,
            .operation = operation,
            .decision = .allow,
        });

        return self;
    }

    /// Deny operation
    pub fn deny(
        self: *PolicyBuilder,
        subject: []const u8,
        object: []const u8,
        operation: Operation,
    ) !*PolicyBuilder {
        var subj = try SecurityContext.parse(self.allocator, subject);
        defer subj.deinit(self.allocator);
        var obj = try SecurityContext.parse(self.allocator, object);
        defer obj.deinit(self.allocator);

        try self.policy.addRule(.{
            .subject = subj,
            .object = obj,
            .operation = operation,
            .decision = .deny,
        });

        return self;
    }

    pub fn build(self: *PolicyBuilder) *Policy {
        return self.policy;
    }
};

test "policy rule matching" {
    const testing = std.testing;

    var subject = try SecurityContext.create(testing.allocator, "user_u", "user_r", "user_t", "s0");
    defer subject.deinit(testing.allocator);

    var object = try SecurityContext.create(testing.allocator, "system_u", "object_r", "file_t", "s0");
    defer object.deinit(testing.allocator);

    const rule = Rule{
        .subject = subject,
        .object = object,
        .operation = .read,
        .decision = .allow,
    };

    try testing.expect(rule.matches(subject, object, .read));
    try testing.expect(!rule.matches(subject, object, .write));
}

test "policy evaluation" {
    const testing = std.testing;

    var policy = try Policy.init(testing.allocator);
    defer policy.deinit();

    var subject = try SecurityContext.create(testing.allocator, "user_u", "user_r", "user_t", "s0");
    defer subject.deinit(testing.allocator);
    var object = try SecurityContext.create(testing.allocator, "system_u", "object_r", "file_t", "s0");
    defer object.deinit(testing.allocator);

    try policy.addRule(.{
        .subject = subject,
        .object = object,
        .operation = .read,
        .decision = .allow,
    });

    const decision = policy.evaluate(subject, object, .read);
    try testing.expectEqual(Decision.allow, decision);

    const denied = policy.evaluate(subject, object, .write);
    try testing.expectEqual(Decision.deny, denied);
}

test "policy builder" {
    const testing = std.testing;

    var builder = try PolicyBuilder.init(testing.allocator);
    _ = try builder.allow("user_u:user_r:user_t:s0", "system_u:object_r:file_t:s0", .read);
    _ = try builder.deny("guest_u:guest_r:guest_t:s0", "*:*:sensitive_t:*", .read);

    const pol = builder.build();
    defer pol.deinit();

    try testing.expectEqual(@as(usize, 2), pol.count());
}

test "policy file round trip preserves rule order and decisions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var policy = try Policy.init(allocator);
    defer policy.deinit();
    var subject = try SecurityContext.parse(allocator, "user_u:user_r:user_t:s0");
    defer subject.deinit(allocator);
    var object = try SecurityContext.parse(allocator, "system_u:object_r:file_t:s0");
    defer object.deinit(allocator);
    try policy.addRule(.{ .subject = subject, .object = object, .operation = .read, .decision = .deny, .priority = 10 });
    try policy.addRule(.{ .subject = subject, .object = object, .operation = .read, .decision = .allow, .priority = 90 });
    try policy.saveToFile(io, tmp.dir, "security.policy");

    const bytes = try tmp.dir.readFileAlloc(io, "security.policy", allocator, .limited(4096));
    defer allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "allow user_u:user_r:user_t:s0 system_u:object_r:file_t:s0 read 90") != null);

    var loaded = try Policy.init(allocator);
    defer loaded.deinit();
    try loaded.loadFromFile(io, tmp.dir, "security.policy");
    try std.testing.expectEqual(@as(usize, 2), loaded.count());
    try std.testing.expectEqual(Decision.allow, loaded.evaluate(subject, object, .read));
    try std.testing.expectEqual(Decision.deny, loaded.evaluate(subject, object, .write));
}

test "missing policy file leaves the policy unchanged" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var policy = try Policy.init(allocator);
    defer policy.deinit();
    try std.testing.expectError(error.FileNotFound, policy.loadFromFile(io, tmp.dir, "missing.policy"));
    try std.testing.expectEqual(@as(usize, 0), policy.count());
}

test "policy file accepts the size cap and rejects one byte more" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const limit = 10 * 1024 * 1024;
    const content = try allocator.alloc(u8, limit + 1);
    defer allocator.free(content);
    @memset(content, ' ');

    var policy = try Policy.init(allocator);
    defer policy.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "max.policy", .data = content[0..limit] });
    try policy.loadFromFile(io, tmp.dir, "max.policy");
    try std.testing.expectEqual(@as(usize, 0), policy.count());

    try tmp.dir.writeFile(io, .{ .sub_path = "max.policy", .data = content });
    try std.testing.expectError(error.StreamTooLong, policy.loadFromFile(io, tmp.dir, "max.policy"));
    try std.testing.expectEqual(@as(usize, 0), policy.count());
}

test "adding a policy rule releases partial context clones" {
    const allocator = std.testing.allocator;
    var subject = try SecurityContext.parse(allocator, "user_u:user_r:user_t:s0");
    defer subject.deinit(allocator);
    var object = try SecurityContext.parse(allocator, "system_u:object_r:file_t:s0");
    defer object.deinit(allocator);
    const rule: Rule = .{
        .subject = subject,
        .object = object,
        .operation = .read,
        .decision = .allow,
    };
    const checks = struct {
        fn addAndDestroy(a: std.mem.Allocator, r: Rule) !void {
            var policy = try Policy.init(a);
            defer policy.deinit();
            try policy.addRule(r);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, checks.addAndDestroy, .{rule});
}
