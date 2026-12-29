//! TLS for the connections of `Bun.serve`: a session of zig-tls between a
//! non-blocking socket and the HTTP server in tool_app_host.zig.
const std = @import("std");
const tls = @import("zig_tls");
const engine = @import("tool_tls_engine.zig");

const c = std.c;
const Allocator = std.mem.Allocator;
const Context = tls.Context;
const Session = tls.Session;
const gpa = std.heap.smp_allocator;

pub const Options = struct {
    /// The server, and each of its connections. All are on one thread.
    refs: usize = 1,
    arena: std.heap.ArenaAllocator,
    /// For clients that ask for no name, or for one that nobody has here.
    default: Policy,
    names: []const Name,

    /// What a client gets to see, and what it has to show.
    const Policy = struct { context: *Context, request_cert: bool, require_cert: bool, alpn: []const u8 };
    const Name = struct { name: []const u8, policy: Policy };

    /// Contexts go by the numbers that JavaScript has for them.
    const Description = struct {
        context: u32,
        request_cert: bool,
        require_cert: bool,
        /// Protocols, each behind the byte of its length.
        alpn: []const u8,
        names: []const struct { name: []const u8, context: u32, request_cert: bool, require_cert: bool, alpn: []const u8 },
    };

    fn policyOf(given: anytype) error{InvalidArgument}!Policy {
        return .{
            .context = engine.contextOf(given.context) orelse return error.InvalidArgument,
            .request_cert = given.request_cert,
            .require_cert = given.require_cert,
            .alpn = given.alpn,
        };
    }

    pub fn parse(text: []const u8) error{ OutOfMemory, InvalidArgument }!*Options {
        const self = try gpa.create(Options);
        self.arena = .init(gpa);
        self.refs = 1;
        errdefer {
            self.arena.deinit();
            gpa.destroy(self);
        }
        const arena = self.arena.allocator();
        const given = std.json.parseFromSliceLeaky(Description, arena, text, .{ .allocate = .alloc_always }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArgument;
        const names = try arena.alloc(Name, given.names.len);
        for (given.names, names) |from, *to| to.* = .{
            .name = std.mem.trimEnd(u8, try std.ascii.allocLowerString(arena, from.name), "."),
            .policy = try policyOf(from),
        };
        self.default = try policyOf(given);
        self.names = names;
        _ = self.default.context.ref();
        for (names) |entry| _ = entry.policy.context.ref();
        return self;
    }

    pub fn unref(self: *Options) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        self.default.context.unref();
        for (self.names) |entry| entry.policy.context.unref();
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// A `*` stands for one label. The name with its first `*` furthest to the right fits best, and of the same name the last one counts.
    fn find(self: *const Options, asked: []const u8) ?*const Policy {
        var buf: [256]u8 = undefined;
        if (asked.len == 0 or asked.len > buf.len) return null;
        const name = std.mem.cutSuffix(u8, std.ascii.lowerString(&buf, asked), ".") orelse buf[0..asked.len];
        var best: ?*const Policy = null;
        var least: u256 = 0;
        for (self.names) |*entry| {
            const stars = wildcards(entry.name, name) orelse continue;
            if (best != null and stars > least) continue;
            best = &entry.policy;
            least = stars;
        }
        return best;
    }

    /// Which labels of `pattern` are a `*`, the first in the highest bit, or null if it does not fit `name`.
    fn wildcards(pattern: []const u8, name: []const u8) ?u256 {
        var labels = std.mem.splitScalar(u8, name, '.');
        var parts = std.mem.splitScalar(u8, pattern, '.');
        var stars: u256 = 0;
        while (labels.next()) |label| {
            const part = parts.next() orelse return null;
            const star = !std.mem.eql(u8, part, label);
            if (star and !std.mem.eql(u8, part, "*")) return null;
            stars = stars << 1 | @intFromBool(star);
        }
        return if (parts.next() == null) stars else null;
    }
};

pub const Connection = struct {
    session: *Session,
    options: *Options,

    pub const Read = union(enum) {
        /// Never 0.
        bytes: usize,
        again,
        /// The peer said that nothing follows.
        end,
        /// Something went wrong, or the connection ended without a word. Anybody on the way may have cut it, so
        /// what came before is not to be taken for all there is.
        failed,
    };

    pub fn init(options: *Options) Allocator.Error!Connection {
        const session = try Session.create(gpa, .server, options.default.context, .{
            .alpn = options.default.alpn,
            .ask_sni = options.names.len > 0,
            .request_cert = options.default.request_cert,
            .require_cert = options.default.require_cert,
        });
        session.start();
        options.refs += 1;
        return .{ .session = session, .options = options };
    }

    /// Says goodbye, as far as the socket takes it now.
    pub fn deinit(self: *Connection, fd: c_int) void {
        // Not during the handshake: to who sent nothing yet it would be plain text.
        if (self.session.connected() and !self.isRefused()) self.session.shutdown();
        if (fd >= 0) _ = self.flush(fd);
        self.session.destroy();
        self.options.unref();
    }

    /// The number of the session for JavaScript, which has it from now on.
    pub fn detach(self: *Connection) Allocator.Error!u32 {
        const number = try engine.adopt(self.session);
        self.options.unref();
        return number;
    }

    /// Encrypted bytes that the socket had no room for.
    pub fn unsent(self: *const Connection) usize {
        // A client that was turned down does not get to see its handshake end.
        return if (self.isRefused()) 0 else self.session.out.slice().len;
    }

    /// What `read` gives without asking the socket.
    pub fn buffered(self: *const Connection) usize {
        return self.session.plain.slice().len;
    }

    pub fn read(self: *Connection, fd: c_int, out: []u8) Read {
        const session = self.session;
        while (true) {
            if (self.isRefused()) return .failed;
            const plain = session.plain.slice();
            if (plain.len > 0) {
                const count = @min(plain.len, out.len);
                @memcpy(out[0..count], plain[0..count]);
                session.plain.consume(gpa, count);
                return .{ .bytes = count };
            }
            if (session.failure != null) return .failed;
            if (session.read_closed) return .end;
            switch (self.receive(fd)) {
                .more => {},
                .again => return .again,
                .closed => return .failed,
            }
        }
    }

    /// Whether the peer is still there. What it sends meanwhile is kept for `read`.
    pub fn isOpen(self: *Connection, fd: c_int) bool {
        const session = self.session;
        while (true) {
            if (session.failure != null or session.read_closed or self.isRefused()) return false;
            if (session.plain.slice().len > 64 * 1024) return true;
            switch (self.receive(fd)) {
                .more => {},
                .again => return true,
                .closed => return false,
            }
        }
    }

    fn receive(self: *Connection, fd: c_int) enum { more, again, closed } {
        const session = self.session;
        var cipher: [32 * 1024]u8 = undefined;
        const n = while (true) {
            const n = c.read(fd, &cipher, cipher.len);
            if (n >= 0) break n;
            switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return .again,
                else => return .closed,
            }
        };
        if (n == 0) return .closed;
        session.feed(cipher[0..@intCast(n)]);
        if (session.wait == .sni) {
            const policy = self.options.find(session.server_name) orelse &self.options.default;
            // On top of what the default asks for.
            if (policy.request_cert) session.options.request_cert = true;
            if (policy.require_cert) session.options.require_cert = true;
            gpa.free(session.options.alpn);
            session.options.alpn = "";
            session.options.alpn = gpa.dupe(u8, policy.alpn) catch return .closed;
            session.resolveSni(policy.context);
        }
        return if (self.flush(fd)) .more else .closed;
    }

    /// How much of `bytes` it took, or null once the connection is broken.
    pub fn write(self: *Connection, fd: c_int, bytes: []const u8) ?usize {
        const session = self.session;
        var done: usize = 0;
        while (true) {
            if (!self.flush(fd) or session.failure != null or self.isRefused()) return null;
            if (done == bytes.len or !session.connected() or self.unsent() > 0) return done;
            const count = @min(bytes.len - done, 128 * 1024);
            session.write(bytes[done..][0..count]) catch return null;
            done += count;
        }
    }

    /// Whether the socket is still good. What does not fit now stays.
    pub fn flush(self: *Connection, fd: c_int) bool {
        while (self.unsent() > 0) {
            const out = self.session.out.slice();
            const n = c.write(fd, out.ptr, out.len);
            if (n < 0) switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return true,
                else => return false,
            };
            self.session.out.consume(gpa, @intCast(n));
        }
        return true;
    }

    /// Who came without a certificate got no further than that. This is for a certificate that nobody here trusts.
    fn isRefused(self: *const Connection) bool {
        const session = self.session;
        return session.options.require_cert and session.connected() and session.verify_code != .ok;
    }
};
