//! TLS for `node:tls`, `Bun.listen`, `Bun.serve` and everything on top of them,
//! by zig-tls. A connection is a state machine in memory: its owner moves bytes
//! between it and a socket, or whatever else carries them, so that one event
//! loop serves any number of connections without a thread for each.
//!
//! JavaScript gets `__home_tool_tls_native`, whose functions take the number of
//! a context or of a session. Contexts are immutable and shared; numbers are for
//! one thread. Zig code uses `Session` and `Context` directly, as tool_tls_serve.zig
//! does.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("extern_fns.zig");
const opaques = @import("opaques.zig");
const callback = @import("callback.zig");
const tls = @import("zig_tls");

const c = std.c;
const Allocator = std.mem.Allocator;
const JSContextRef = opaques.JSContextRef;
const JSObject = opaques.JSObject;
const JSValue = opaques.JSValue;

pub const Session = tls.Session;
pub const Context = tls.Context;
pub const Options = tls.Options;
pub const ContextOptions = tls.context.Options;
const Store = tls.verify.Store;
const Certificate = tls.x509.Certificate;

const gpa = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;

// Roots.

/// Mozilla's, as Bun ships them: a count, the offsets of the certificates and of
/// their end, all u32 in little endian, and the certificates in DER.
const bundled = @embedFile("tool_tls_roots.der");

fn bundledCount() usize {
    return std.mem.readInt(u32, bundled[0..4], .little);
}

fn bundledRoot(i: usize) []const u8 {
    const at = struct {
        fn at(n: usize) usize {
            return std.mem.readInt(u32, bundled[4 + 4 * n ..][0..4], .little);
        }
    }.at;
    const base = 4 + 4 * (bundledCount() + 1);
    return bundled[base + at(i) .. base + at(i + 1)];
}

var default_store: std.atomic.Value(?*Store) = .init(null);

/// The roots of the runtime, of the system's OpenSSL, and of NODE_EXTRA_CA_CERTS.
pub fn defaultStore() Allocator.Error!*Store {
    if (default_store.load(.acquire)) |store| return store;
    const store = try Store.create(gpa);
    errdefer store.unref();
    for (0..bundledCount()) |i| try addDer(store, bundledRoot(i));
    try addFile(store, env("SSL_CERT_FILE") orelse "/etc/ssl/cert.pem");
    try addDirectory(store, env("SSL_CERT_DIR") orelse "/etc/ssl/certs");
    try addExtra(store);
    // Another thread may have been quicker.
    if (default_store.cmpxchgStrong(null, store, .acq_rel, .acquire)) |winner| {
        store.unref();
        return winner.?;
    }
    return store;
}

fn env(name: [*:0]const u8) ?[]const u8 {
    const value = std.mem.span(c.getenv(name) orelse return null);
    return if (value.len == 0) null else value;
}

fn addDer(store: *Store, der: []const u8) Allocator.Error!void {
    const cert = Certificate.create(gpa, der) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory;
    try store.add(cert);
}

/// Files without certificates, and certificates that cannot be read, are none.
fn addFile(store: *Store, path: []const u8) Allocator.Error!void {
    const text = try readFile(path) orelse return;
    defer gpa.free(text);
    var it: tls.pem.Iterator = .{ .text = text };
    while (true) {
        const cert = tls.context.nextCertificate(gpa, &it) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.BAD_END_LINE) return;
            continue;
        } orelse return;
        try store.add(cert);
    }
}

extern "c" fn strerror(number: c_int) [*:0]const u8;

var extra_warned: std.atomic.Value(bool) = .init(false);

fn addExtra(store: *Store) Allocator.Error!void {
    const list = try readExtra();
    defer freeCertificates(list);
    for (list) |cert| try store.add(cert.ref());
}

fn freeCertificates(list: []const *Certificate) void {
    for (list) |cert| cert.unref();
    gpa.free(list);
}

/// Those of NODE_EXTRA_CA_CERTS: all of the file or, with a warning, none.
fn readExtra() Allocator.Error![]const *Certificate {
    const path = env("NODE_EXTRA_CA_CERTS") orelse return &.{};
    var buf: [256]u8 = undefined;
    // Node's word for a file that is not there, Bun's for one that says nothing useful.
    var ignoring: []const u8 = "Ignoring";
    const reason = reason: {
        const text = try readFile(path) orelse break :reason std.mem.span(strerror(c._errno().*));
        ignoring = "ignoring";
        defer gpa.free(text);
        var list: std.ArrayList(*Certificate) = .empty;
        defer {
            for (list.items) |cert| cert.unref();
            list.deinit(gpa);
        }
        var it: tls.pem.Iterator = .{ .text = text };
        while (tls.context.nextCertificate(gpa, &it) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            break :reason describe(err, &buf);
        }) |cert| {
            errdefer cert.unref();
            try list.append(gpa, cert);
        }
        if (list.items.len == 0) break :reason describe(error.NO_START_LINE, &buf);
        return list.toOwnedSlice(gpa);
    };
    if (!extra_warned.swap(true, .acq_rel)) {
        std.debug.print("Warning: {s} extra certs from `{s}`, load failed: {s}\n", .{ ignoring, path, reason });
    }
    return &.{};
}

/// OpenSSL looks certificates up by the hash that names their file.
fn addDirectory(store: *Store, path: []const u8) Allocator.Error!void {
    var buf: [4096]u8 = undefined;
    const dir = c.opendir(std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return) orelse return;
    defer _ = c.closedir(dir);
    while (c.readdir(dir)) |entry| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
        if (name.len < 10 or name[8] != '.') continue;
        for (name[0..8]) |b| {
            if (!std.ascii.isHex(b)) break;
        } else {
            var file: [4096]u8 = undefined;
            try addFile(store, std.fmt.bufPrint(&file, "{s}/{s}", .{ path, name }) catch continue);
        }
    }
}

/// The roots that come with the system. Not those that an administrator added on macOS:
/// whether they are trusted is said elsewhere, and only Security.framework can tell.
fn addSystem(store: *Store) Allocator.Error!void {
    if (builtin.os.tag.isDarwin()) {
        const bytes = try readFile("/System/Library/Keychains/SystemRootCertificates.keychain") orelse return;
        defer gpa.free(bytes);
        return addKeychain(store, bytes);
    }
    for ([_][]const u8{
        "/etc/ssl/certs/ca-certificates.crt",                "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem", "/etc/pki/tls/cacert.pem",
        "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/ssl/cert.pem",
    }) |path| {
        try addFile(store, path);
        if (store.certificates.items.len > 0) return;
    }
}

/// A keychain is a header, a schema with the offsets of its tables, and tables with those of their records.
fn addKeychain(store: *Store, bytes: []const u8) Allocator.Error!void {
    const x509_certificates = 0x80001000;
    const record_header = 15 * 4;
    const word = struct {
        fn at(data: []const u8, offset: usize) usize {
            return if (offset + 4 <= data.len) std.mem.readInt(u32, data[offset..][0..4], .big) else 0;
        }
    }.at;
    if (!std.mem.startsWith(u8, bytes, "kych")) return;
    const schema = word(bytes, 12);
    for (0..@min(word(bytes, schema + 4), 256)) |i| {
        const table = schema + word(bytes, schema + 8 + 4 * i);
        if (word(bytes, table + 4) != x509_certificates) continue;
        for (0..@min(word(bytes, table + 8), 4096)) |n| {
            const offset = word(bytes, table + 7 * 4 + 4 * n);
            if (offset == 0) continue;
            const start = table + offset + record_header;
            const len = word(bytes, table + offset + 4 * 4);
            if (len > 0 and start + len <= bytes.len) try addDer(store, bytes[start..][0..len]);
        }
    }
}

fn readFile(path: []const u8) Allocator.Error!?[]u8 {
    var buf: [4096]u8 = undefined;
    const file = c.fopen(std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return null, "rb") orelse return null;
    defer _ = c.fclose(file);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (true) {
        const n = c.fread((try out.addManyAsSlice(gpa, 65536)).ptr, 1, 65536, file);
        out.items.len -= 65536 - n;
        if (n == 0) return try out.toOwnedSlice(gpa);
        if (out.items.len > 64 << 20) return try out.toOwnedSlice(gpa);
    }
}

// Contexts.

/// What Bun says when a context cannot be made.
pub fn describe(err: tls.context.Error, buf: []u8) []const u8 {
    return switch (err) {
        error.InvalidCa => "Invalid CA",
        error.InvalidCrl => "Failed to parse CRL",
        error.InvalidGroups => "Failed to set ECDH curve",
        error.InvalidTicketKey => "Invalid ticket key",
        error.OutOfMemory => "Out of memory",
        else => std.fmt.bufPrint(buf, "{f}", .{tls.Failure.of(err)}) catch unreachable,
    };
}

pub fn createContext(options: ContextOptions) tls.context.Error!*Context {
    if (options.ca == null) return Context.create(gpa, options, try defaultStore());
    const none = try Store.create(gpa);
    defer none.unref();
    return Context.create(gpa, options, none);
}

const Thread = struct {
    contexts: std.AutoHashMapUnmanaged(u32, *Context) = .empty,
    sessions: std.AutoHashMapUnmanaged(u32, *Session) = .empty,
    last: u32 = 0,

    fn number(t: *Thread) u32 {
        while (true) {
            t.last +%= 1;
            if (t.last != 0 and !t.contexts.contains(t.last) and !t.sessions.contains(t.last)) return t.last;
        }
    }
};

threadlocal var thread: Thread = .{};

/// The context behind a number that JavaScript has. It lives as long as that
/// number does; `ref` it to keep it.
pub fn contextOf(number: u32) ?*Context {
    return thread.contexts.get(number);
}

/// Gives `session` to JavaScript, by its number.
pub fn adopt(session: *Session) Allocator.Error!u32 {
    const number = thread.number();
    try thread.sessions.put(gpa, number, session);
    return number;
}

/// The engine of this thread is gone; another may follow, as with test files.
pub fn deinit() void {
    var sessions = thread.sessions.valueIterator();
    while (sessions.next()) |s| s.*.destroy();
    var contexts = thread.contexts.valueIterator();
    while (contexts.next()) |x| x.*.unref();
    thread.sessions.deinit(gpa);
    thread.contexts.deinit(gpa);
    thread = .{};
}

// JavaScript.

const Error = error{ OutOfMemory, InvalidArgument };

const Call = struct {
    ctx: *JSContextRef,
    list: []const ?*JSValue,
    arena: Allocator,

    fn number(call: *const Call, i: usize) u32 {
        if (i >= call.list.len) return 0;
        const value = api.JSValueToNumber(call.ctx, call.list[i], null);
        return if (value >= 0 and value <= std.math.maxInt(u32)) @trunc(value) else 0;
    }

    fn truth(call: *const Call, i: usize) bool {
        return i < call.list.len and api.JSValueToBoolean(call.ctx, call.list[i]);
    }

    fn isString(call: *const Call, i: usize) bool {
        return i < call.list.len and api.JSValueIsString(call.ctx, call.list[i]);
    }

    fn string(call: *const Call, i: usize) Error![]const u8 {
        if (i >= call.list.len) return error.InvalidArgument;
        const copy = api.JSValueToStringCopy(call.ctx, call.list[i], null) orelse return error.InvalidArgument;
        defer api.JSStringRelease(copy);
        const buf = try call.arena.alloc(u8, api.JSStringGetMaximumUTF8CStringSize(copy));
        return buf[0 .. api.JSStringGetUTF8CString(copy, buf.ptr, buf.len) -| 1];
    }

    /// The bytes of a Uint8Array, or none.
    fn bytes(call: *const Call, i: usize) []const u8 {
        if (i >= call.list.len or api.JSValueGetTypedArrayType(call.ctx, call.list[i], null) == .kJSTypedArrayTypeNone) return "";
        const object: *JSObject = @ptrCast(call.list[i].?);
        const len = api.JSObjectGetTypedArrayByteLength(call.ctx, object, null);
        if (len == 0) return "";
        const base = api.JSObjectGetTypedArrayBytesPtr(call.ctx, object, null) orelse return "";
        return @as([*]const u8, @ptrCast(base))[api.JSObjectGetTypedArrayByteOffset(call.ctx, object, null)..][0..len];
    }

    fn context(call: *const Call, i: usize) Error!*Context {
        return thread.contexts.get(call.number(i)) orelse error.InvalidArgument;
    }

    fn session(call: *const Call) Error!*Session {
        return thread.sessions.get(call.number(0)) orelse error.InvalidArgument;
    }

    fn undefinedValue(call: *const Call) ?*JSValue {
        return api.JSValueMakeUndefined(call.ctx);
    }

    fn makeNumber(call: *const Call, value: u32) ?*JSValue {
        return api.JSValueMakeNumber(call.ctx, @floatFromInt(value));
    }

    fn makeString(call: *const Call, text: []const u8) Error!?*JSValue {
        const copy = api.JSStringCreateWithUTF8CString(try call.arena.dupeSentinel(u8, text, 0)) orelse return error.OutOfMemory;
        defer api.JSStringRelease(copy);
        return api.JSValueMakeString(call.ctx, copy);
    }

    fn makeBytes(call: *const Call, data: []const u8) Error!?*JSValue {
        const array = api.JSObjectMakeTypedArray(call.ctx, .kJSTypedArrayTypeUint8Array, data.len, null) orelse return error.OutOfMemory;
        if (data.len > 0) {
            const target = api.JSObjectGetTypedArrayBytesPtr(call.ctx, array, null) orelse return error.OutOfMemory;
            @memcpy(@as([*]u8, @ptrCast(target))[0..data.len], data);
        }
        return @ptrCast(array);
    }

    fn makeArray(call: *const Call, certificates: []const *Certificate) Error!?*JSValue {
        const array = api.JSObjectMakeArray(call.ctx, 0, null, null) orelse return error.OutOfMemory;
        for (certificates, 0..) |cert, i| api.JSObjectSetPropertyAtIndex(call.ctx, array, @intCast(i), try call.makeBytes(cert.der), null);
        return @ptrCast(array);
    }

    fn json(call: *const Call, value: anytype) Error!?*JSValue {
        return call.makeString(try std.json.Stringify.valueAlloc(call.arena, value, .{}));
    }

    fn parse(call: *const Call, comptime T: type, i: usize) Error!T {
        return std.json.parseFromSliceLeaky(T, call.arena, try call.string(i), .{ .allocate = .alloc_always }) catch |err|
            if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArgument;
    }

    fn keepContext(call: *const Call, made: *Context) Error!?*JSValue {
        const id = thread.number();
        thread.contexts.put(gpa, id, made) catch |err| {
            made.unref();
            return err;
        };
        return call.makeNumber(id);
    }
};

/// What a session has for its owner, in the bits that every step returns.
const Status = struct {
    const output = 1;
    const plain = 2;
    const connected = 4;
    const wait_sni = 8;
    const wait_alpn = 16;
    const wait_verify = 32;
    const failed = 64;
    const read_closed = 128;
    const write_closed = 256;
    const keylog = 512;
    const rejected = 1024;

    fn of(s: *const Session) u32 {
        var bits: u32 = switch (s.wait) {
            .none => 0,
            .sni => wait_sni,
            .alpn => wait_alpn,
            .verify => wait_verify,
        };
        if (s.out.slice().len > 0) bits |= output;
        if (s.plain.slice().len > 0) bits |= plain;
        if (s.connected()) bits |= connected;
        if (s.failure != null) bits |= failed;
        if (s.read_closed) bits |= read_closed;
        if (s.write_closed) bits |= write_closed;
        if (s.keylog.slice().len > 0) bits |= keylog;
        if (s.rejected) bits |= rejected;
        // Above them, how many sessions there were to resume.
        return bits | @min(s.session_count, 0xffff) << 11;
    }
};

const functions = struct {
    /// (json) → number, or a string that says what is wrong.
    pub fn context(call: *const Call) Error!?*JSValue {
        const options = try call.parse(ContextOptions, 0);
        const made = createContext(options) catch |err| {
            var buf: [256]u8 = undefined;
            return call.makeString(describe(err, &buf));
        };
        return call.keepContext(made);
    }

    pub fn contextRelease(call: *const Call) Error!?*JSValue {
        if (thread.contexts.fetchRemove(call.number(0))) |entry| entry.value.unref();
        return call.undefinedValue();
    }

    /// (context, pem) → undefined, or a string that says what is wrong.
    pub fn contextAddCa(call: *const Call) Error!?*JSValue {
        const target = try call.context(0);
        target.addAuthority(try call.string(1)) catch |err| {
            var buf: [256]u8 = undefined;
            return call.makeString(describe(err, &buf));
        };
        return call.undefinedValue();
    }

    /// (context, other) → a context like the first with the identities of the other.
    pub fn contextWithIdentities(call: *const Call) Error!?*JSValue {
        return call.keepContext(try (try call.context(0)).withIdentities(try call.context(1)));
    }

    /// (bytes, passphrase) → JSON of `{ key, cert, ca }`, or of `{ error }`.
    pub fn pkcs12(call: *const Call) Error!?*JSValue {
        const parsed = tls.keys.Pkcs12.parse(call.arena, call.bytes(0), try call.string(1)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => call.json(.{ .@"error" = @errorName(err) }),
        };
        return call.json(.{ .key = parsed.key, .cert = parsed.cert, .ca = parsed.ca });
    }

    /// The roots that come with the runtime.
    pub fn roots(call: *const Call) Error!?*JSValue {
        const array = api.JSObjectMakeArray(call.ctx, 0, null, null) orelse return error.OutOfMemory;
        for (0..bundledCount()) |i| api.JSObjectSetPropertyAtIndex(call.ctx, array, @intCast(i), try call.makeBytes(bundledRoot(i)), null);
        return @ptrCast(array);
    }

    /// () → the certificates of NODE_EXTRA_CA_CERTS, as often as they are in there.
    pub fn certificates(call: *const Call) Error!?*JSValue {
        const list = try readExtra();
        defer freeCertificates(list);
        return call.makeArray(list);
    }

    /// () → the roots of the system.
    pub fn systemCertificates(call: *const Call) Error!?*JSValue {
        const store = try Store.create(gpa);
        defer store.unref();
        try addSystem(store);
        return call.makeArray(store.certificates.items);
    }

    /// (der) → JSON of what the certificate says, see `Description` in zig-tls.
    pub fn certificate(call: *const Call) Error!?*JSValue {
        const cert = Certificate.create(gpa, call.bytes(0)) catch return error.InvalidArgument;
        defer cert.unref();
        return call.json(tls.describe(call.arena, cert) catch return error.InvalidArgument);
    }

    /// (der) → the public key: a SubjectPublicKeyInfo for RSA, the point for a curve.
    pub fn certificateKey(call: *const Call) Error!?*JSValue {
        const cert = Certificate.create(gpa, call.bytes(0)) catch return error.InvalidArgument;
        defer cert.unref();
        const key = cert.key orelse return call.undefinedValue();
        return call.makeBytes(switch (key.type) {
            .rsa, .rsa_pss => cert.spki,
            else => key.bits,
        });
    }

    /// (is server, context, json, alpn, session) → number
    pub fn open(call: *const Call) Error!?*JSValue {
        var options = try call.parse(Options, 2);
        options.alpn = call.bytes(3);
        options.session = call.bytes(4);
        const s = try Session.create(gpa, if (call.truth(0)) .server else .client, try call.context(1), options);
        errdefer s.destroy();
        const id = thread.number();
        try thread.sessions.put(gpa, id, s);
        return call.makeNumber(id);
    }

    pub fn release(call: *const Call) Error!?*JSValue {
        if (thread.sessions.fetchRemove(call.number(0))) |entry| entry.value.destroy();
        return call.undefinedValue();
    }

    pub fn start(call: *const Call) Error!?*JSValue {
        (try call.session()).start();
        return status(call);
    }

    /// (session, ciphertext)
    pub fn feed(call: *const Call) Error!?*JSValue {
        (try call.session()).feed(call.bytes(1));
        return status(call);
    }

    /// (session, plain text) → status, or -1 when nothing can be written.
    pub fn write(call: *const Call) Error!?*JSValue {
        (try call.session()).write(call.bytes(1)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => api.JSValueMakeNumber(call.ctx, -1),
        };
        return status(call);
    }

    pub fn shutdown(call: *const Call) Error!?*JSValue {
        (try call.session()).shutdown();
        return status(call);
    }

    pub fn status(call: *const Call) Error!?*JSValue {
        return call.makeNumber(Status.of(try call.session()));
    }

    pub fn takeOutput(call: *const Call) Error!?*JSValue {
        return take(call, &(try call.session()).out);
    }

    pub fn takePlain(call: *const Call) Error!?*JSValue {
        return take(call, &(try call.session()).plain);
    }

    pub fn takeKeylog(call: *const Call) Error!?*JSValue {
        return take(call, &(try call.session()).keylog);
    }

    /// Plain text that is there but was not taken yet.
    pub fn pending(call: *const Call) Error!?*JSValue {
        return call.makeNumber(@intCast((try call.session()).plain.slice().len));
    }

    fn take(call: *const Call, queue: *@FieldType(Session, "out")) Error!?*JSValue {
        const data = queue.slice();
        const out = try call.makeBytes(data);
        queue.consume(gpa, data.len);
        return out;
    }

    /// (session, context or 0 to stay)
    pub fn resolveSni(call: *const Call) Error!?*JSValue {
        (try call.session()).resolveSni(thread.contexts.get(call.number(1)));
        return status(call);
    }

    /// (session, protocol, or anything else to refuse)
    pub fn resolveAlpn(call: *const Call) Error!?*JSValue {
        (try call.session()).resolveAlpn(if (call.bytes(1).len > 0) call.bytes(1) else null);
        return status(call);
    }

    pub fn resolveVerify(call: *const Call) Error!?*JSValue {
        (try call.session()).resolveVerify(call.truth(1));
        return status(call);
    }

    /// (session, number of the alert)
    pub fn abort(call: *const Call) Error!?*JSValue {
        (try call.session()).abort(@truncate(call.number(1)));
        return status(call);
    }

    /// (session, 512 to 16384)
    pub fn setMaxFragment(call: *const Call) Error!?*JSValue {
        const n = call.number(1);
        if (n < 512 or n > 16384) return api.JSValueMakeBoolean(call.ctx, false);
        (try call.session()).options.max_fragment = @intCast(n);
        return api.JSValueMakeBoolean(call.ctx, true);
    }

    /// Everything about a session that is small, in JSON.
    pub fn info(call: *const Call) Error!?*JSValue {
        const s = try call.session();
        const failure = if (s.failure) |f| try std.fmt.allocPrint(call.arena, "{f}", .{f}) else null;
        return call.json(.{
            .version = s.version,
            .cipher = if (s.suite) |suite| .{ .name = suite.name, .standardName = suite.standard_name, .version = suite.since() } else null,
            .group = if (s.group) |g| @intFromEnum(g) else 0,
            .alpn = s.alpn,
            .servername = s.server_name,
            .resumed = s.resumed,
            .verify = if (s.verify_code == .ok) null else .{ .code = s.verify_code.name(), .reason = s.verify_code.message() },
            .peerCertificates = s.peer_chain.items.len,
            .sigalgs = s.peer_sigalgs,
            .localSigalgs = s.context.signing,
            .failure = failure,
        });
    }

    /// The protocols that a client offered, each behind the byte of its length.
    pub fn offeredAlpn(call: *const Call) Error!?*JSValue {
        return call.makeBytes((try call.session()).offeredAlpn());
    }

    /// (session, whether to go on to an anchor) → certificates in DER, the leaf first.
    pub fn peerChain(call: *const Call) Error!?*JSValue {
        const s = try call.session();
        return call.makeArray(if (call.truth(1) and s.verified_chain.items.len > 0) s.verified_chain.items else s.peer_chain.items);
    }

    /// Our own certificate, or undefined.
    pub fn ownCertificate(call: *const Call) Error!?*JSValue {
        const s = try call.session();
        const identity = s.context.defaultIdentity() orelse return call.undefinedValue();
        return call.makeBytes(identity.chain[0].der);
    }

    /// (session, whether the peer's) → the last Finished message, or undefined.
    pub fn finished(call: *const Call) Error!?*JSValue {
        const s = try call.session();
        const secret = if (call.truth(1)) &s.finished_received else &s.finished_sent;
        return if (secret.len == 0) call.undefinedValue() else call.makeBytes(secret.slice());
    }

    /// What `open` takes as its session, or undefined.
    pub fn session(call: *const Call) Error!?*JSValue {
        const s = try call.session();
        return call.makeBytes(s.current orelse return call.undefinedValue());
    }

    /// (bytes of a session) → its ticket, or undefined.
    pub fn ticketOf(call: *const Call) Error!?*JSValue {
        const saved = tls.Saved.read(call.bytes(0)) catch return call.undefinedValue();
        return if (saved.ticket.len == 0) call.undefinedValue() else call.makeBytes(saved.ticket);
    }

    pub fn ocsp(call: *const Call) Error!?*JSValue {
        const s = try call.session();
        return if (s.ocsp_response.len == 0) call.undefinedValue() else call.makeBytes(s.ocsp_response);
    }

    /// (session, length, label, context) → bytes, or undefined when that is too much.
    pub fn exportKey(call: *const Call) Error!?*JSValue {
        const s = try call.session();
        const len = call.number(1);
        if (len > 255 * 48) return call.undefinedValue();
        const out = try call.arena.alloc(u8, len);
        const with_context = call.list.len > 3 and api.JSValueGetTypedArrayType(call.ctx, call.list[3], null) != .kJSTypedArrayTypeNone;
        s.exportKey(out, try call.string(2), if (with_context) call.bytes(3) else null) catch return call.undefinedValue();
        return call.makeBytes(out);
    }
};

/// Wrong arguments give null, which none of the functions gives otherwise.
fn native(comptime function: fn (*const Call) Error!?*JSValue) api.JSObjectCallAsFunctionCallback {
    return struct {
        fn run(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, count: usize, args: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
            const cx = ctx orelse return null;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const call: Call = .{ .ctx = cx, .list = if (count == 0) &.{} else args[0..count], .arena = arena.allocator() };
            return function(&call) catch api.JSValueMakeNull(cx);
        }
    }.run;
}

pub fn install(ctx: *JSContextRef, global: *opaques.JSGlobalObject) void {
    const object = api.JSObjectMake(ctx, null, null) orelse return;
    api.JSValueProtect(ctx, @ptrCast(object));
    defer api.JSValueUnprotect(ctx, @ptrCast(object));
    inline for (@typeInfo(functions).@"struct".decl_names) |name| {
        set(ctx, object, name, callback.registerHostFunction(ctx, name, native(@field(functions, name))));
    }
    set(ctx, @ptrCast(global), "__home_tool_tls_native", @ptrCast(object));
}

fn set(ctx: *JSContextRef, object: *JSObject, name: [:0]const u8, value: ?*JSValue) void {
    const key = api.JSStringCreateWithUTF8CString(name) orelse return;
    defer api.JSStringRelease(key);
    api.JSObjectSetProperty(ctx, object, key, value, 0, null);
}
