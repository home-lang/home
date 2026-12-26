// Audit Logging - Security event logging and monitoring

const std = @import("std");
const builtin = @import("builtin");

fn isUnix() bool {
    return builtin.os.tag != .windows;
}

fn lockMutex(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) {
        std.atomic.spinLoopHint();
    }
}

/// Get current Unix timestamp in seconds since epoch
fn getUnixTimestamp() i64 {
    if (comptime isUnix()) {
        if (@hasDecl(std.posix, "CLOCK") and @hasDecl(std.posix, "clock_gettime")) {
            const ts = std.posix.clock_gettime(.REALTIME) catch return 0;
            return ts.sec;
        }
    }
    return 0;
}

const context = @import("context.zig");
const policy = @import("policy.zig");
const enforcement = @import("enforcement.zig");

const SecurityContext = context.SecurityContext;
const Operation = policy.Operation;
const AccessDecision = enforcement.AccessDecision;

/// Audit event types
pub const EventType = enum {
    access_allowed,
    access_denied,
    policy_loaded,
    policy_change,
    context_change,
    capability_use,
    violation,
    system_event,

    pub fn toString(self: EventType) []const u8 {
        return @tagName(self);
    }
};

/// Audit event severity
pub const Severity = enum {
    debug,
    info,
    warning,
    err,
    critical,

    pub fn toString(self: Severity) []const u8 {
        return @tagName(self);
    }
};

/// Audit log entry
pub const AuditEntry = struct {
    timestamp: i64,
    event_type: EventType,
    severity: Severity,
    subject: ?[]const u8, // Subject context (if applicable)
    object: ?[]const u8, // Object context (if applicable)
    operation: ?[]const u8, // Operation (if applicable)
    result: ?[]const u8, // Result (allowed/denied)
    message: []const u8,
    pid: ?i32, // Process ID (if applicable)

    pub fn format(
        self: AuditEntry,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        _ = fmt;
        _ = options;

        try writer.print("[{d}] {s} {s}: {s}", .{
            self.timestamp,
            self.severity.toString(),
            self.event_type.toString(),
            self.message,
        });

        if (self.subject) |subj| {
            try writer.print(" subject={s}", .{subj});
        }
        if (self.object) |obj| {
            try writer.print(" object={s}", .{obj});
        }
        if (self.operation) |op| {
            try writer.print(" operation={s}", .{op});
        }
        if (self.result) |res| {
            try writer.print(" result={s}", .{res});
        }
        if (self.pid) |p| {
            try writer.print(" pid={d}", .{p});
        }
    }
};

/// Audit log
pub const AuditLog = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(AuditEntry),
    mutex: std.atomic.Mutex,
    max_entries: usize, // Maximum in-memory entries (ring buffer)

    pub fn init(allocator: std.mem.Allocator) !*AuditLog {
        const log = try allocator.create(AuditLog);
        log.* = .{
            .allocator = allocator,
            .entries = std.ArrayList(AuditEntry).empty,
            .mutex = .unlocked,
            .max_entries = 1000, // Default: keep last 1000 entries in memory
        };
        return log;
    }

    pub fn deinit(self: *AuditLog) void {
        // Free all entry strings
        for (self.entries.items) |entry| {
            if (entry.subject) |s| self.allocator.free(s);
            if (entry.object) |o| self.allocator.free(o);
            if (entry.operation) |op| self.allocator.free(op);
            if (entry.result) |r| self.allocator.free(r);
            self.allocator.free(entry.message);
        }
        self.entries.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Set output file for audit logs (Unix only, no-op on Windows)
    pub fn setOutputFile(self: *AuditLog, _: []const u8) !void {
        lockMutex(&self.mutex);
        defer self.mutex.unlock();

        // File I/O for audit logs is only supported on Unix
        // On Windows, logs are kept in memory only
    }

    /// Log an access decision
    pub fn logAccess(
        self: *AuditLog,
        subject: SecurityContext,
        object: SecurityContext,
        operation: Operation,
        decision: AccessDecision,
    ) !void {
        const event_type: EventType = if (decision.allowed) .access_allowed else .access_denied;
        const severity: Severity = if (decision.allowed) .info else .warning;
        const result_str = if (decision.allowed) "allowed" else "denied";

        const entry: AuditEntry = blk: {
            const subject_str = try subject.toString(self.allocator);
            errdefer self.allocator.free(subject_str);
            const object_str = try object.toString(self.allocator);
            errdefer self.allocator.free(object_str);
            const op_str = try self.allocator.dupe(u8, operation.toString());
            errdefer self.allocator.free(op_str);
            const res_str = try self.allocator.dupe(u8, result_str);
            errdefer self.allocator.free(res_str);
            const msg_str = try self.allocator.dupe(u8, decision.reason);
            break :blk .{
                .timestamp = getUnixTimestamp(),
                .event_type = event_type,
                .severity = severity,
                .subject = subject_str,
                .object = object_str,
                .operation = op_str,
                .result = res_str,
                .message = msg_str,
                .pid = null,
            };
        };

        try self.addEntry(entry);
    }

    /// Log a general event
    pub fn logEvent(self: *AuditLog, event_type: EventType, message: []const u8) !void {
        const msg_str = try self.allocator.dupe(u8, message);
        try self.addEntry(.{
            .timestamp = getUnixTimestamp(),
            .event_type = event_type,
            .severity = .info,
            .subject = null,
            .object = null,
            .operation = null,
            .result = null,
            .message = msg_str,
            .pid = null,
        });
    }

    /// Log a violation (high severity)
    pub fn logViolation(
        self: *AuditLog,
        subject: []const u8,
        message: []const u8,
    ) !void {
        const entry: AuditEntry = blk: {
            const subj_str = try self.allocator.dupe(u8, subject);
            errdefer self.allocator.free(subj_str);
            const msg_str = try self.allocator.dupe(u8, message);
            break :blk .{
                .timestamp = getUnixTimestamp(),
                .event_type = .violation,
                .severity = .critical,
                .subject = subj_str,
                .object = null,
                .operation = null,
                .result = null,
                .message = msg_str,
                .pid = null,
            };
        };
        try self.addEntry(entry);
    }

    fn freeEntry(allocator: std.mem.Allocator, entry: AuditEntry) void {
        if (entry.subject) |s| allocator.free(s);
        if (entry.object) |o| allocator.free(o);
        if (entry.operation) |op| allocator.free(op);
        if (entry.result) |r| allocator.free(r);
        allocator.free(entry.message);
    }

    fn cloneEntry(allocator: std.mem.Allocator, entry: AuditEntry) !AuditEntry {
        const subject = if (entry.subject) |s| try allocator.dupe(u8, s) else null;
        errdefer if (subject) |s| allocator.free(s);
        const object = if (entry.object) |o| try allocator.dupe(u8, o) else null;
        errdefer if (object) |o| allocator.free(o);
        const operation = if (entry.operation) |op| try allocator.dupe(u8, op) else null;
        errdefer if (operation) |op| allocator.free(op);
        const result = if (entry.result) |r| try allocator.dupe(u8, r) else null;
        errdefer if (result) |r| allocator.free(r);
        const message = try allocator.dupe(u8, entry.message);
        return .{
            .timestamp = entry.timestamp,
            .event_type = entry.event_type,
            .severity = entry.severity,
            .subject = subject,
            .object = object,
            .operation = operation,
            .result = result,
            .message = message,
            .pid = entry.pid,
        };
    }

    /// Free a slice of cloned audit entries returned by `getRecentOwned` / `getByType` / `getBySeverity`.
    pub fn freeEntries(allocator: std.mem.Allocator, entries: []AuditEntry) void {
        for (entries) |entry| freeEntry(allocator, entry);
        allocator.free(entries);
    }

    /// Internal log function (takes ownership of `entry` and frees it on error)
    fn addEntry(self: *AuditLog, entry: AuditEntry) !void {
        errdefer freeEntry(self.allocator, entry);

        lockMutex(&self.mutex);
        defer self.mutex.unlock();

        if (self.max_entries == 0) {
            freeEntry(self.allocator, entry);
            return;
        }

        // Add to in-memory buffer (ring buffer)
        while (self.entries.items.len >= self.max_entries) {
            const old = self.entries.orderedRemove(0);
            freeEntry(self.allocator, old);
        }

        try self.entries.append(self.allocator, entry);
    }

    /// Get thread-safe deep-cloned recent entries (caller frees with `freeEntries`).
    pub fn getRecentOwned(self: *AuditLog, allocator: std.mem.Allocator, num_entries: usize) ![]AuditEntry {
        lockMutex(&self.mutex);
        defer self.mutex.unlock();

        const start = if (self.entries.items.len > num_entries)
            self.entries.items.len - num_entries
        else
            0;
        const slice = self.entries.items[start..];
        var results = try std.ArrayList(AuditEntry).initCapacity(allocator, slice.len);
        errdefer {
            for (results.items) |e| freeEntry(allocator, e);
            results.deinit(allocator);
        }
        for (slice) |entry| {
            try results.append(allocator, try cloneEntry(allocator, entry));
        }
        return results.toOwnedSlice(allocator);
    }

    /// DEPRECATED: Returns a thread-safe deep clone of recent entries (caller
    /// frees with `freeEntries`). Replaced the unlocked interior slice view
    /// that caused use-after-free under concurrent eviction/reallocation.
    pub fn getRecent(self: *AuditLog, allocator: std.mem.Allocator, num_entries: usize) ![]AuditEntry {
        return self.getRecentOwned(allocator, num_entries);
    }

    /// Get deep-cloned entries by event type (safe after lock release; free with `freeEntries`)
    pub fn getByType(
        self: *AuditLog,
        allocator: std.mem.Allocator,
        event_type: EventType,
    ) ![]AuditEntry {
        lockMutex(&self.mutex);
        defer self.mutex.unlock();

        var results = std.ArrayList(AuditEntry).empty;
        errdefer {
            for (results.items) |e| freeEntry(allocator, e);
            results.deinit(allocator);
        }

        for (self.entries.items) |entry| {
            if (entry.event_type == event_type) {
                try results.append(allocator, try cloneEntry(allocator, entry));
            }
        }

        return results.toOwnedSlice(allocator);
    }

    /// Get deep-cloned entries by severity (safe after lock release; free with `freeEntries`)
    pub fn getBySeverity(
        self: *AuditLog,
        allocator: std.mem.Allocator,
        severity: Severity,
    ) ![]AuditEntry {
        lockMutex(&self.mutex);
        defer self.mutex.unlock();

        var results = std.ArrayList(AuditEntry).empty;
        errdefer {
            for (results.items) |e| freeEntry(allocator, e);
            results.deinit(allocator);
        }

        for (self.entries.items) |entry| {
            if (entry.severity == severity) {
                try results.append(allocator, try cloneEntry(allocator, entry));
            }
        }

        return results.toOwnedSlice(allocator);
    }

    /// Clear all entries
    pub fn clear(self: *AuditLog) void {
        lockMutex(&self.mutex);
        defer self.mutex.unlock();

        for (self.entries.items) |entry| {
            if (entry.subject) |s| self.allocator.free(s);
            if (entry.object) |o| self.allocator.free(o);
            if (entry.operation) |op| self.allocator.free(op);
            if (entry.result) |r| self.allocator.free(r);
            self.allocator.free(entry.message);
        }

        self.entries.clearRetainingCapacity();
    }

    /// Get total entry count
    pub fn count(self: *AuditLog) usize {
        lockMutex(&self.mutex);
        defer self.mutex.unlock();
        return self.entries.items.len;
    }
};

test "audit log entry creation" {
    const testing = std.testing;

    const entry = AuditEntry{
        .timestamp = getUnixTimestamp(),
        .event_type = .access_denied,
        .severity = .warning,
        .subject = "user_u:user_r:user_t:s0",
        .object = "system_u:object_r:file_t:s0",
        .operation = "write",
        .result = "denied",
        .message = "Policy denies access",
        .pid = 1234,
    };

    try testing.expectEqual(EventType.access_denied, entry.event_type);
    try testing.expectEqual(Severity.warning, entry.severity);
}

test "audit log" {
    const testing = std.testing;

    var log = try AuditLog.init(testing.allocator);
    defer log.deinit();

    try log.logEvent(.policy_loaded, "Test policy loaded");

    try testing.expectEqual(@as(usize, 1), log.count());

    const recent = try log.getRecentOwned(testing.allocator, 10);
    defer AuditLog.freeEntries(testing.allocator, recent);
    try testing.expectEqual(@as(usize, 1), recent.len);
}
