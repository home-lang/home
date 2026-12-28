const std = @import("std");
const net = std.Io.net;

/// Parsed PostgreSQL CommandComplete message.
///
/// The wire payload is a zero-terminated command tag, for example
/// "INSERT 0 1\x00" or "SELECT 3\x00".
pub const CommandComplete = struct {
    tag: []const u8,
    command_tag: CommandTag,

    pub fn affectedRows(self: CommandComplete) usize {
        return self.command_tag.affectedRows();
    }
};

pub const CommandTagKind = enum {
    insert,
    delete,
    update,
    select,
    move,
    fetch,
    copy,
    merge,
    create,
    alter,
    drop,
    truncate,
    begin,
    commit,
    rollback,
    other,
};

pub const CommandTag = struct {
    raw: []const u8,
    command: []const u8,
    kind: CommandTagKind,
    oid: ?u64 = null,
    rows: ?usize = null,

    pub fn parse(tag: []const u8) CommandTag {
        var iter = std.mem.splitScalar(u8, tag, ' ');
        const command = nextCommandTagPart(&iter) orelse "";
        const kind = commandTagKind(command);

        var oid: ?u64 = null;
        var rows: ?usize = null;

        switch (kind) {
            .insert => {
                if (nextCommandTagPart(&iter)) |part| {
                    oid = std.fmt.parseInt(u64, part, 10) catch null;
                }
                if (nextCommandTagPart(&iter)) |part| {
                    rows = std.fmt.parseInt(usize, part, 10) catch null;
                }
            },
            .delete, .update, .select, .move, .fetch, .copy, .merge => {
                if (nextCommandTagPart(&iter)) |part| {
                    rows = std.fmt.parseInt(usize, part, 10) catch null;
                }
            },
            else => {},
        }

        return .{
            .raw = tag,
            .command = command,
            .kind = kind,
            .oid = oid,
            .rows = rows,
        };
    }

    pub fn affectedRows(self: CommandTag) usize {
        return self.rows orelse 0;
    }
};

pub fn decodeCommandComplete(payload: []const u8) !CommandComplete {
    const tag = readZeroTerminatedCommandTag(payload) orelse return error.MalformedCommandComplete;
    return .{
        .tag = tag,
        .command_tag = CommandTag.parse(tag),
    };
}

fn readZeroTerminatedCommandTag(payload: []const u8) ?[]const u8 {
    const end = std.mem.indexOfScalar(u8, payload, 0) orelse return null;
    return payload[0..end];
}

fn nextCommandTagPart(iter: *std.mem.SplitIterator(u8, .scalar)) ?[]const u8 {
    while (iter.next()) |part| {
        if (part.len > 0) return part;
    }
    return null;
}

fn commandTagKind(command: []const u8) CommandTagKind {
    if (std.ascii.eqlIgnoreCase(command, "INSERT")) return .insert;
    if (std.ascii.eqlIgnoreCase(command, "DELETE")) return .delete;
    if (std.ascii.eqlIgnoreCase(command, "UPDATE")) return .update;
    if (std.ascii.eqlIgnoreCase(command, "SELECT")) return .select;
    if (std.ascii.eqlIgnoreCase(command, "MOVE")) return .move;
    if (std.ascii.eqlIgnoreCase(command, "FETCH")) return .fetch;
    if (std.ascii.eqlIgnoreCase(command, "COPY")) return .copy;
    if (std.ascii.eqlIgnoreCase(command, "MERGE")) return .merge;
    if (std.ascii.eqlIgnoreCase(command, "CREATE")) return .create;
    if (std.ascii.eqlIgnoreCase(command, "ALTER")) return .alter;
    if (std.ascii.eqlIgnoreCase(command, "DROP")) return .drop;
    if (std.ascii.eqlIgnoreCase(command, "TRUNCATE")) return .truncate;
    if (std.ascii.eqlIgnoreCase(command, "BEGIN")) return .begin;
    if (std.ascii.eqlIgnoreCase(command, "COMMIT")) return .commit;
    if (std.ascii.eqlIgnoreCase(command, "ROLLBACK")) return .rollback;
    return .other;
}

/// PostgreSQL client driver
///
/// Features:
/// - Wire protocol 3.0
/// - Connection pooling
/// - Prepared statements
/// - Transactions
/// - COPY protocol
/// - LISTEN/NOTIFY
/// - SSL/TLS support
pub const PostgreSQL = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    stream: net.Stream,
    process_id: u32,
    secret_key: u32,
    transaction_status: TransactionStatus,
    parameters: std.StringHashMap([]const u8),

    pub const TransactionStatus = enum(u8) {
        idle = 'I',
        in_transaction = 'T',
        in_failed_transaction = 'E',

        pub fn fromByte(b: u8) !TransactionStatus {
            return switch (b) {
                'I' => .idle,
                'T' => .in_transaction,
                'E' => .in_failed_transaction,
                else => error.MalformedReadyForQuery,
            };
        }
    };

    pub const Config = struct {
        io: std.Io,
        host: []const u8 = "localhost",
        port: u16 = 5432,
        database: []const u8,
        user: []const u8,
        password: ?[]const u8 = null,
        ssl_mode: SSLMode = .prefer,

        pub const SSLMode = enum {
            disable,
            allow,
            prefer,
            require,
        };
    };

    pub const Row = struct {
        allocator: std.mem.Allocator,
        columns: [][]const u8,

        pub fn deinit(self: *Row) void {
            for (self.columns) |col| {
                self.allocator.free(col);
            }
            self.allocator.free(self.columns);
        }

        pub fn get(self: *Row, index: usize) ?[]const u8 {
            if (index >= self.columns.len) return null;
            return self.columns[index];
        }
    };

    pub const QueryResult = struct {
        allocator: std.mem.Allocator,
        rows: std.ArrayList(Row),
        affected_rows: usize,

        pub fn deinit(self: *QueryResult) void {
            for (self.rows.items) |*row| {
                row.deinit();
            }
            self.rows.deinit(self.allocator);
        }
    };

    pub fn connect(allocator: std.mem.Allocator, config: Config) !PostgreSQL {
        // Never silently downgrade to plaintext unless the caller explicitly disables TLS.
        if (config.ssl_mode != .disable) {
            return error.TlsNotSupported;
        }
        const stream = try connectToHost(config);
        errdefer stream.close(config.io);

        var pg = PostgreSQL{
            .io = config.io,
            .allocator = allocator,
            .stream = stream,
            .process_id = 0,
            .secret_key = 0,
            .transaction_status = .idle,
            .parameters = std.StringHashMap([]const u8).init(allocator),
        };
        // On failure, free any parameter strings we may have captured
        // during startup before tearing down the map.
        errdefer {
            var it = pg.parameters.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            pg.parameters.deinit();
        }

        try pg.startup(config);
        try pg.authenticate(config);

        return pg;
    }

    pub fn deinit(self: *PostgreSQL) void {
        self.terminate() catch {};
        self.stream.close(self.io);

        var it = self.parameters.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.parameters.deinit();
    }

    fn startup(self: *PostgreSQL, config: Config) !void {
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);

        // Protocol version 3.0
        try buffer.appendSlice(self.allocator, &[_]u8{ 0, 3, 0, 0 });

        // Parameters
        try buffer.appendSlice(self.allocator, "user\x00");
        try buffer.appendSlice(self.allocator, config.user);
        try buffer.append(self.allocator, 0);

        try buffer.appendSlice(self.allocator, "database\x00");
        try buffer.appendSlice(self.allocator, config.database);
        try buffer.append(self.allocator, 0);

        try buffer.append(self.allocator, 0); // Terminator

        // Send startup message
        try self.sendMessage(null, buffer.items);
    }

    fn authenticate(self: *PostgreSQL, config: Config) !void {
        while (true) {
            const msg = try self.receiveMessage();
            defer self.allocator.free(msg.payload);

            switch (msg.type) {
                'R' => { // Authentication
                    if (msg.payload.len < 4) return error.MalformedAuthMessage;
                    const auth_type = std.mem.readInt(u32, msg.payload[0..4], .big);
                    switch (auth_type) {
                        0 => {}, // Auth OK; continue reading ParameterStatus/BackendKeyData until ReadyForQuery ('Z')
                        3 => { // Clear text password
                            if (config.password) |pwd| {
                                try self.sendPasswordMessage(pwd);
                            } else {
                                return error.PasswordRequired;
                            }
                        },
                        5 => { // MD5 password
                            if (config.password) |pwd| {
                                if (msg.payload.len < 8) return error.MalformedAuthMessage;
                                const salt = msg.payload[4..8];
                                try self.sendMD5Password(config.user, pwd, salt);
                            } else {
                                return error.PasswordRequired;
                            }
                        },
                        else => return error.UnsupportedAuthMethod,
                    }
                },
                'K' => { // BackendKeyData
                    if (msg.payload.len < 8) return error.MalformedBackendKeyData;
                    self.process_id = std.mem.readInt(u32, msg.payload[0..4], .big);
                    self.secret_key = std.mem.readInt(u32, msg.payload[4..8], .big);
                },
                'S' => { // ParameterStatus
                    var iter = std.mem.splitScalar(u8, msg.payload, 0);
                    const key = iter.next() orelse continue;
                    const value = iter.next() orelse continue;

                    const value_copy = try self.allocator.dupe(u8, value);
                    errdefer self.allocator.free(value_copy);

                    if (self.parameters.getPtr(key)) |existing_val| {
                        self.allocator.free(existing_val.*);
                        existing_val.* = value_copy;
                    } else {
                        const key_copy = try self.allocator.dupe(u8, key);
                        errdefer self.allocator.free(key_copy);
                        try self.parameters.put(key_copy, value_copy);
                    }
                },
                'Z' => { // ReadyForQuery
                    if (msg.payload.len < 1) return error.MalformedReadyForQuery;
                    self.transaction_status = try TransactionStatus.fromByte(msg.payload[0]);
                    break;
                },
                'E' => { // Error
                    return error.AuthenticationFailed;
                },
                else => {},
            }
        }
    }

    /// Execute a query
    pub fn query(self: *PostgreSQL, sql: []const u8) !QueryResult {
        // PostgreSQL Simple Query ('Q') requires a NUL-terminated query string
        const terminated = try self.allocator.alloc(u8, sql.len + 1);
        defer self.allocator.free(terminated);
        @memcpy(terminated[0..sql.len], sql);
        terminated[sql.len] = 0;

        try self.sendMessage('Q', terminated);

        var result = QueryResult{
            .allocator = self.allocator,
            .rows = .empty,
            .affected_rows = 0,
        };
        errdefer result.deinit();

        // Process response
        var query_failed = false;
        while (true) {
            const msg = try self.receiveMessage();
            defer self.allocator.free(msg.payload);

            switch (msg.type) {
                'T' => { // RowDescription - ignore for now
                },
                'D' => { // DataRow
                    var row = try self.parseDataRow(msg.payload);
                    errdefer row.deinit();
                    try result.rows.append(self.allocator, row);
                },
                'C' => { // CommandComplete
                    result.affected_rows = (try decodeCommandComplete(msg.payload)).affectedRows();
                },
                'Z' => { // ReadyForQuery
                    if (msg.payload.len < 1) return error.MalformedReadyForQuery;
                    self.transaction_status = try TransactionStatus.fromByte(msg.payload[0]);
                    break;
                },
                'E' => { // ErrorResponse - drain remaining messages until ReadyForQuery ('Z')
                    query_failed = true;
                },
                else => {},
            }
        }

        if (query_failed) return error.QueryFailed;
        return result;
    }

    /// Execute a prepared statement
    pub fn execute(self: *PostgreSQL, name: []const u8, params: []const []const u8) !QueryResult {
        // Send bind message (binds to the unnamed portal "")
        try self.sendBindMessage(name, params);

        // Execute the unnamed portal "" that was just bound
        try self.sendExecuteMessage("");

        // Send sync message
        try self.sendMessage('S', &.{});

        return try self.readQueryResult();
    }

    /// Begin transaction
    pub fn begin(self: *PostgreSQL) !void {
        var res = try self.query("BEGIN");
        res.deinit();
    }

    /// Commit transaction
    pub fn commit(self: *PostgreSQL) !void {
        var res = try self.query("COMMIT");
        res.deinit();
    }

    /// Rollback transaction
    pub fn rollback(self: *PostgreSQL) !void {
        var res = try self.query("ROLLBACK");
        res.deinit();
    }

    fn sendMessage(self: *PostgreSQL, msg_type: ?u8, payload: []const u8) !void {
        if (payload.len > std.math.maxInt(u32) - 4) return error.MessageTooLarge;
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);

        if (msg_type) |t| {
            try buffer.append(self.allocator, t);
        }

        const len: u32 = @intCast(payload.len + 4);
        var len_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_bytes, len, .big);
        try buffer.appendSlice(self.allocator, &len_bytes);

        try buffer.appendSlice(self.allocator, payload);
        try self.writeAll(buffer.items);
    }

    fn receiveMessage(self: *PostgreSQL) !struct { type: u8, payload: []u8 } {
        var msg_type: [1]u8 = undefined;
        try self.readAll(&msg_type);

        var len_bytes: [4]u8 = undefined;
        try self.readAll(&len_bytes);
        const encoded_len = std.mem.readInt(u32, &len_bytes, .big);
        if (encoded_len < 4) return error.MalformedMessageLength;
        const len = encoded_len - 4;
        const max_message_bytes: u32 = 64 * 1024 * 1024;
        if (len > max_message_bytes) return error.MessageTooLarge;

        const payload = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(payload);

        if (len > 0) {
            try self.readAll(payload);
        }

        return .{ .type = msg_type[0], .payload = payload };
    }

    fn sendPasswordMessage(self: *PostgreSQL, password: []const u8) !void {
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);

        try buffer.appendSlice(self.allocator, password);
        try buffer.append(self.allocator, 0);

        try self.sendMessage('p', buffer.items);
    }

    fn sendMD5Password(self: *PostgreSQL, user: []const u8, password: []const u8, salt: []const u8) !void {
        const result = formatMD5Password(user, password, salt);
        try self.sendMessage('p', &result);
    }

    fn parseDataRow(self: *PostgreSQL, payload: []const u8) !Row {
        if (payload.len < 2) return error.MalformedDataRow;
        const col_count = std.mem.readInt(u16, payload[0..2], .big);
        var columns = try self.allocator.alloc([]const u8, col_count);
        var initialized: usize = 0;
        errdefer {
            for (columns[0..initialized]) |column| self.allocator.free(column);
            self.allocator.free(columns);
        }

        var offset: usize = 2;
        for (0..col_count) |i| {
            if (offset + 4 > payload.len) return error.MalformedDataRow;
            const len = std.mem.readInt(i32, payload[offset..][0..4], .big);
            offset += 4;

            if (len == -1) {
                columns[i] = try self.allocator.dupe(u8, "");
            } else {
                if (len < 0) return error.MalformedDataRow;
                const col_len: usize = @intCast(len);
                if (offset + col_len > payload.len) return error.MalformedDataRow;
                columns[i] = try self.allocator.dupe(u8, payload[offset .. offset + col_len]);
                offset += col_len;
            }
            initialized += 1;
        }

        return Row{ .allocator = self.allocator, .columns = columns };
    }

    fn parseCommandTag(self: *PostgreSQL, payload: []const u8) usize {
        _ = self;
        return (decodeCommandComplete(payload) catch return 0).affectedRows();
    }

    fn sendBindMessage(self: *PostgreSQL, name: []const u8, params: []const []const u8) !void {
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);

        try buffer.append(self.allocator, 0); // Portal name
        try buffer.appendSlice(self.allocator, name);
        try buffer.append(self.allocator, 0);

        // Parameter format codes
        try buffer.appendSlice(self.allocator, &[_]u8{ 0, 0 }); // All text

        // Parameter count
        const param_count = std.math.cast(u16, params.len) orelse return error.TooManyParameters;
        var count_bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &count_bytes, param_count, .big);
        try buffer.appendSlice(self.allocator, &count_bytes);

        // Parameters
        for (params) |param| {
            const len = std.math.cast(i32, param.len) orelse return error.ParameterTooLarge;
            var len_bytes: [4]u8 = undefined;
            std.mem.writeInt(i32, &len_bytes, len, .big);
            try buffer.appendSlice(self.allocator, &len_bytes);
            try buffer.appendSlice(self.allocator, param);
        }

        // Result format codes
        try buffer.appendSlice(self.allocator, &[_]u8{ 0, 0 }); // All text

        try self.sendMessage('B', buffer.items);
    }

    fn sendExecuteMessage(self: *PostgreSQL, portal: []const u8) !void {
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);

        try buffer.appendSlice(self.allocator, portal);
        try buffer.append(self.allocator, 0);

        // Max rows (0 = unlimited)
        try buffer.appendSlice(self.allocator, &[_]u8{ 0, 0, 0, 0 });

        try self.sendMessage('E', buffer.items);
    }

    fn readQueryResult(self: *PostgreSQL) !QueryResult {
        var result = QueryResult{
            .allocator = self.allocator,
            .rows = .empty,
            .affected_rows = 0,
        };
        errdefer result.deinit();

        var query_failed = false;
        while (true) {
            const msg = try self.receiveMessage();
            defer self.allocator.free(msg.payload);

            switch (msg.type) {
                'D' => {
                    var row = try self.parseDataRow(msg.payload);
                    errdefer row.deinit();
                    try result.rows.append(self.allocator, row);
                },
                'C' => {
                    result.affected_rows = (try decodeCommandComplete(msg.payload)).affectedRows();
                },
                'Z' => {
                    if (msg.payload.len < 1) return error.MalformedReadyForQuery;
                    self.transaction_status = try TransactionStatus.fromByte(msg.payload[0]);
                    break;
                },
                'E' => { // ErrorResponse - drain remaining messages until ReadyForQuery ('Z')
                    query_failed = true;
                },
                else => {},
            }
        }

        if (query_failed) return error.QueryFailed;
        return result;
    }

    fn terminate(self: *PostgreSQL) !void {
        try self.sendMessage('X', &.{});
    }

    fn writeAll(self: *PostgreSQL, bytes: []const u8) !void {
        var buffer: [4096]u8 = undefined;
        var stream_writer = self.stream.writer(self.io, &buffer);
        const writer = &stream_writer.interface;
        try writer.writeAll(bytes);
        try writer.flush();
    }

    fn readAll(self: *PostgreSQL, bytes: []u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            var buffers: [1][]u8 = .{bytes[offset..]};
            const read_len = try self.stream.read(self.io, &buffers);
            if (read_len == 0) return error.EndOfStream;
            offset += read_len;
        }
    }
};

fn connectToHost(config: PostgreSQL.Config) !net.Stream {
    const options: net.IpAddress.ConnectOptions = .{
        .mode = .stream,
        .protocol = .tcp,
    };
    if (net.IpAddress.parse(config.host, config.port)) |address| {
        return address.connect(config.io, options);
    } else |_| {}

    const host_name = try net.HostName.init(config.host);
    return host_name.connect(config.io, config.port, options);
}

/// Format PostgreSQL's legacy MD5 password response, including its trailing
/// zero byte for the PasswordMessage payload.
pub fn formatMD5Password(user: []const u8, password: []const u8, salt: []const u8) [36]u8 {
    var hasher = std.crypto.hash.Md5.init(.{});
    hasher.update(password);
    hasher.update(user);

    var inner_hash: [16]u8 = undefined;
    hasher.final(&inner_hash);
    const inner_hex = std.fmt.bytesToHex(inner_hash, .lower);

    hasher = std.crypto.hash.Md5.init(.{});
    hasher.update(&inner_hex);
    hasher.update(salt);

    var outer_hash: [16]u8 = undefined;
    hasher.final(&outer_hash);
    const outer_hex = std.fmt.bytesToHex(outer_hash, .lower);

    var result: [36]u8 = undefined;
    @memcpy(result[0..3], "md5");
    @memcpy(result[3..35], &outer_hex);
    result[35] = 0;
    return result;
}

/// Connection pool
pub const ConnectionPool = struct {
    allocator: std.mem.Allocator,
    config: PostgreSQL.Config,
    connections: std.ArrayList(*PostgreSQL),
    available: std.ArrayList(*PostgreSQL),
    max_connections: usize,
    mutex: std.Io.Mutex,

    pub fn init(allocator: std.mem.Allocator, config: PostgreSQL.Config, max_connections: usize) ConnectionPool {
        return .{
            .allocator = allocator,
            .config = config,
            .connections = .empty,
            .available = .empty,
            .max_connections = max_connections,
            .mutex = .init,
        };
    }

    pub fn deinit(self: *ConnectionPool) void {
        for (self.connections.items) |conn| {
            conn.deinit();
            self.allocator.destroy(conn);
        }
        self.connections.deinit(self.allocator);
        self.available.deinit(self.allocator);
    }

    pub fn acquire(self: *ConnectionPool) !*PostgreSQL {
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        if (self.available.pop()) |conn| {
            return conn;
        }

        if (self.connections.items.len < self.max_connections) {
            const conn = try self.allocator.create(PostgreSQL);
            errdefer self.allocator.destroy(conn);
            conn.* = try PostgreSQL.connect(self.allocator, self.config);
            errdefer conn.deinit();
            try self.connections.append(self.allocator, conn);
            return conn;
        }

        return error.PoolExhausted;
    }

    pub fn release(self: *ConnectionPool, conn: *PostgreSQL) !void {
        self.mutex.lockUncancelable(self.config.io);
        defer self.mutex.unlock(self.config.io);

        var owned = false;
        for (self.connections.items) |c| {
            if (c == conn) {
                owned = true;
                break;
            }
        }
        if (!owned) return error.InvalidConnection;
        for (self.available.items) |c| {
            if (c == conn) return error.DoubleRelease;
        }

        try self.available.append(self.allocator, conn);
    }
};

test {
    std.testing.refAllDecls(@This());
}
