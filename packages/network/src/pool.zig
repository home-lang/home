const std = @import("std");
const network = @import("network.zig");
const dns = @import("dns.zig");
const compat = @import("compat.zig");
const TcpStream = network.TcpStream;
const Address = network.Address;
const Allocator = std.mem.Allocator;

/// Connection pool for reusing TCP connections
/// Reduces connection overhead for frequently-accessed hosts
pub const ConnectionPool = struct {
    allocator: Allocator,
    io: std.Io,
    connections: std.StringHashMap(std.ArrayList(PooledConnection)),
    config: Config,
    resolver: dns.DnsResolver,
    mutex: std.Io.Mutex,

    pub const Config = struct {
        max_connections_per_host: usize = 10,
        max_idle_time_ms: u64 = 60_000, // 60 seconds
        connection_timeout_ms: u64 = 5_000, // 5 seconds
        enable_keepalive: bool = true,
    };

    pub const PooledConnection = struct {
        stream: TcpStream,
        address: Address,
        port: u16,
        created_at: i64,
        last_used: i64,
        in_use: bool = false,

        pub fn isExpired(self: PooledConnection, max_idle_ms: u64, now: i64) bool {
            if (now <= self.last_used) return false;
            const idle_time = @as(u64, @intCast(now - self.last_used));
            return !self.in_use and idle_time >= max_idle_ms;
        }
    };

    pub fn init(allocator: Allocator, config: Config) ConnectionPool {
        return initWithIo(compat.io(), allocator, config);
    }

    pub fn initWithIo(io_context: std.Io, allocator: Allocator, config: Config) ConnectionPool {
        return .{
            .allocator = allocator,
            .io = io_context,
            .connections = std.StringHashMap(std.ArrayList(PooledConnection)).init(allocator),
            .config = config,
            .resolver = dns.DnsResolver.initWithIo(io_context, allocator),
            .mutex = .init,
        };
    }

    pub fn deinit(self: *ConnectionPool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var it = self.connections.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.items) |*conn| {
                conn.stream.close();
            }
            entry.value_ptr.deinit(self.allocator);
        }
        self.connections.deinit();
    }

    /// Get a connection from the pool or create a new one.
    /// Releases the pool mutex during blocking DNS/TCP connect and transfers
    /// socket ownership out of the idle pool while checked out (preventing FD double-close).
    pub fn get(self: *ConnectionPool, host: []const u8, port: u16) !TcpStream {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            // Clean up expired connections first
            try self.cleanupExpired();

            // Try to reuse an idle connection matching BOTH host and port,
            // removing it from the idle list so only the caller owns the FD while checked out.
            const now = compat.milliTimestamp(self.io);
            if (self.connections.getPtr(host)) |pool| {
                for (pool.items, 0..) |conn, idx| {
                    if (!conn.in_use and conn.port == port and !conn.isExpired(self.config.max_idle_time_ms, now)) {
                        const checked_out = pool.orderedRemove(idx);
                        return checked_out.stream;
                    }
                }
            }
        }

        // Perform blocking DNS + TCP connect outside the pool mutex so slow peers
        // never stall unrelated hosts/threads.
        return try self.resolver.lookupAndConnect(host, port);
    }

    /// Return a checked-out connection to the pool (or close it if the host pool is full).
    pub fn release(self: *ConnectionPool, host: []const u8, stream: TcpStream) !void {
        var mutable_stream = stream;
        const address = mutable_stream.remoteAddress() catch {
            mutable_stream.close();
            return;
        };
        const port = address.getPort();
        const now = compat.milliTimestamp(self.io);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const pooled_connection = PooledConnection{
            .stream = mutable_stream,
            .address = address,
            .port = port,
            .created_at = now,
            .last_used = now,
            .in_use = false,
        };

        if (self.connections.getPtr(host)) |pool| {
            if (pool.items.len >= self.config.max_connections_per_host) {
                mutable_stream.close();
                return;
            }
            pool.append(self.allocator, pooled_connection) catch {
                mutable_stream.close();
                return;
            };
        } else {
            const owned_host = self.allocator.dupe(u8, host) catch {
                mutable_stream.close();
                return;
            };
            var pool: std.ArrayList(PooledConnection) = .empty;
            pool.append(self.allocator, pooled_connection) catch {
                self.allocator.free(owned_host);
                pool.deinit(self.allocator);
                mutable_stream.close();
                return;
            };
            self.connections.put(owned_host, pool) catch {
                self.allocator.free(owned_host);
                pool.deinit(self.allocator);
                mutable_stream.close();
                return;
            };
        }
    }

    /// Clean up expired IDLE connections (never close active in_use sockets!)
    fn cleanupExpired(self: *ConnectionPool) !void {
        const now = compat.milliTimestamp(self.io);
        var it = self.connections.iterator();
        while (it.next()) |entry| {
            var i: usize = 0;
            while (i < entry.value_ptr.items.len) {
                const item = entry.value_ptr.items[i];
                if (!item.in_use and item.isExpired(self.config.max_idle_time_ms, now)) {
                    var conn = entry.value_ptr.orderedRemove(i);
                    conn.stream.close();
                } else {
                    i += 1;
                }
            }
        }
    }

    /// Close all idle connections for a specific host (leave in-use connections
    /// out of pool to avoid closing active caller sockets out from under them)
    pub fn closeHost(self: *ConnectionPool, host: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.connections.fetchRemove(host)) |entry| {
            var list = entry.value;
            self.allocator.free(entry.key);
            for (list.items) |*conn| {
                if (!conn.in_use) {
                    conn.stream.close();
                }
            }
            list.deinit(self.allocator);
        }
    }

    /// Get pool statistics
    pub fn getStats(self: *ConnectionPool) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var total_connections: usize = 0;
        var active_connections: usize = 0;
        var idle_connections: usize = 0;

        var it = self.connections.iterator();
        while (it.next()) |entry| {
            total_connections += entry.value_ptr.items.len;
            for (entry.value_ptr.items) |conn| {
                if (conn.in_use) {
                    active_connections += 1;
                } else {
                    idle_connections += 1;
                }
            }
        }

        return .{
            .total_hosts = self.connections.count(),
            .total_connections = total_connections,
            .active_connections = active_connections,
            .idle_connections = idle_connections,
        };
    }

    pub const Stats = struct {
        total_hosts: usize,
        total_connections: usize,
        active_connections: usize,
        idle_connections: usize,
    };
};

/// Managed connection that automatically returns to pool on deinit
pub const ManagedConnection = struct {
    pool: *ConnectionPool,
    host: []const u8,
    stream: ?TcpStream,

    pub fn init(pool: *ConnectionPool, host: []const u8, port: u16) !ManagedConnection {
        const stream = try pool.get(host, port);
        return .{
            .pool = pool,
            .host = host,
            .stream = stream,
        };
    }

    pub fn getStream(self: *ManagedConnection) !*TcpStream {
        if (self.stream) |*s| {
            return s;
        }
        return error.ConnectionClosed;
    }

    pub fn deinit(self: *ManagedConnection) void {
        if (self.stream) |stream| {
            self.pool.release(self.host, stream) catch {
                // If release fails, close the connection
                var mutable_stream = stream;
                mutable_stream.close();
            };
            self.stream = null;
        }
    }
};

test "ConnectionPool - basic operations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var pool = ConnectionPool.initWithIo(std.testing.io, allocator, .{});
    defer pool.deinit();

    const stats = pool.getStats();
    try testing.expectEqual(@as(usize, 0), stats.total_connections);
}

test "ConnectionPool - resolves, connects, and reuses a live stream" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var listener = try network.TcpListener.bindLocalhostWithIo(testing.io, 0);
    defer listener.deinit();

    var pool = ConnectionPool.initWithIo(testing.io, allocator, .{});
    defer pool.deinit();

    const first = try pool.get("localhost", listener.address.getPort());
    const handle = first.stream.socket.handle;
    try pool.release("localhost", first);

    const second = try pool.get("localhost", listener.address.getPort());
    try testing.expectEqual(handle, second.stream.socket.handle);
    try pool.release("localhost", second);

    const stats = pool.getStats();
    try testing.expectEqual(@as(usize, 1), stats.total_hosts);
    try testing.expectEqual(@as(usize, 1), stats.total_connections);
    try testing.expectEqual(@as(usize, 0), stats.active_connections);
    try testing.expectEqual(@as(usize, 1), stats.idle_connections);
}
