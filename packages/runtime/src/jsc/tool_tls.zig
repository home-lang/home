//! Encrypts connections for `node:tls` and everything on top of it.
//!
//! `connect` takes over a connected socket and returns the other end of a
//! private socket pair, which carries the same conversation in the clear. The
//! event loop polls that end like any other socket. A thread per connection
//! does the handshake and the encryption. It writes one byte when the handshake
//! ended, and `result` then tells how.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("extern_fns.zig");
const opaques = @import("opaques.zig");
const Client = @import("tool_tls_client.zig");

const c = std.c;
const tls = std.crypto.tls;
const Bundle = std.crypto.Certificate.Bundle;
const JSContextRef = opaques.JSContextRef;
const JSObject = opaques.JSObject;
const JSValue = opaques.JSValue;

extern "c" fn socketpair(domain: c_int, sock_type: c_int, protocol: c_int, sv: *[2]c_int) c_int;

const gpa = std.heap.smp_allocator;
const O_NONBLOCK: c_int = if (builtin.os.tag == .macos) 0x0004 else 0x0800;
const NO_SIGNAL: c_int = if (builtin.os.tag == .linux) 0x4000 else 0;
const NO_SIGPIPE_OPTION: c_int = 0x1022;

pub const Session = struct {
    /// Held by the thread and by JavaScript.
    references: std.atomic.Value(u8) = .init(2),
    /// JavaScript closed its end and does not wait for the peer.
    released: std.atomic.Value(bool) = .init(false),

    /// The connection, and the end of the pair that the thread uses.
    net: c_int,
    plain: c_int,

    server_name: []const u8,
    verify_name: []const u8,
    alpn: []const u8,
    /// Roots instead of, and in addition to, those of the system.
    ca: ?[]const u8,
    extra_ca: ?[]const u8,
    authorize: bool,

    /// Only for the thread.
    announced: bool = false,
    /// Set before the byte that announces it, and after that only `failure`.
    report: Client.Report = .{ .gpa = gpa },
    version: tls.ProtocolVersion = .tls_1_3,
    alert: ?tls.Alert = null,
    /// Static text, so that both threads can read it.
    failure: std.atomic.Value(?[*:0]const u8) = .init(null),

    fn drop(session: *Session) void {
        if (session.references.fetchSub(1, .acq_rel) != 1) return;
        session.report.deinit();
        gpa.free(session.server_name);
        gpa.free(session.verify_name);
        gpa.free(session.alpn);
        if (session.ca) |text| gpa.free(text);
        if (session.extra_ca) |text| gpa.free(text);
        gpa.destroy(session);
    }

    pub fn run(session: *Session) void {
        defer session.drop();
        defer {
            _ = c.close(session.net);
            _ = c.close(session.plain);
        }
        session.converse() catch |err| session.failure.store(@errorName(err).ptr, .release);
        if (!session.announced) session.announce();
    }

    fn converse(session: *Session) !void {
        var bundle: Bundle = .empty;
        defer bundle.deinit(gpa);
        const roots = try session.trusted(&bundle);

        var threaded = std.Io.Threaded.init(gpa, .{});
        defer threaded.deinit();
        const io = threaded.io();

        const buffers = try gpa.create([4][Client.min_buffer_len]u8);
        defer gpa.destroy(buffers);
        var input: Input = .{ .session = session, .interface = .{
            .vtable = &.{ .stream = Input.stream },
            .buffer = &buffers[0],
            .seek = 0,
            .end = 0,
        } };
        var output: Output = .{ .session = session, .interface = .{
            .vtable = &.{ .drain = Output.drain },
            .buffer = &buffers[1],
        } };
        defer output.pending.deinit(gpa);

        var entropy: [Client.Options.entropy_len]u8 = undefined;
        try io.randomSecure(&entropy);
        defer std.crypto.secureZero(u8, &entropy);
        var alert: tls.Alert = undefined;
        var client = Client.init(&input.interface, &output.interface, .{
            .server_name = session.server_name,
            .verify_name = session.verify_name,
            .ca = roots,
            .authorize = session.authorize,
            .alpn = session.alpn,
            .report = &session.report,
            .read_buffer = &buffers[2],
            .write_buffer = &buffers[3],
            .entropy = &entropy,
            .realtime_now = std.Io.Clock.real.now(io),
            .alert = &alert,
        }) catch |err| switch (err) {
            error.TlsAlert => {
                session.alert = alert;
                return err;
            },
            error.ReadFailed => return input.failure orelse err,
            error.WriteFailed => return output.failure orelse err,
            else => |e| return e,
        };
        session.version = client.tls_version;
        output.waits = false;
        session.announce();
        try session.relay(&client, &input, &output);
    }

    fn announce(session: *Session) void {
        session.announced = true;
        _ = c.send(session.plain, "\x01", 1, NO_SIGNAL);
    }

    fn trusted(session: *Session, own: *Bundle) !*const Bundle {
        if (session.ca == null and session.extra_ca == null) return systemRoots();
        if (session.ca == null) {
            const system = try systemRoots();
            try own.bytes.appendSlice(gpa, system.bytes.items);
            // The keys point into the bytes, which are the same in both.
            var roots = system.map.iterator();
            try own.map.ensureTotalCapacityContext(gpa, system.map.count(), .{ .cb = own });
            while (roots.next()) |root| own.map.putAssumeCapacityContext(root.key_ptr.*, root.value_ptr.*, .{ .cb = own });
        }
        for ([_]?[]const u8{ session.ca, session.extra_ca }) |text| try addPem(own, text orelse continue);
        return own;
    }

    fn relay(session: *Session, client: *Client, input: *Input, output: *Output) !void {
        const clear = &client.reader;
        var message: [tls.max_ciphertext_inner_record_len]u8 = undefined;
        // What each side is done sending.
        var peer_done = false;
        var own_done = false;
        var own_sent = false;
        while (true) {
            // Everything that is complete goes on before waiting for more.
            if (!peer_done and clear.bufferedLen() == 0 and hasRecord(&input.interface)) {
                clear.fillMore() catch |err| switch (err) {
                    error.EndOfStream => peer_done = true,
                    error.ReadFailed => return readFailure(client, input),
                };
                if (client.eof()) peer_done = true;
                if (peer_done) _ = c.shutdown(session.plain, c.SHUT.WR);
                try output.interface.flush();
                continue;
            }
            if (own_done and !own_sent and output.pending.items.len == 0) {
                own_sent = true;
                _ = c.shutdown(session.net, c.SHUT.WR);
            }
            if (own_sent and (peer_done or session.released.load(.acquire))) return;

            var fds = [_]c.pollfd{ .{ .fd = session.net, .events = 0, .revents = 0 }, .{ .fd = session.plain, .events = 0, .revents = 0 } };
            if (!peer_done and clear.bufferedLen() == 0) fds[0].events |= c.POLL.IN;
            if (output.pending.items.len > 0) fds[0].events |= c.POLL.OUT;
            if (!own_done and output.pending.items.len == 0) fds[1].events |= c.POLL.IN;
            if (clear.bufferedLen() > 0) fds[1].events |= c.POLL.OUT;
            // A descriptor without events still reports that it hung up.
            for (&fds) |*entry| if (entry.events == 0) {
                entry.fd = -1;
            };
            // Once its end is closed, only `released` tells that JavaScript is gone.
            if (c.poll(&fds, fds.len, if (own_done) 500 else -1) < 0) {
                if (c.errno(-1) == .INTR) continue;
                return error.Unexpected;
            }

            if (fds[1].revents & (c.POLL.OUT | c.POLL.ERR | c.POLL.HUP) != 0 and clear.bufferedLen() > 0) {
                const bytes = clear.buffered();
                const sent = c.send(session.plain, bytes.ptr, bytes.len, NO_SIGNAL);
                if (sent > 0) clear.toss(@intCast(sent)) else if (!wouldBlock()) clear.tossBuffered();
            }
            if (fds[0].revents & (c.POLL.OUT | c.POLL.ERR | c.POLL.HUP) != 0 and output.pending.items.len > 0) try output.send();
            if (fds[0].revents & (c.POLL.IN | c.POLL.ERR | c.POLL.HUP) != 0 and fds[0].events & c.POLL.IN != 0) {
                input.interface.fillMore() catch |err| switch (err) {
                    // Without a close_notify: someone may have cut the conversation short.
                    error.EndOfStream => {
                        if (input.interface.bufferedLen() > 0) return error.TlsConnectionTruncated;
                        peer_done = true;
                        _ = c.shutdown(session.plain, c.SHUT.WR);
                    },
                    error.ReadFailed => return readFailure(client, input),
                };
            }
            if (fds[1].revents & (c.POLL.IN | c.POLL.ERR | c.POLL.HUP) != 0 and fds[1].events & c.POLL.IN != 0) {
                const count = c.recv(session.plain, &message, message.len, 0);
                if (count > 0) {
                    try client.writer.writeAll(message[0..@intCast(count)]);
                    try client.writer.flush();
                    try output.interface.flush();
                    std.crypto.secureZero(u8, message[0..@intCast(count)]);
                } else if (count == 0 or !wouldBlock()) {
                    own_done = true;
                    try client.end();
                    try output.interface.flush();
                }
            }
        }
    }

    fn readFailure(client: *Client, input: *Input) anyerror {
        if (client.read_err) |err| return err;
        return input.failure orelse error.ReadFailed;
    }

    fn hasRecord(input: *std.Io.Reader) bool {
        const bytes = input.buffered();
        if (bytes.len < tls.record_header_len) return false;
        const length = std.mem.readInt(u16, bytes[3..5], .big);
        // The client refuses one that is too long, and has to see it for that.
        return length > tls.max_ciphertext_len or bytes.len >= tls.record_header_len + @as(usize, length);
    }

    /// Waits during the handshake, unless JavaScript gave up on it.
    fn wait(session: *Session, events: c_short) !void {
        while (true) {
            if (session.released.load(.acquire)) return error.Canceled;
            var fds = [_]c.pollfd{.{ .fd = session.net, .events = events, .revents = 0 }};
            const ready = c.poll(&fds, 1, 250);
            if (ready > 0) return;
            if (ready < 0 and c.errno(-1) != .INTR) return error.Unexpected;
        }
    }
};

const Input = struct {
    interface: std.Io.Reader,
    session: *Session,
    failure: ?anyerror = null,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const input: *Input = @alignCast(@fieldParentPtr("interface", r));
        const target = limit.slice(try w.writableSliceGreedy(1));
        while (true) {
            const count = c.recv(input.session.net, target.ptr, target.len, 0);
            if (count > 0) {
                w.advance(@intCast(count));
                return @intCast(count);
            }
            if (count == 0) return error.EndOfStream;
            if (wouldBlock()) {
                input.session.wait(c.POLL.IN) catch |err| {
                    input.failure = err;
                    return error.ReadFailed;
                };
                continue;
            }
            input.failure = connectionError();
            return error.ReadFailed;
        }
    }
};

const Output = struct {
    interface: std.Io.Writer,
    session: *Session,
    /// What the socket did not take yet.
    pending: std.ArrayList(u8) = .empty,
    /// During the handshake. Later on the peer may wait for its own data to be
    /// read before it reads any.
    waits: bool = true,
    failure: ?anyerror = null,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const output: *Output = @alignCast(@fieldParentPtr("interface", w));
        return output.take(data, splat) catch |err| {
            output.failure = err;
            return error.WriteFailed;
        };
    }

    fn take(output: *Output, data: []const []const u8, splat: usize) !usize {
        const w = &output.interface;
        try output.pending.appendSlice(gpa, w.buffered());
        w.end = 0;
        var count: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try output.pending.appendSlice(gpa, bytes);
            count += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try output.pending.appendSlice(gpa, last);
        count += last.len * splat;
        try output.send();
        while (output.waits and output.pending.items.len > 0) {
            try output.session.wait(c.POLL.OUT);
            try output.send();
        }
        return count;
    }

    fn send(output: *Output) !void {
        const bytes = output.pending.items;
        var done: usize = 0;
        while (done < bytes.len) {
            const count = c.send(output.session.net, bytes[done..].ptr, bytes.len - done, NO_SIGNAL);
            if (count < 0) {
                if (wouldBlock()) break;
                return connectionError();
            }
            done += @intCast(count);
        }
        output.pending.replaceRangeAssumeCapacity(0, done, &.{});
    }
};

fn wouldBlock() bool {
    return switch (c.errno(-1)) {
        .AGAIN, .INTR => true,
        else => false,
    };
}

fn connectionError() anyerror {
    return switch (c.errno(-1)) {
        .CONNRESET => error.ConnectionResetByPeer,
        .PIPE => error.BrokenPipe,
        .TIMEDOUT => error.ConnectionTimedOut,
        else => error.Unexpected,
    };
}

/// Loaded once, and not changed after that.
var system_roots: Bundle = .empty;
var system_state: enum { unread, read, failed } = .unread;
var system_lock: c.pthread_mutex_t = .{};

fn systemRoots() !*const Bundle {
    _ = c.pthread_mutex_lock(&system_lock);
    defer _ = c.pthread_mutex_unlock(&system_lock);
    if (system_state == .unread) {
        var threaded = std.Io.Threaded.init(gpa, .{});
        defer threaded.deinit();
        const io = threaded.io();
        system_state = if (system_roots.rescan(gpa, io, std.Io.Clock.real.now(io))) .read else |_| .failed;
    }
    return if (system_state == .read) &system_roots else error.CertificateBundleLoadFailure;
}

fn addPem(bundle: *Bundle, text: []const u8) !void {
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    var rest = text;
    while (std.mem.indexOf(u8, rest, begin)) |at| {
        const length = std.mem.indexOf(u8, rest[at..], end) orelse return error.MissingEndCertificateMarker;
        const encoded = rest[at + begin.len .. at + length];
        rest = rest[at + length + end.len ..];
        const from: u32 = @intCast(bundle.bytes.items.len);
        const target = try bundle.bytes.addManyAsSlice(gpa, encoded.len);
        const count = try decoder.decode(target, encoded);
        bundle.bytes.items.len = from + count;
        // An expired root is no reason to refuse the others.
        try bundle.parseCert(gpa, from, 0);
    }
}

fn textOf(ctx: *JSContextRef, value: ?*JSValue) !?[]u8 {
    const given = value orelse return null;
    if (api.JSValueIsUndefined(ctx, given) or api.JSValueIsNull(ctx, given)) return null;
    const string = api.JSValueToStringCopy(ctx, given, null) orelse return error.OutOfMemory;
    defer api.JSStringRelease(string);
    const buffer = try gpa.alloc(u8, api.JSStringGetMaximumUTF8CStringSize(string));
    const written = api.JSStringGetUTF8CString(string, buffer.ptr, buffer.len);
    return try gpa.realloc(buffer, written -| 1);
}

/// Those that JavaScript has not released, by the number it knows them by.
threadlocal var sessions: std.AutoHashMapUnmanaged(u32, *Session) = .empty;
threadlocal var last_session: u32 = 0;

fn numberOf(ctx: *JSContextRef, count: usize, args: [*c]const ?*JSValue) u32 {
    if (count < 1) return 0;
    const number = api.JSValueToNumber(ctx, args[0], null);
    return if (number >= 1 and number <= std.math.maxInt(u32)) @intFromFloat(number) else 0;
}

fn sessionOf(ctx: *JSContextRef, count: usize, args: [*c]const ?*JSValue) ?*Session {
    return sessions.get(numberOf(ctx, count, args));
}

/// `connect(fd, serverName, verifyName, alpn, ca, extraCa, authorize)`, where
/// `alpn` has one character per byte. Returns `[fd, session]`,
/// or null, in which case the socket is still the caller's.
fn connect(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, count: usize, args: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    return start(cx, args[0..count]) catch api.JSValueMakeNull(cx);
}

fn start(ctx: *JSContextRef, args: []const ?*JSValue) !*JSValue {
    if (args.len < 7) return error.InvalidArguments;
    const net: c_int = @intFromFloat(api.JSValueToNumber(ctx, args[0], null));
    if (net < 0) return error.InvalidArguments;

    var ends: [2]c_int = undefined;
    if (socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends) != 0) return error.SystemResources;
    errdefer for (ends) |fd| {
        _ = c.close(fd);
    };
    for (ends) |fd| {
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        const flags = c.fcntl(fd, c.F.GETFL);
        if (flags >= 0) _ = c.fcntl(fd, c.F.SETFL, flags | O_NONBLOCK);
        if (comptime builtin.os.tag == .macos) {
            const one: c_int = 1;
            _ = c.setsockopt(fd, c.SOL.SOCKET, NO_SIGPIPE_OPTION, &one, @sizeOf(c_int));
        }
    }

    try sessions.ensureUnusedCapacity(gpa, 1);
    const session = try gpa.create(Session);
    session.* = .{
        .net = net,
        .plain = ends[1],
        .server_name = &.{},
        .verify_name = &.{},
        .alpn = &.{},
        .ca = null,
        .extra_ca = null,
        .authorize = api.JSValueToBoolean(ctx, args[6]),
    };
    errdefer {
        session.drop();
        session.drop();
    }
    session.server_name = try textOf(ctx, args[1]) orelse &.{};
    session.verify_name = try textOf(ctx, args[2]) orelse &.{};
    session.alpn = try latin1(try textOf(ctx, args[3]) orelse &.{});
    session.ca = try textOf(ctx, args[4]);
    session.extra_ca = try textOf(ctx, args[5]);
    if (session.server_name.len > 255 or session.alpn.len > 4096) return error.InvalidArguments;

    var pair = [_]?*JSValue{ api.JSValueMakeNumber(ctx, @floatFromInt(ends[0])), api.JSValueMakeNumber(ctx, @floatFromInt(last_session +% 1)) };
    const both = api.JSObjectMakeArray(ctx, pair.len, &pair, null) orelse return error.OutOfMemory;

    const thread = try std.Thread.spawn(.{ .stack_size = 4 * 1024 * 1024 }, Session.run, .{session});
    thread.detach();
    last_session +%= 1;
    sessions.putAssumeCapacity(last_session, session);
    return @ptrCast(both);
}

/// The bytes behind a string with one character per byte.
fn latin1(text: []u8) ![]u8 {
    var view = (try std.unicode.Utf8View.init(text)).iterator();
    var length: usize = 0;
    while (view.nextCodepoint()) |code| : (length += 1) text[length] = std.math.cast(u8, code) orelse return error.InvalidArguments;
    return if (text.len == 0) text else gpa.realloc(text, length);
}

/// How the handshake ended, as JSON. Only after it was announced.
fn result(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, count: usize, args: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const session = sessionOf(cx, count, args) orelse return api.JSValueMakeNull(cx);
    return describe(cx, session) catch api.JSValueMakeNull(cx);
}

fn describe(ctx: *JSContextRef, session: *Session) !*JSValue {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const report = &session.report;

    var chain: std.ArrayList([]const u8) = .empty;
    var rest: []const u8 = report.chain.items;
    while (rest.len >= 3) {
        const length = std.mem.readInt(u24, rest[0..3], .big);
        const encoder = std.base64.standard.Encoder;
        const target = try arena.alloc(u8, encoder.calcSize(length));
        try chain.append(arena, encoder.encode(target, rest[3..][0..length]));
        rest = rest[3 + @as(usize, length) ..];
    }
    const json = try std.json.Stringify.valueAlloc(arena, .{
        .failure = nameOf(session),
        .alert = if (session.alert) |alert| std.enums.tagName(tls.Alert.Description, alert.description) else null,
        .unauthorized = if (report.unauthorized) |err| @errorName(err) else null,
        .version = if (session.version == .tls_1_2) "TLSv1.2" else "TLSv1.3",
        .cipher = if (report.cipher) |cipher| std.enums.tagName(tls.CipherSuite, cipher) else null,
        .alpn = report.alpn.items,
        .certificateRequested = report.certificate_requested,
        .chain = chain.items,
    }, .{});
    const string = api.JSStringCreateWithUTF8CString(try arena.dupeSentinel(u8, json, 0)) orelse return error.OutOfMemory;
    defer api.JSStringRelease(string);
    return api.JSValueMakeString(ctx, string) orelse error.OutOfMemory;
}

fn nameOf(session: *Session) ?[]const u8 {
    return std.mem.span(session.failure.load(.acquire) orelse return null);
}

/// Why the conversation broke off, or null when it ended properly.
fn failureOf(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, count: usize, args: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const session = sessionOf(cx, count, args) orelse return api.JSValueMakeNull(cx);
    const name = session.failure.load(.acquire) orelse return api.JSValueMakeNull(cx);
    const string = api.JSStringCreateWithUTF8CString(name) orelse return api.JSValueMakeNull(cx);
    defer api.JSStringRelease(string);
    return api.JSValueMakeString(cx, string);
}

/// JavaScript is done with the session. What it wrote is still sent.
fn release(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, count: usize, args: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (sessions.fetchRemove(numberOf(cx, count, args))) |entry| {
        const session = entry.value;
        session.released.store(true, .release);
        session.drop();
    }
    return api.JSValueMakeUndefined(cx);
}

pub const functions = .{
    .{ "tlsConnect", connect },
    .{ "tlsResult", result },
    .{ "tlsFailure", failureOf },
    .{ "tlsRelease", release },
};
