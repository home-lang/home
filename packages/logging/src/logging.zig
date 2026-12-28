const std = @import("std");

/// Log levels
pub const Level = enum(u8) {
    trace = 0,
    debug = 1,
    info = 2,
    warn = 3,
    err = 4,
    fatal = 5,

    pub fn toString(self: Level) []const u8 {
        return switch (self) {
            .trace => "TRACE",
            .debug => "DEBUG",
            .info => "INFO",
            .warn => "WARN",
            .err => "ERROR",
            .fatal => "FATAL",
        };
    }

    pub fn toColor(self: Level) []const u8 {
        return switch (self) {
            .trace => "\x1b[90m", // Gray
            .debug => "\x1b[36m", // Cyan
            .info => "\x1b[32m", // Green
            .warn => "\x1b[33m", // Yellow
            .err => "\x1b[31m", // Red
            .fatal => "\x1b[35m", // Magenta
        };
    }
};

/// Structured log field
pub const Field = struct {
    key: []const u8,
    value: Value,

    pub const Value = union(enum) {
        string: []const u8,
        int: i64,
        uint: u64,
        float: f64,
        boolean: bool,
        null_val: void,
    };

    pub fn string(key: []const u8, value: []const u8) Field {
        return .{ .key = key, .value = .{ .string = value } };
    }

    pub fn int(key: []const u8, value: i64) Field {
        return .{ .key = key, .value = .{ .int = value } };
    }

    pub fn uint(key: []const u8, value: u64) Field {
        return .{ .key = key, .value = .{ .uint = value } };
    }

    pub fn float(key: []const u8, value: f64) Field {
        return .{ .key = key, .value = .{ .float = value } };
    }

    pub fn boolean(key: []const u8, value: bool) Field {
        return .{ .key = key, .value = .{ .boolean = value } };
    }

    pub fn @"null"(key: []const u8) Field {
        return .{ .key = key, .value = .{ .null_val = {} } };
    }

    pub fn writeJsonEscaped(writer: anytype, s: []const u8) !void {
        try writer.writeByte('"');
        for (s) |c| {
            switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                else => {
                    if (c < 0x20) {
                        try writer.print("\\u{x:0>4}", .{c});
                    } else {
                        try writer.writeByte(c);
                    }
                },
            }
        }
        try writer.writeByte('"');
    }

    pub fn formatValue(self: Field, writer: anytype) !void {
        switch (self.value) {
            .string => |s| try writeJsonEscaped(writer, s),
            .int => |i| try writer.print("{d}", .{i}),
            .uint => |u| try writer.print("{d}", .{u}),
            .float => |f| if (std.math.isFinite(f))
                try writer.print("{d:.6}", .{f})
            else
                try writer.writeAll("null"),
            .boolean => |b| try writer.print("{}", .{b}),
            .null_val => try writer.writeAll("null"),
        }
    }
};

/// Log record
pub const Record = struct {
    level: Level,
    message: []const u8,
    timestamp: i64,
    fields: []const Field,
    logger_name: ?[]const u8 = null,
};

/// Output handler interface
pub const Handler = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        write: *const fn (ptr: *anyopaque, record: Record) anyerror!void,
        flush: *const fn (ptr: *anyopaque) anyerror!void,
        deinit: *const fn (ptr: *anyopaque) void,
    };

    pub fn write(self: Handler, record: Record) !void {
        return self.vtable.write(self.ptr, record);
    }

    pub fn flush(self: Handler) !void {
        return self.vtable.flush(self.ptr);
    }

    pub fn deinit(self: Handler) void {
        self.vtable.deinit(self.ptr);
    }
};

/// Console handler with optional colors
pub const ConsoleHandler = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    use_colors: bool,
    use_stderr: bool,
    min_level: Level,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .use_colors = true,
            .use_stderr = false,
            .min_level = .trace,
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.allocator.destroy(self);
    }

    pub fn handler(self: *Self) Handler {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn write(ptr: *anyopaque, record: Record) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        if (@backingInt(record.level) < @backingInt(self.min_level)) {
            return;
        }

        const file: std.Io.File = if (self.use_stderr) .stderr() else .stdout();
        var buffer: [4096]u8 = undefined;
        var file_writer = file.writerStreaming(self.io, &buffer);
        const writer = &file_writer.interface;

        // Format: [LEVEL] timestamp message {fields}
        if (self.use_colors) {
            try writer.print("{s}[{s}]\x1b[0m ", .{ record.level.toColor(), record.level.toString() });
        } else {
            try writer.print("[{s}] ", .{record.level.toString()});
        }

        // Timestamp
        const dt = timestampToDateTime(record.timestamp);
        try writer.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} ", .{
            dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second,
        });

        // Logger name
        if (record.logger_name) |name| {
            try writer.print("[{s}] ", .{name});
        }

        // Message
        try writer.print("{s}", .{record.message});

        // Fields
        if (record.fields.len > 0) {
            try writer.writeAll(" {");
            for (record.fields, 0..) |field, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("{s}=", .{field.key});
                try field.formatValue(writer);
            }
            try writer.writeAll("}");
        }

        try writer.writeAll("\n");
        try writer.flush();
    }

    fn flush(_: *anyopaque) anyerror!void {
        // Console is auto-flushed
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = Handler.VTable{
        .write = write,
        .flush = flush,
        .deinit = deinitFn,
    };
};

/// JSON handler for structured logging
pub const JsonHandler = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    min_level: Level,
    mutex: std.Io.Mutex,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .min_level = .trace,
            .mutex = .init,
        };
        return self;
    }

    pub fn initStdout(allocator: std.mem.Allocator, io: std.Io) !*Self {
        return init(allocator, io, .stdout());
    }

    pub fn deinit(self: *Self) void {
        self.allocator.destroy(self);
    }

    pub fn handler(self: *Self) Handler {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn write(ptr: *anyopaque, record: Record) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        if (@backingInt(record.level) < @backingInt(self.min_level)) {
            return;
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const active_file = self.file;
        var buffer: [4096]u8 = undefined;
        var file_writer = active_file.writerStreaming(self.io, &buffer);
        const writer = &file_writer.interface;

        const dt = timestampToDateTime(record.timestamp);

        try writer.writeAll("{");
        try writer.print("\"level\":\"{s}\",", .{record.level.toString()});
        try writer.print("\"timestamp\":\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\",", .{
            dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second,
        });

        if (record.logger_name) |name| {
            try writer.writeAll("\"logger\":");
            try Field.writeJsonEscaped(writer, name);
            try writer.writeByte(',');
        }

        try writer.writeAll("\"message\":");
        try Field.writeJsonEscaped(writer, record.message);

        for (record.fields) |field| {
            try writer.writeByte(',');
            try Field.writeJsonEscaped(writer, field.key);
            try writer.writeByte(':');
            try field.formatValue(writer);
        }

        try writer.writeAll("}\n");
        try writer.flush();
    }

    fn flush(ptr: *anyopaque) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.file.sync(self.io);
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = Handler.VTable{
        .write = write,
        .flush = flush,
        .deinit = deinitFn,
    };
};

/// File handler with optional rotation
pub const FileHandler = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: ?std.Io.File,
    path: []const u8,
    min_level: Level,
    mutex: std.Io.Mutex,
    max_size: ?u64 = null,
    current_size: u64 = 0,
    rotate_count: u8 = 5,

    const Self = @This();

    fn enableAppendMode(file: std.Io.File) void {
        if (comptime @import("builtin").os.tag != .windows) {
            const cur_flags = std.c.fcntl(file.handle, std.c.F.GETFL, @as(c_int, 0));
            if (cur_flags >= 0) {
                const o_append: c_int = @bitCast(std.c.O{ .APPEND = true });
                _ = std.c.fcntl(file.handle, std.c.F.SETFL, cur_flags | o_append);
            }
        }
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !*Self {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        errdefer file.close(io);
        enableAppendMode(file);
        const initial_size = if (file.stat(io)) |st| st.size else |_| 0;

        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .path = try allocator.dupe(u8, path),
            .min_level = .trace,
            .mutex = .init,
            .current_size = initial_size,
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        if (self.file) |f| {
            f.close(self.io);
            self.file = null;
        }
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    pub fn handler(self: *Self) Handler {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn setMaxSize(self: *Self, max_bytes: u64) void {
        self.max_size = max_bytes;
    }

    fn write(ptr: *anyopaque, record: Record) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        if (@backingInt(record.level) < @backingInt(self.min_level)) {
            return;
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const active_file = self.file orelse return error.FileClosed;

        // Format entire log line (including all structured fields) into a dynamic buffer
        // so `self.current_size` accurately tracks every byte written for size-based rotation.
        var line_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_buf.deinit();
        const writer = &line_buf.writer;

        const dt = timestampToDateTime(record.timestamp);
        const level_str = record.level.toString();
        try writer.print("[{s}] {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} ", .{
            level_str, dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second,
        });

        if (record.logger_name) |name| {
            try writer.print("[{s}] ", .{name});
        }

        try writer.print("{s}", .{record.message});

        if (record.fields.len > 0) {
            try writer.writeAll(" {");
            for (record.fields, 0..) |field, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("{s}=", .{field.key});
                try field.formatValue(writer);
            }
            try writer.writeAll("}");
        }

        try writer.writeAll("\n");
        const formatted = line_buf.written();
        try active_file.writeStreamingAll(self.io, formatted);

        self.current_size += formatted.len;

        // Check rotation
        if (self.max_size) |max| {
            if (self.current_size >= max) {
                try self.rotate();
            }
        }
    }

    fn rotate(self: *Self) !void {
        if (self.file) |f| {
            f.close(self.io);
            self.file = null;
        }

        // Rotate files dynamically using allocPrint so long paths (>= 253 bytes) are never silently skipped.
        var i: u8 = self.rotate_count;
        while (i > 0) : (i -= 1) {
            const old_allocated: ?[]u8 = if (i == 1)
                null
            else
                try std.fmt.allocPrint(self.allocator, "{s}.{d}", .{ self.path, i - 1 });
            defer if (old_allocated) |p| self.allocator.free(p);
            const old_name: []const u8 = old_allocated orelse self.path;

            const new_name = try std.fmt.allocPrint(self.allocator, "{s}.{d}", .{ self.path, i });
            defer self.allocator.free(new_name);

            std.Io.Dir.cwd().rename(old_name, std.Io.Dir.cwd(), new_name, self.io) catch {};
        }

        // Create new file (self.file remains null if this fails, preventing FD UAF/double-close)
        const new_file = try std.Io.Dir.cwd().createFile(self.io, self.path, .{ .truncate = true });
        enableAppendMode(new_file);
        self.file = new_file;
        self.current_size = 0;
    }

    fn flush(ptr: *anyopaque) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.file) |f| {
            try f.sync(self.io);
        }
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = Handler.VTable{
        .write = write,
        .flush = flush,
        .deinit = deinitFn,
    };
};

/// Memory handler for testing
pub const MemoryHandler = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    records: std.ArrayListUnmanaged(StoredRecord),
    snapshots: std.ArrayListUnmanaged([]StoredRecord),
    mutex: std.Io.Mutex,

    const Self = @This();

    pub const StoredRecord = struct {
        level: Level,
        message: []const u8,
        timestamp: i64,
        logger_name: ?[]const u8,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .records = .empty,
            .snapshots = .empty,
            .mutex = .init,
        };
        return self;
    }

    fn freeRecordSlice(allocator: std.mem.Allocator, slice: []const StoredRecord) void {
        for (slice) |rec| {
            allocator.free(rec.message);
            if (rec.logger_name) |n| allocator.free(n);
        }
        allocator.free(slice);
    }

    pub fn deinit(self: *Self) void {
        for (self.records.items) |rec| {
            self.allocator.free(rec.message);
            if (rec.logger_name) |n| self.allocator.free(n);
        }
        self.records.deinit(self.allocator);
        for (self.snapshots.items) |snap| {
            freeRecordSlice(self.allocator, snap);
        }
        self.snapshots.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn handler(self: *Self) Handler {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Clone a caller-owned snapshot of all stored records under mutex protection.
    /// Free with `MemoryHandler.freeRecords(allocator, snapshot)`.
    pub fn cloneRecords(self: *Self, allocator: std.mem.Allocator) ![]StoredRecord {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.cloneRecordsLocked(allocator);
    }

    pub fn freeRecords(allocator: std.mem.Allocator, records: []const StoredRecord) void {
        freeRecordSlice(allocator, records);
    }

    fn cloneRecordsLocked(self: *Self, allocator: std.mem.Allocator) ![]StoredRecord {
        const snap = try allocator.alloc(StoredRecord, self.records.items.len);
        var built: usize = 0;
        errdefer {
            for (snap[0..built]) |rec| {
                allocator.free(rec.message);
                if (rec.logger_name) |n| allocator.free(n);
            }
            allocator.free(snap);
        }
        for (self.records.items, 0..) |rec, idx| {
            const msg = try allocator.dupe(u8, rec.message);
            errdefer allocator.free(msg);
            const name = if (rec.logger_name) |n| try allocator.dupe(u8, n) else null;
            snap[idx] = .{
                .level = rec.level,
                .message = msg,
                .timestamp = rec.timestamp,
                .logger_name = name,
            };
            built = idx + 1;
        }
        return snap;
    }

    /// Return a stable cloned snapshot of all stored records (owned by `MemoryHandler`
    /// and freed on `deinit()`), avoiding UAF/data races when concurrent writers append or clear.
    pub fn getRecords(self: *Self) []const StoredRecord {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const snap = self.cloneRecordsLocked(self.allocator) catch return &[_]StoredRecord{};
        self.snapshots.append(self.allocator, snap) catch {
            freeRecordSlice(self.allocator, snap);
            return &[_]StoredRecord{};
        };
        return snap;
    }

    pub fn clear(self: *Self) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.records.items) |rec| {
            self.allocator.free(rec.message);
            if (rec.logger_name) |n| self.allocator.free(n);
        }
        self.records.clearRetainingCapacity();
    }

    fn write(ptr: *anyopaque, record: Record) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const msg_copy = try self.allocator.dupe(u8, record.message);
        errdefer self.allocator.free(msg_copy);
        const name_copy = if (record.logger_name) |n| try self.allocator.dupe(u8, n) else null;
        errdefer if (name_copy) |n| self.allocator.free(n);

        try self.records.append(self.allocator, .{
            .level = record.level,
            .message = msg_copy,
            .timestamp = record.timestamp,
            .logger_name = name_copy,
        });
    }

    fn flush(_: *anyopaque) anyerror!void {}

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = Handler.VTable{
        .write = write,
        .flush = flush,
        .deinit = deinitFn,
    };
};

/// Logger
pub const Logger = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    name: ?[]const u8,
    handlers: std.ArrayListUnmanaged(Handler),
    min_level: Level,
    parent: ?*Logger = null,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io, name: ?[]const u8) Self {
        return .{
            .allocator = allocator,
            .io = io,
            .name = name,
            .handlers = .empty,
            .min_level = .trace,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.handlers.items) |h| {
            h.deinit();
        }
        self.handlers.deinit(self.allocator);
    }

    pub fn addHandler(self: *Self, h: Handler) !void {
        try self.handlers.append(self.allocator, h);
    }

    pub fn setLevel(self: *Self, level: Level) void {
        self.min_level = level;
    }

    pub fn log(self: *Self, level: Level, message: []const u8, fields: []const Field) void {
        if (@backingInt(level) < @backingInt(self.min_level)) {
            return;
        }

        const record = Record{
            .level = level,
            .message = message,
            .timestamp = std.Io.Clock.real.now(self.io).toSeconds(),
            .fields = fields,
            .logger_name = self.name,
        };

        for (self.handlers.items) |h| {
            h.write(record) catch {};
        }

        // Propagate to parent
        if (self.parent) |p| {
            for (p.handlers.items) |h| {
                h.write(record) catch {};
            }
        }
    }

    // Convenience methods
    pub fn trace(self: *Self, message: []const u8) void {
        self.log(.trace, message, &.{});
    }

    pub fn debug(self: *Self, message: []const u8) void {
        self.log(.debug, message, &.{});
    }

    pub fn info(self: *Self, message: []const u8) void {
        self.log(.info, message, &.{});
    }

    pub fn warn(self: *Self, message: []const u8) void {
        self.log(.warn, message, &.{});
    }

    pub fn err(self: *Self, message: []const u8) void {
        self.log(.err, message, &.{});
    }

    pub fn fatal(self: *Self, message: []const u8) void {
        self.log(.fatal, message, &.{});
    }

    // With fields
    pub fn traceWith(self: *Self, message: []const u8, fields: []const Field) void {
        self.log(.trace, message, fields);
    }

    pub fn debugWith(self: *Self, message: []const u8, fields: []const Field) void {
        self.log(.debug, message, fields);
    }

    pub fn infoWith(self: *Self, message: []const u8, fields: []const Field) void {
        self.log(.info, message, fields);
    }

    pub fn warnWith(self: *Self, message: []const u8, fields: []const Field) void {
        self.log(.warn, message, fields);
    }

    pub fn errWith(self: *Self, message: []const u8, fields: []const Field) void {
        self.log(.err, message, fields);
    }

    pub fn fatalWith(self: *Self, message: []const u8, fields: []const Field) void {
        self.log(.fatal, message, fields);
    }

    pub fn flush(self: *Self) void {
        for (self.handlers.items) |h| {
            h.flush() catch {};
        }
    }

    /// Create a child logger
    pub fn child(self: *Self, name: []const u8) Self {
        var c = Logger.init(self.allocator, self.io, name);
        c.parent = self;
        c.min_level = self.min_level;
        return c;
    }
};

/// Global default logger
var global_logger: ?*Logger = null;
var global_mutex: std.Io.Mutex = .init;

pub fn getGlobalLogger(io: std.Io) ?*Logger {
    global_mutex.lockUncancelable(io);
    defer global_mutex.unlock(io);
    return global_logger;
}

pub fn setGlobalLogger(io: std.Io, logger: *Logger) void {
    global_mutex.lockUncancelable(io);
    defer global_mutex.unlock(io);
    global_logger = logger;
}

// Helper: timestamp to date/time
const DateTime = struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
};

fn timestampToDateTime(timestamp: i64) DateTime {
    // Use Euclidean floor division so negative (pre-1970) timestamps never underflow/panic
    const secs_per_day: i64 = 86400;
    var days = @divFloor(timestamp, secs_per_day);
    var day_secs: u32 = @intCast(@mod(timestamp, secs_per_day));

    const hour: u8 = @intCast(day_secs / 3600);
    day_secs %= 3600;
    const minute: u8 = @intCast(day_secs / 60);
    const second: u8 = @intCast(day_secs % 60);

    var year: i32 = 1970;
    while (days < 0) {
        year -= 1;
        const days_in_year: i64 = if (isLeapYearSigned(year)) 366 else 365;
        days += days_in_year;
    }
    while (true) {
        const days_in_year: i64 = if (isLeapYearSigned(year)) 366 else 365;
        if (days < days_in_year) break;
        days -= days_in_year;
        year += 1;
    }

    const days_in_months = if (isLeapYearSigned(year))
        [_]u8{ 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    else
        [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

    var month: u8 = 1;
    for (days_in_months) |dim| {
        if (days < dim) break;
        days -= dim;
        month += 1;
    }

    return .{
        .year = if (year >= 0 and year <= 65535) @intCast(year) else 0,
        .month = month,
        .day = @intCast(days + 1),
        .hour = hour,
        .minute = minute,
        .second = second,
    };
}

fn isLeapYearSigned(year: i32) bool {
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
}

fn isLeapYear(year: u16) bool {
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
}

// Tests
test "log levels" {
    try std.testing.expectEqualStrings("DEBUG", Level.debug.toString());
    try std.testing.expectEqualStrings("ERROR", Level.err.toString());
}

test "field creation" {
    const f1 = Field.string("name", "test");
    try std.testing.expectEqualStrings("name", f1.key);

    const f2 = Field.int("count", 42);
    try std.testing.expectEqual(@as(i64, 42), f2.value.int);

    const f3 = Field.boolean("enabled", true);
    try std.testing.expect(f3.value.boolean);
}

test "memory handler" {
    const allocator = std.testing.allocator;

    const mem_handler = try MemoryHandler.init(allocator, std.testing.io);

    var logger = Logger.init(allocator, std.testing.io, "test");
    defer logger.deinit();

    try logger.addHandler(mem_handler.handler());

    logger.info("Hello");
    logger.warn("Warning message");
    logger.errWith("Error occurred", &.{
        Field.string("code", "E001"),
        Field.int("line", 42),
    });

    const records = mem_handler.getRecords();
    try std.testing.expectEqual(@as(usize, 3), records.len);
    try std.testing.expectEqual(Level.info, records[0].level);
    try std.testing.expectEqualStrings("Hello", records[0].message);
    try std.testing.expectEqual(Level.warn, records[1].level);
    try std.testing.expectEqual(Level.err, records[2].level);
}

test "log level filtering" {
    const allocator = std.testing.allocator;

    const mem_handler = try MemoryHandler.init(allocator, std.testing.io);

    var logger = Logger.init(allocator, std.testing.io, null);
    defer logger.deinit();

    try logger.addHandler(mem_handler.handler());
    logger.setLevel(.warn);

    logger.debug("Debug message"); // Should be filtered
    logger.info("Info message"); // Should be filtered
    logger.warn("Warn message"); // Should pass
    logger.err("Error message"); // Should pass

    const records = mem_handler.getRecords();
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqual(Level.warn, records[0].level);
    try std.testing.expectEqual(Level.err, records[1].level);
}

test "child logger" {
    const allocator = std.testing.allocator;

    const mem_handler = try MemoryHandler.init(allocator, std.testing.io);

    var parent = Logger.init(allocator, std.testing.io, "parent");
    defer parent.deinit();

    try parent.addHandler(mem_handler.handler());

    var child_logger = parent.child("child");
    defer child_logger.deinit();

    child_logger.info("Child message");

    const records = mem_handler.getRecords();
    try std.testing.expectEqual(@as(usize, 1), records.len);
    try std.testing.expectEqualStrings("child", records[0].logger_name.?);
}

test "timestamp to datetime" {
    // Jan 1, 2024 00:00:00 UTC
    const dt = timestampToDateTime(1704067200);
    try std.testing.expectEqual(@as(u16, 2024), dt.year);
    try std.testing.expectEqual(@as(u8, 1), dt.month);
    try std.testing.expectEqual(@as(u8, 1), dt.day);
    try std.testing.expectEqual(@as(u8, 0), dt.hour);
}
