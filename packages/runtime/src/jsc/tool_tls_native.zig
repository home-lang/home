//! Native wire-level TLS 1.2/1.3 engine using dynamically loaded OpenSSL 3
//! memory BIOs (`BIO_s_mem`) — zero link-time dependency, non-blocking,
//! supporting ALPN (`h2`), SNI, PSK server callbacks, certificate verification,
//! and legacy TLS renegotiation for real interop with Node.js and OpenSSL.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

const PosixDl = struct {
    extern "c" fn dlopen(path: ?[*:0]const u8, mode: c_int) ?*anyopaque;
    extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
};

const RTLD_NOW: c_int = 2;
const RTLD_GLOBAL: c_int = if (builtin.os.tag == .macos) 8 else 0x100;

const SSL_CTRL_SET_TLSEXT_HOSTNAME: c_int = 55;
const SSL_CTRL_EXTRA_CHAIN_CERT: c_int = 14;
const SSL_CTRL_SET_MIN_PROTO_VERSION: c_int = 123;
const SSL_CTRL_SET_MAX_PROTO_VERSION: c_int = 124;
const TLSEXT_NAMETYPE_host_name: c_long = 0;

const SSL_VERIFY_NONE: c_int = 0;
const SSL_VERIFY_PEER: c_int = 1;

const SSL_ERROR_WANT_READ: c_int = 2;
const SSL_ERROR_WANT_WRITE: c_int = 3;
const SSL_ERROR_ZERO_RETURN: c_int = 6;

const SSL_OP_ALLOW_UNSAFE_LEGACY_RENEGOTIATION: u64 = 0x00040000;
const SSL_CB_HANDSHAKE_START: c_int = 0x10;
const SSL_CB_HANDSHAKE_DONE: c_int = 0x20;
const CLIENT_RENEG_LIMIT: u32 = 3;

const PskServerCallbackFn = *const fn (?*anyopaque, ?[*:0]const u8, [*]u8, c_uint) callconv(.c) c_uint;
const InfoCallbackFn = *const fn (?*anyopaque, c_int, c_int) callconv(.c) void;
const AlpnSelectCallbackFn = *const fn (?*anyopaque, *?[*]const u8, *u8, [*]const u8, c_uint, ?*anyopaque) callconv(.c) c_int;

const OpenSslFns = struct {
    TLS_client_method: *const fn () callconv(.c) ?*anyopaque,
    TLS_server_method: *const fn () callconv(.c) ?*anyopaque,
    SSL_CTX_new: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    SSL_CTX_free: *const fn (?*anyopaque) callconv(.c) void,
    SSL_CTX_set_cipher_list: *const fn (?*anyopaque, [*:0]const u8) callconv(.c) c_int,
    SSL_CTX_set_verify: *const fn (?*anyopaque, c_int, ?*anyopaque) callconv(.c) void,
    SSL_CTX_set_default_verify_paths: *const fn (?*anyopaque) callconv(.c) c_int,
    SSL_CTX_use_psk_identity_hint: *const fn (?*anyopaque, [*:0]const u8) callconv(.c) c_int,
    SSL_CTX_set_psk_server_callback: *const fn (?*anyopaque, ?PskServerCallbackFn) callconv(.c) void,
    SSL_CTX_set_alpn_select_cb: *const fn (?*anyopaque, ?AlpnSelectCallbackFn, ?*anyopaque) callconv(.c) void,
    SSL_CTX_set_info_callback: ?*const fn (?*anyopaque, ?InfoCallbackFn) callconv(.c) void,
    SSL_CTX_ctrl: *const fn (?*anyopaque, c_int, c_long, ?*anyopaque) callconv(.c) c_long,
    SSL_CTX_set_options: *const fn (?*anyopaque, u64) callconv(.c) u64,
    SSL_CTX_set_security_level: ?*const fn (?*anyopaque, c_int) callconv(.c) void,
    SSL_CTX_use_certificate: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    SSL_CTX_use_PrivateKey: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    SSL_CTX_get_cert_store: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    SSL_new: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    SSL_free: *const fn (?*anyopaque) callconv(.c) void,
    SSL_set_bio: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) void,
    SSL_set_connect_state: *const fn (?*anyopaque) callconv(.c) void,
    SSL_set_accept_state: *const fn (?*anyopaque) callconv(.c) void,
    SSL_do_handshake: *const fn (?*anyopaque) callconv(.c) c_int,
    SSL_read: *const fn (?*anyopaque, [*]u8, c_int) callconv(.c) c_int,
    SSL_write: *const fn (?*anyopaque, [*]const u8, c_int) callconv(.c) c_int,
    SSL_shutdown: *const fn (?*anyopaque) callconv(.c) c_int,
    SSL_get_error: *const fn (?*anyopaque, c_int) callconv(.c) c_int,
    SSL_is_init_finished: *const fn (?*anyopaque) callconv(.c) c_int,
    SSL_set_alpn_protos: *const fn (?*anyopaque, [*]const u8, c_uint) callconv(.c) c_int,
    SSL_get0_alpn_selected: *const fn (?*anyopaque, *?[*]const u8, *c_uint) callconv(.c) void,
    SSL_get_version: *const fn (?*anyopaque) callconv(.c) ?[*:0]const u8,
    SSL_get_current_cipher: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    SSL_CIPHER_get_name: *const fn (?*anyopaque) callconv(.c) ?[*:0]const u8,
    SSL_ctrl: *const fn (?*anyopaque, c_int, c_long, ?*anyopaque) callconv(.c) c_long,
    SSL_get_verify_result: *const fn (?*anyopaque) callconv(.c) c_long,
    SSL_get1_peer_certificate: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    i2d_X509: ?*const fn (?*anyopaque, ?*?[*]u8) callconv(.c) c_int,
    BIO_s_mem: *const fn () callconv(.c) ?*anyopaque,
    BIO_new: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    BIO_new_mem_buf: *const fn ([*]const u8, c_int) callconv(.c) ?*anyopaque,
    BIO_free: *const fn (?*anyopaque) callconv(.c) c_int,
    BIO_read: *const fn (?*anyopaque, [*]u8, c_int) callconv(.c) c_int,
    BIO_write: *const fn (?*anyopaque, [*]const u8, c_int) callconv(.c) c_int,
    BIO_ctrl_pending: *const fn (?*anyopaque) callconv(.c) usize,
    PEM_read_bio_X509: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque,
    PEM_read_bio_PrivateKey: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque,
    X509_free: *const fn (?*anyopaque) callconv(.c) void,
    EVP_PKEY_free: *const fn (?*anyopaque) callconv(.c) void,
    X509_STORE_add_cert: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    ERR_get_error: *const fn () callconv(.c) c_ulong,
    ERR_error_string_n: *const fn (c_ulong, [*]u8, usize) callconv(.c) void,
};

var g_openssl_loaded: bool = false;
var g_openssl: ?OpenSslFns = null;

fn loadSym(comptime T: type, lib: *anyopaque, name: [*:0]const u8) ?T {
    const raw = PosixDl.dlsym(lib, name) orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn ensureOpenSsl() ?*const OpenSslFns {
    if (g_openssl_loaded) return if (g_openssl) |*f| f else null;
    g_openssl_loaded = true;

    const crypto_names: []const [*:0]const u8 = if (builtin.os.tag == .macos)
        &.{ "libcrypto.3.dylib", "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib", "/usr/local/opt/openssl@3/lib/libcrypto.3.dylib" }
    else
        &.{ "libcrypto.so.3", "/usr/lib/x86_64-linux-gnu/libcrypto.so.3", "/usr/lib/aarch64-linux-gnu/libcrypto.so.3" };

    const ssl_names: []const [*:0]const u8 = if (builtin.os.tag == .macos)
        &.{ "libssl.3.dylib", "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib", "/usr/local/opt/openssl@3/lib/libssl.3.dylib" }
    else
        &.{ "libssl.so.3", "/usr/lib/x86_64-linux-gnu/libssl.so.3", "/usr/lib/aarch64-linux-gnu/libssl.so.3" };

    var crypto_lib: ?*anyopaque = null;
    for (crypto_names) |p| {
        if (PosixDl.dlopen(p, RTLD_NOW | RTLD_GLOBAL)) |h| {
            crypto_lib = h;
            break;
        }
    }
    const clib = crypto_lib orelse return null;

    var ssl_lib: ?*anyopaque = null;
    for (ssl_names) |p| {
        if (PosixDl.dlopen(p, RTLD_NOW)) |h| {
            ssl_lib = h;
            break;
        }
    }
    const slib = ssl_lib orelse return null;

    g_openssl = .{
        .TLS_client_method = loadSym(*const fn () callconv(.c) ?*anyopaque, slib, "TLS_client_method") orelse return null,
        .TLS_server_method = loadSym(*const fn () callconv(.c) ?*anyopaque, slib, "TLS_server_method") orelse return null,
        .SSL_CTX_new = loadSym(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, slib, "SSL_CTX_new") orelse return null,
        .SSL_CTX_free = loadSym(*const fn (?*anyopaque) callconv(.c) void, slib, "SSL_CTX_free") orelse return null,
        .SSL_CTX_set_cipher_list = loadSym(*const fn (?*anyopaque, [*:0]const u8) callconv(.c) c_int, slib, "SSL_CTX_set_cipher_list") orelse return null,
        .SSL_CTX_set_verify = loadSym(*const fn (?*anyopaque, c_int, ?*anyopaque) callconv(.c) void, slib, "SSL_CTX_set_verify") orelse return null,
        .SSL_CTX_set_default_verify_paths = loadSym(*const fn (?*anyopaque) callconv(.c) c_int, slib, "SSL_CTX_set_default_verify_paths") orelse return null,
        .SSL_CTX_use_psk_identity_hint = loadSym(*const fn (?*anyopaque, [*:0]const u8) callconv(.c) c_int, slib, "SSL_CTX_use_psk_identity_hint") orelse return null,
        .SSL_CTX_set_psk_server_callback = loadSym(*const fn (?*anyopaque, ?PskServerCallbackFn) callconv(.c) void, slib, "SSL_CTX_set_psk_server_callback") orelse return null,
        .SSL_CTX_set_alpn_select_cb = loadSym(*const fn (?*anyopaque, ?AlpnSelectCallbackFn, ?*anyopaque) callconv(.c) void, slib, "SSL_CTX_set_alpn_select_cb") orelse return null,
        .SSL_CTX_set_info_callback = loadSym(*const fn (?*anyopaque, ?InfoCallbackFn) callconv(.c) void, slib, "SSL_CTX_set_info_callback"),
        .SSL_CTX_ctrl = loadSym(*const fn (?*anyopaque, c_int, c_long, ?*anyopaque) callconv(.c) c_long, slib, "SSL_CTX_ctrl") orelse return null,
        .SSL_CTX_set_options = loadSym(*const fn (?*anyopaque, u64) callconv(.c) u64, slib, "SSL_CTX_set_options") orelse return null,
        .SSL_CTX_set_security_level = loadSym(*const fn (?*anyopaque, c_int) callconv(.c) void, slib, "SSL_CTX_set_security_level"),
        .SSL_CTX_use_certificate = loadSym(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_int, slib, "SSL_CTX_use_certificate") orelse return null,
        .SSL_CTX_use_PrivateKey = loadSym(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_int, slib, "SSL_CTX_use_PrivateKey") orelse return null,
        .SSL_CTX_get_cert_store = loadSym(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, slib, "SSL_CTX_get_cert_store") orelse return null,
        .SSL_new = loadSym(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, slib, "SSL_new") orelse return null,
        .SSL_free = loadSym(*const fn (?*anyopaque) callconv(.c) void, slib, "SSL_free") orelse return null,
        .SSL_set_bio = loadSym(*const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) void, slib, "SSL_set_bio") orelse return null,
        .SSL_set_connect_state = loadSym(*const fn (?*anyopaque) callconv(.c) void, slib, "SSL_set_connect_state") orelse return null,
        .SSL_set_accept_state = loadSym(*const fn (?*anyopaque) callconv(.c) void, slib, "SSL_set_accept_state") orelse return null,
        .SSL_do_handshake = loadSym(*const fn (?*anyopaque) callconv(.c) c_int, slib, "SSL_do_handshake") orelse return null,
        .SSL_read = loadSym(*const fn (?*anyopaque, [*]u8, c_int) callconv(.c) c_int, slib, "SSL_read") orelse return null,
        .SSL_write = loadSym(*const fn (?*anyopaque, [*]const u8, c_int) callconv(.c) c_int, slib, "SSL_write") orelse return null,
        .SSL_shutdown = loadSym(*const fn (?*anyopaque) callconv(.c) c_int, slib, "SSL_shutdown") orelse return null,
        .SSL_get_error = loadSym(*const fn (?*anyopaque, c_int) callconv(.c) c_int, slib, "SSL_get_error") orelse return null,
        .SSL_is_init_finished = loadSym(*const fn (?*anyopaque) callconv(.c) c_int, slib, "SSL_is_init_finished") orelse return null,
        .SSL_set_alpn_protos = loadSym(*const fn (?*anyopaque, [*]const u8, c_uint) callconv(.c) c_int, slib, "SSL_set_alpn_protos") orelse return null,
        .SSL_get0_alpn_selected = loadSym(*const fn (?*anyopaque, *?[*]const u8, *c_uint) callconv(.c) void, slib, "SSL_get0_alpn_selected") orelse return null,
        .SSL_get_version = loadSym(*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8, slib, "SSL_get_version") orelse return null,
        .SSL_get_current_cipher = loadSym(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, slib, "SSL_get_current_cipher") orelse return null,
        .SSL_CIPHER_get_name = loadSym(*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8, slib, "SSL_CIPHER_get_name") orelse return null,
        .SSL_ctrl = loadSym(*const fn (?*anyopaque, c_int, c_long, ?*anyopaque) callconv(.c) c_long, slib, "SSL_ctrl") orelse return null,
        .SSL_get_verify_result = loadSym(*const fn (?*anyopaque) callconv(.c) c_long, slib, "SSL_get_verify_result") orelse return null,
        .SSL_get1_peer_certificate = loadSym(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, slib, "SSL_get1_peer_certificate"),
        .i2d_X509 = loadSym(*const fn (?*anyopaque, ?*?[*]u8) callconv(.c) c_int, clib, "i2d_X509"),
        .BIO_s_mem = loadSym(*const fn () callconv(.c) ?*anyopaque, clib, "BIO_s_mem") orelse return null,
        .BIO_new = loadSym(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, clib, "BIO_new") orelse return null,
        .BIO_new_mem_buf = loadSym(*const fn ([*]const u8, c_int) callconv(.c) ?*anyopaque, clib, "BIO_new_mem_buf") orelse return null,
        .BIO_free = loadSym(*const fn (?*anyopaque) callconv(.c) c_int, clib, "BIO_free") orelse return null,
        .BIO_read = loadSym(*const fn (?*anyopaque, [*]u8, c_int) callconv(.c) c_int, clib, "BIO_read") orelse return null,
        .BIO_write = loadSym(*const fn (?*anyopaque, [*]const u8, c_int) callconv(.c) c_int, clib, "BIO_write") orelse return null,
        .BIO_ctrl_pending = loadSym(*const fn (?*anyopaque) callconv(.c) usize, clib, "BIO_ctrl_pending") orelse return null,
        .PEM_read_bio_X509 = loadSym(*const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque, clib, "PEM_read_bio_X509") orelse return null,
        .PEM_read_bio_PrivateKey = loadSym(*const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque, clib, "PEM_read_bio_PrivateKey") orelse return null,
        .X509_free = loadSym(*const fn (?*anyopaque) callconv(.c) void, clib, "X509_free") orelse return null,
        .EVP_PKEY_free = loadSym(*const fn (?*anyopaque) callconv(.c) void, clib, "EVP_PKEY_free") orelse return null,
        .X509_STORE_add_cert = loadSym(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_int, clib, "X509_STORE_add_cert") orelse return null,
        .ERR_get_error = loadSym(*const fn () callconv(.c) c_ulong, clib, "ERR_get_error") orelse return null,
        .ERR_error_string_n = loadSym(*const fn (c_ulong, [*]u8, usize) callconv(.c) void, clib, "ERR_error_string_n") orelse return null,
    };
    return &g_openssl.?;
}

const TlsSession = struct {
    id: u32,
    ctx: *anyopaque,
    ssl: *anyopaque,
    rbio: *anyopaque,
    wbio: *anyopaque,
    is_server: bool,
    handshake_done: bool = false,
    reneg_started: u32 = 0,
    reneg_done_since_step: u32 = 0,
    js_ctx: ?*types.JSContextRef = null,
    psk_cb: ?*types.JSObject = null,
    tls_socket: ?*types.JSObject = null,
    server_alpn_wire: ?[]u8 = null,
};

var g_sessions: std.AutoHashMapUnmanaged(u32, *TlsSession) = .empty;
var g_next_id: u32 = 1;
threadlocal var g_active_session: ?*TlsSession = null;

fn sliceFromTypedArray(c: *types.JSContextRef, val: ?*types.JSValue, exception: api.ExceptionRef) ?[]const u8 {
    if (val == null) return null;
    const t = api.JSValueGetTypedArrayType(c, val, exception);
    if (t == .kJSTypedArrayTypeNone) return null;
    const obj = api.JSValueToObject(c, val, exception) orelse return null;
    const len = api.JSObjectGetTypedArrayByteLength(c, obj, exception);
    if (len == 0) return &.{};
    const off = api.JSObjectGetTypedArrayByteOffset(c, obj, exception);
    const ptr = api.JSObjectGetTypedArrayBytesPtr(c, obj, exception) orelse return null;
    return @as([*]const u8, @ptrCast(ptr))[off .. off + len];
}

fn infoCallbackTrampoline(_: ?*anyopaque, where: c_int, _: c_int) callconv(.c) void {
    const sess = g_active_session orelse return;
    if (!sess.handshake_done) return;
    if ((where & SSL_CB_HANDSHAKE_START) != 0) {
        sess.reneg_started +|= 1;
    }
    if ((where & SSL_CB_HANDSHAKE_DONE) != 0) {
        sess.reneg_done_since_step +|= 1;
    }
}

fn pskServerTrampoline(
    _: ?*anyopaque,
    identity_c: ?[*:0]const u8,
    psk_out: [*]u8,
    max_psk_len: c_uint,
) callconv(.c) c_uint {
    const sess = g_active_session orelse return 0;
    const js_ctx = sess.js_ctx orelse return 0;
    const cb = sess.psk_cb orelse return 0;
    const id_str = if (identity_c) |p| std.mem.span(p) else "";
    const id_z = std.heap.c_allocator.allocSentinel(u8, id_str.len, 0) catch return 0;
    @memcpy(id_z, id_str);
    defer std.heap.c_allocator.free(id_z);
    const js_id_s = api.JSStringCreateWithUTF8CString(id_z.ptr) orelse return 0;
    defer api.JSStringRelease(js_id_s);
    const js_id_v = api.JSValueMakeString(js_ctx, js_id_s);
    var argv = [_]?*types.JSValue{
        if (sess.tls_socket) |s| @ptrCast(s) else api.JSValueMakeUndefined(js_ctx),
        js_id_v,
    };
    var exc: ?*types.JSValue = null;
    const ret = api.JSObjectCallAsFunction(js_ctx, cb, null, 2, &argv, &exc) orelse return 0;
    if (exc != null) return 0;
    const bytes = sliceFromTypedArray(js_ctx, ret, &exc) orelse return 0;
    if (exc != null or bytes.len == 0 or bytes.len > max_psk_len) return 0;
    @memcpy(psk_out[0..bytes.len], bytes);
    return @intCast(bytes.len);
}

fn alpnSelectTrampoline(
    _: ?*anyopaque,
    out: *?[*]const u8,
    outlen: *u8,
    in: [*]const u8,
    inlen: c_uint,
    arg: ?*anyopaque,
) callconv(.c) c_int {
    const sess: *TlsSession = @ptrCast(@alignCast(arg orelse return 3));
    const srv_wire = sess.server_alpn_wire orelse return 3;
    // Match first server preference against client list (wire format: [len, bytes...])
    var si: usize = 0;
    while (si < srv_wire.len) {
        const slen = srv_wire[si];
        si += 1;
        if (slen == 0 or si + slen > srv_wire.len) break;
        const sp = srv_wire[si .. si + slen];
        si += slen;
        var ci: usize = 0;
        while (ci < inlen) {
            const clen = in[ci];
            ci += 1;
            if (clen == 0 or ci + clen > inlen) break;
            const cp = in[ci .. ci + clen];
            if (std.mem.eql(u8, sp, cp)) {
                out.* = in + ci;
                outlen.* = clen;
                return 0; // SSL_TLSEXT_ERR_OK
            }
            ci += clen;
        }
    }
    return 3; // SSL_TLSEXT_ERR_NOACK
}

fn getPropStr(c: *types.JSContextRef, obj: *types.JSObject, name: [*:0]const u8) ?[:0]u8 {
    const k = api.JSStringCreateWithUTF8CString(name) orelse return null;
    defer api.JSStringRelease(k);
    var exc: ?*types.JSValue = null;
    const v = api.JSObjectGetProperty(c, obj, k, &exc) orelse return null;
    if (exc != null or !api.JSValueIsString(c, v)) return null;
    const js_s = api.JSValueToStringCopy(c, v, &exc) orelse return null;
    defer api.JSStringRelease(js_s);
    const max_len = api.JSStringGetMaximumUTF8CStringSize(js_s);
    if (max_len == 0) return null;
    const buf = std.heap.c_allocator.alloc(u8, max_len) catch return null;
    const written = api.JSStringGetUTF8CString(js_s, buf.ptr, buf.len);
    const len = if (written > 0) written - 1 else 0;
    const out = std.heap.c_allocator.allocSentinel(u8, len, 0) catch {
        std.heap.c_allocator.free(buf);
        return null;
    };
    @memcpy(out[0..len], buf[0..len]);
    std.heap.c_allocator.free(buf);
    return out;
}

fn getPropBool(c: *types.JSContextRef, obj: *types.JSObject, name: [*:0]const u8, default_val: bool) bool {
    const k = api.JSStringCreateWithUTF8CString(name) orelse return default_val;
    defer api.JSStringRelease(k);
    var exc: ?*types.JSValue = null;
    const v = api.JSObjectGetProperty(c, obj, k, &exc) orelse return default_val;
    if (exc != null or api.JSValueIsUndefined(c, v) or api.JSValueIsNull(c, v)) return default_val;
    return api.JSValueToBoolean(c, v);
}

fn getPropBytes(c: *types.JSContextRef, obj: *types.JSObject, name: [*:0]const u8) ?[]u8 {
    const k = api.JSStringCreateWithUTF8CString(name) orelse return null;
    defer api.JSStringRelease(k);
    var exc: ?*types.JSValue = null;
    const v = api.JSObjectGetProperty(c, obj, k, &exc) orelse return null;
    if (exc != null) return null;
    const bytes = sliceFromTypedArray(c, v, &exc) orelse return null;
    if (exc != null or bytes.len == 0) return null;
    const copy = std.heap.c_allocator.alloc(u8, bytes.len) catch return null;
    @memcpy(copy, bytes);
    return copy;
}

fn setObjProp(c: *types.JSContextRef, obj: *types.JSObject, name: [*:0]const u8, val: ?*types.JSValue) void {
    const k = api.JSStringCreateWithUTF8CString(name) orelse return;
    defer api.JSStringRelease(k);
    var exc: ?*types.JSValue = null;
    api.JSObjectSetProperty(c, obj, k, val, 0, &exc);
}

fn makeJsUint8(c: *types.JSContextRef, data: []const u8) ?*types.JSValue {
    if (data.len == 0) return api.JSValueMakeNull(c);
    var exc: ?*types.JSValue = null;
    const arr = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, data.len, &exc) orelse return api.JSValueMakeNull(c);
    const ptr = api.JSObjectGetTypedArrayBytesPtr(c, arr, &exc) orelse return api.JSValueMakeNull(c);
    @memcpy(@as([*]u8, @ptrCast(ptr))[0..data.len], data);
    return @ptrCast(arr);
}

fn makeJsStr(c: *types.JSContextRef, text: []const u8) ?*types.JSValue {
    const z = std.heap.c_allocator.allocSentinel(u8, text.len, 0) catch return api.JSValueMakeNull(c);
    @memcpy(z, text);
    defer std.heap.c_allocator.free(z);
    const s = api.JSStringCreateWithUTF8CString(z.ptr) orelse return api.JSValueMakeNull(c);
    defer api.JSStringRelease(s);
    return api.JSValueMakeString(c, s);
}

fn loadCertChain(ossl: *const OpenSslFns, ssl_ctx: *anyopaque, pem: []const u8) bool {
    const bio = ossl.BIO_new_mem_buf(pem.ptr, @intCast(pem.len)) orelse return false;
    defer _ = ossl.BIO_free(bio);
    var idx: usize = 0;
    while (true) {
        const x = ossl.PEM_read_bio_X509(bio, null, null, null) orelse break;
        if (idx == 0) {
            const ok = ossl.SSL_CTX_use_certificate(ssl_ctx, x);
            ossl.X509_free(x);
            if (ok != 1) return false;
        } else {
            if (ossl.SSL_CTX_ctrl(ssl_ctx, SSL_CTRL_EXTRA_CHAIN_CERT, 0, x) != 1) {
                ossl.X509_free(x);
                return false;
            }
        }
        idx += 1;
    }
    return idx > 0;
}

fn loadPrivateKey(ossl: *const OpenSslFns, ssl_ctx: *anyopaque, pem: []const u8) bool {
    const bio = ossl.BIO_new_mem_buf(pem.ptr, @intCast(pem.len)) orelse return false;
    defer _ = ossl.BIO_free(bio);
    const pkey = ossl.PEM_read_bio_PrivateKey(bio, null, null, null) orelse return false;
    defer ossl.EVP_PKEY_free(pkey);
    return ossl.SSL_CTX_use_PrivateKey(ssl_ctx, pkey) == 1;
}

fn loadCaCerts(ossl: *const OpenSslFns, ssl_ctx: *anyopaque, pem: []const u8) void {
    const store = ossl.SSL_CTX_get_cert_store(ssl_ctx) orelse return;
    const bio = ossl.BIO_new_mem_buf(pem.ptr, @intCast(pem.len)) orelse return;
    defer _ = ossl.BIO_free(bio);
    while (true) {
        const x = ossl.PEM_read_bio_X509(bio, null, null, null) orelse break;
        _ = ossl.X509_STORE_add_cert(store, x);
        ossl.X509_free(x);
    }
}

fn drainWbio(ossl: *const OpenSslFns, wbio: *anyopaque) ?[]u8 {
    const pending = ossl.BIO_ctrl_pending(wbio);
    if (pending == 0) return null;
    const out = std.heap.c_allocator.alloc(u8, pending) catch return null;
    var total: usize = 0;
    while (total < pending) {
        const n = ossl.BIO_read(wbio, out.ptr + total, @intCast(pending - total));
        if (n <= 0) break;
        total += @intCast(n);
    }
    if (total == 0) {
        std.heap.c_allocator.free(out);
        return null;
    }
    if (total < pending) {
        return std.heap.c_allocator.realloc(out, total) catch out[0..total];
    }
    return out;
}

fn drainErrString(ossl: *const OpenSslFns) ?[]u8 {
    const code = ossl.ERR_get_error();
    if (code == 0) return null;
    var buf: [256]u8 = @splat(0);
    ossl.ERR_error_string_n(code, &buf, buf.len);
    const slice = std.mem.sliceTo(&buf, 0);
    return std.heap.c_allocator.dupe(u8, slice) catch null;
}

fn isAvailableNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    _: usize,
    _: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    return api.JSValueMakeBoolean(c, ensureOpenSsl() != null);
}

fn createSessionNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const ossl = ensureOpenSsl() orelse return api.JSValueMakeNull(c);
    if (count < 1 or args[0] == null) return api.JSValueMakeNull(c);
    const opts = api.JSValueToObject(c, args[0], exception) orelse return api.JSValueMakeNull(c);

    const is_server = getPropBool(c, opts, "isServer", false);
    const method = if (is_server) ossl.TLS_server_method() else ossl.TLS_client_method();
    const ssl_ctx = ossl.SSL_CTX_new(method) orelse return api.JSValueMakeNull(c);
    errdefer ossl.SSL_CTX_free(ssl_ctx);

    if (ossl.SSL_CTX_set_security_level) |set_sec| set_sec(ssl_ctx, 0);
    _ = ossl.SSL_CTX_set_options(ssl_ctx, SSL_OP_ALLOW_UNSAFE_LEGACY_RENEGOTIATION);
    if (ossl.SSL_CTX_set_info_callback) |set_info| set_info(ssl_ctx, infoCallbackTrampoline);

    const reject_unauth = getPropBool(c, opts, "rejectUnauthorized", true);
    if (!is_server) {
        if (reject_unauth) {
            ossl.SSL_CTX_set_verify(ssl_ctx, SSL_VERIFY_PEER, null);
        } else {
            ossl.SSL_CTX_set_verify(ssl_ctx, SSL_VERIFY_NONE, null);
        }
    }

    if (getPropStr(c, opts, "caPem")) |ca_pem| {
        defer std.heap.c_allocator.free(ca_pem);
        loadCaCerts(ossl, ssl_ctx, ca_pem);
    } else if (!is_server and reject_unauth) {
        _ = ossl.SSL_CTX_set_default_verify_paths(ssl_ctx);
    }

    var has_cert = false;
    if (getPropStr(c, opts, "certPem")) |cert_pem| {
        defer std.heap.c_allocator.free(cert_pem);
        has_cert = loadCertChain(ossl, ssl_ctx, cert_pem);
    }
    if (getPropStr(c, opts, "keyPem")) |key_pem| {
        defer std.heap.c_allocator.free(key_pem);
        _ = loadPrivateKey(ossl, ssl_ctx, key_pem);
    }
    if (getPropStr(c, opts, "ciphers")) |ciphers| {
        defer std.heap.c_allocator.free(ciphers);
        _ = ossl.SSL_CTX_set_cipher_list(ssl_ctx, ciphers.ptr);
    }

    const sess = std.heap.c_allocator.create(TlsSession) catch return api.JSValueMakeNull(c);
    sess.* = .{
        .id = g_next_id,
        .ctx = ssl_ctx,
        .ssl = undefined,
        .rbio = undefined,
        .wbio = undefined,
        .is_server = is_server,
        .js_ctx = c,
    };
    g_next_id +%= 1;
    if (g_next_id == 0) g_next_id = 1;

    if (is_server) {
        if (getPropStr(c, opts, "pskIdentityHint")) |hint| {
            defer std.heap.c_allocator.free(hint);
            _ = ossl.SSL_CTX_use_psk_identity_hint(ssl_ctx, hint.ptr);
        }
        const k_psk = api.JSStringCreateWithUTF8CString("pskCallback");
        if (k_psk) |ks| {
            defer api.JSStringRelease(ks);
            var exc: ?*types.JSValue = null;
            if (api.JSObjectGetProperty(c, opts, ks, &exc)) |pv| {
                if (exc == null and api.JSValueIsObject(c, pv)) {
                    if (api.JSValueToObject(c, pv, &exc)) |pobj| {
                        api.JSValueProtect(c, @ptrCast(pobj));
                        sess.psk_cb = pobj;
                        ossl.SSL_CTX_set_psk_server_callback(ssl_ctx, pskServerTrampoline);
                        if (!has_cert) {
                            _ = ossl.SSL_CTX_ctrl(ssl_ctx, SSL_CTRL_SET_MAX_PROTO_VERSION, 0x0303, null);
                        }
                    }
                }
            }
        }
        const k_sock = api.JSStringCreateWithUTF8CString("tlsSocket");
        if (k_sock) |ks| {
            defer api.JSStringRelease(ks);
            var exc: ?*types.JSValue = null;
            if (api.JSObjectGetProperty(c, opts, ks, &exc)) |sv| {
                if (exc == null and api.JSValueIsObject(c, sv)) {
                    if (api.JSValueToObject(c, sv, &exc)) |sobj| {
                        api.JSValueProtect(c, @ptrCast(sobj));
                        sess.tls_socket = sobj;
                    }
                }
            }
        }
        if (getPropBytes(c, opts, "alpnWire")) |alpn| {
            sess.server_alpn_wire = alpn;
            ossl.SSL_CTX_set_alpn_select_cb(ssl_ctx, alpnSelectTrampoline, sess);
        }
    }

    const ssl = ossl.SSL_new(ssl_ctx) orelse {
        std.heap.c_allocator.destroy(sess);
        return api.JSValueMakeNull(c);
    };
    const rbio = ossl.BIO_new(ossl.BIO_s_mem()) orelse {
        ossl.SSL_free(ssl);
        std.heap.c_allocator.destroy(sess);
        return api.JSValueMakeNull(c);
    };
    const wbio = ossl.BIO_new(ossl.BIO_s_mem()) orelse {
        _ = ossl.BIO_free(rbio);
        ossl.SSL_free(ssl);
        std.heap.c_allocator.destroy(sess);
        return api.JSValueMakeNull(c);
    };
    ossl.SSL_set_bio(ssl, rbio, wbio);

    if (!is_server) {
        if (getPropStr(c, opts, "servername")) |sni| {
            defer std.heap.c_allocator.free(sni);
            if (sni.len > 0) {
                _ = ossl.SSL_ctrl(ssl, SSL_CTRL_SET_TLSEXT_HOSTNAME, TLSEXT_NAMETYPE_host_name, @ptrCast(sni.ptr));
            }
        }
        if (getPropBytes(c, opts, "alpnWire")) |alpn| {
            defer std.heap.c_allocator.free(alpn);
            _ = ossl.SSL_set_alpn_protos(ssl, alpn.ptr, @intCast(alpn.len));
        }
        ossl.SSL_set_connect_state(ssl);
    } else {
        ossl.SSL_set_accept_state(ssl);
    }

    sess.ssl = ssl;
    sess.rbio = rbio;
    sess.wbio = wbio;

    g_sessions.put(std.heap.c_allocator, sess.id, sess) catch {
        ossl.SSL_free(ssl);
        ossl.SSL_CTX_free(ssl_ctx);
        std.heap.c_allocator.destroy(sess);
        return api.JSValueMakeNull(c);
    };
    return api.JSValueMakeNumber(c, @floatFromInt(sess.id));
}

fn feedNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const ossl = ensureOpenSsl() orelse return api.JSValueMakeNumber(c, -1);
    if (count < 2) return api.JSValueMakeNumber(c, -1);
    const id: u32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const sess = g_sessions.get(id) orelse return api.JSValueMakeNumber(c, -1);
    const bytes = sliceFromTypedArray(c, args[1], exception) orelse return api.JSValueMakeNumber(c, 0);
    if (bytes.len == 0) return api.JSValueMakeNumber(c, 0);
    const n = ossl.BIO_write(sess.rbio, bytes.ptr, @intCast(bytes.len));
    return api.JSValueMakeNumber(c, @floatFromInt(n));
}

fn stepNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const ossl = ensureOpenSsl() orelse return api.JSValueMakeNull(c);
    if (count < 1) return api.JSValueMakeNull(c);
    const id: u32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const sess = g_sessions.get(id) orelse return api.JSValueMakeNull(c);

    const prev_active = g_active_session;
    g_active_session = sess;
    defer g_active_session = prev_active;

    var err_msg: ?[]u8 = null;
    defer if (err_msg) |m| std.heap.c_allocator.free(m);
    var eof = false;

    if (!sess.handshake_done) {
        const rc = ossl.SSL_do_handshake(sess.ssl);
        if (rc == 1) {
            sess.handshake_done = true;
        } else {
            const se = ossl.SSL_get_error(sess.ssl, rc);
            if (se != SSL_ERROR_WANT_READ and se != SSL_ERROR_WANT_WRITE) {
                err_msg = drainErrString(ossl) orelse (std.heap.c_allocator.dupe(u8, "TLS handshake failed") catch null);
            }
        }
    }

    var plain_list: std.ArrayListUnmanaged(u8) = .empty;
    defer plain_list.deinit(std.heap.c_allocator);

    if (sess.handshake_done and err_msg == null) {
        var tmp: [16384]u8 = undefined;
        while (true) {
            const n = ossl.SSL_read(sess.ssl, &tmp, tmp.len);
            if (n > 0) {
                plain_list.appendSlice(std.heap.c_allocator, tmp[0..@intCast(n)]) catch break;
            } else {
                const se = ossl.SSL_get_error(sess.ssl, n);
                if (se == SSL_ERROR_ZERO_RETURN) {
                    eof = true;
                } else if (se != SSL_ERROR_WANT_READ and se != SSL_ERROR_WANT_WRITE) {
                    err_msg = drainErrString(ossl);
                }
                break;
            }
        }
    }

    const cipher_out = drainWbio(ossl, sess.wbio);
    defer if (cipher_out) |co| std.heap.c_allocator.free(co);

    if (err_msg == null and !sess.is_server and sess.reneg_started > CLIENT_RENEG_LIMIT) {
        err_msg = std.heap.c_allocator.dupe(u8, "TLS session renegotiation attack detected") catch null;
    }
    const reneg_done = sess.reneg_done_since_step;
    sess.reneg_done_since_step = 0;

    const res = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    setObjProp(c, res, "handshakeDone", api.JSValueMakeBoolean(c, sess.handshake_done));
    setObjProp(c, res, "renegotiatedCount", api.JSValueMakeNumber(c, @floatFromInt(reneg_done)));
    setObjProp(c, res, "eof", api.JSValueMakeBoolean(c, eof));
    setObjProp(c, res, "verifyCode", api.JSValueMakeNumber(c, @floatFromInt(ossl.SSL_get_verify_result(sess.ssl))));
    if (err_msg) |em| setObjProp(c, res, "error", makeJsStr(c, em));
    if (cipher_out) |co| setObjProp(c, res, "ciphertext", makeJsUint8(c, co));
    if (plain_list.items.len > 0) setObjProp(c, res, "plaintext", makeJsUint8(c, plain_list.items));

    if (sess.handshake_done) {
        var alpn_ptr: ?[*]const u8 = null;
        var alpn_len: c_uint = 0;
        ossl.SSL_get0_alpn_selected(sess.ssl, &alpn_ptr, &alpn_len);
        if (alpn_ptr != null and alpn_len > 0) {
            setObjProp(c, res, "alpn", makeJsStr(c, alpn_ptr.?[0..alpn_len]));
        }
        if (ossl.SSL_get_version(sess.ssl)) |vp| {
            setObjProp(c, res, "protocol", makeJsStr(c, std.mem.span(vp)));
        }
        if (ossl.SSL_get_current_cipher(sess.ssl)) |cp| {
            if (ossl.SSL_CIPHER_get_name(cp)) |cn| {
                setObjProp(c, res, "cipher", makeJsStr(c, std.mem.span(cn)));
            }
        }
    }
    return @ptrCast(res);
}

fn getPeerCertDerNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const ossl = ensureOpenSsl() orelse return api.JSValueMakeNull(c);
    if (count < 1) return api.JSValueMakeNull(c);
    const id: u32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const sess = g_sessions.get(id) orelse return api.JSValueMakeNull(c);
    const get_peer = ossl.SSL_get1_peer_certificate orelse return api.JSValueMakeNull(c);
    const i2d = ossl.i2d_X509 orelse return api.JSValueMakeNull(c);
    const x509 = get_peer(sess.ssl) orelse return api.JSValueMakeNull(c);
    defer ossl.X509_free(x509);
    const len = i2d(x509, null);
    if (len <= 0) return api.JSValueMakeNull(c);
    const buf = std.heap.c_allocator.alloc(u8, @intCast(len)) catch return api.JSValueMakeNull(c);
    defer std.heap.c_allocator.free(buf);
    var out_ptr: ?[*]u8 = buf.ptr;
    const written = i2d(x509, &out_ptr);
    if (written <= 0) return api.JSValueMakeNull(c);
    return makeJsUint8(c, buf[0..@intCast(written)]);
}

fn writeNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const ossl = ensureOpenSsl() orelse return api.JSValueMakeNull(c);
    if (count < 2) return api.JSValueMakeNull(c);
    const id: u32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const sess = g_sessions.get(id) orelse return api.JSValueMakeNull(c);
    const bytes = sliceFromTypedArray(c, args[1], exception) orelse return api.JSValueMakeNull(c);

    const prev_active = g_active_session;
    g_active_session = sess;
    defer g_active_session = prev_active;

    var written: usize = 0;
    var err_msg: ?[]u8 = null;
    defer if (err_msg) |m| std.heap.c_allocator.free(m);
    while (written < bytes.len) {
        const chunk: c_int = @intCast(@min(bytes.len - written, 16384));
        const n = ossl.SSL_write(sess.ssl, bytes.ptr + written, chunk);
        if (n > 0) {
            written += @intCast(n);
        } else {
            const se = ossl.SSL_get_error(sess.ssl, n);
            if (se != SSL_ERROR_WANT_READ and se != SSL_ERROR_WANT_WRITE) {
                err_msg = drainErrString(ossl) orelse (std.heap.c_allocator.dupe(u8, "TLS write failed") catch null);
            }
            break;
        }
    }
    const cipher_out = drainWbio(ossl, sess.wbio);
    defer if (cipher_out) |co| std.heap.c_allocator.free(co);

    const res = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    setObjProp(c, res, "written", api.JSValueMakeNumber(c, @floatFromInt(written)));
    if (cipher_out) |co| setObjProp(c, res, "ciphertext", makeJsUint8(c, co));
    if (err_msg) |em| setObjProp(c, res, "error", makeJsStr(c, em));
    return @ptrCast(res);
}

fn shutdownNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const ossl = ensureOpenSsl() orelse return api.JSValueMakeNull(c);
    if (count < 1) return api.JSValueMakeNull(c);
    const id: u32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const sess = g_sessions.get(id) orelse return api.JSValueMakeNull(c);
    _ = ossl.SSL_shutdown(sess.ssl);
    const cipher_out = drainWbio(ossl, sess.wbio) orelse return api.JSValueMakeNull(c);
    defer std.heap.c_allocator.free(cipher_out);
    return makeJsUint8(c, cipher_out);
}

fn destroyNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const ossl = ensureOpenSsl() orelse return api.JSValueMakeUndefined(c);
    if (count < 1) return api.JSValueMakeUndefined(c);
    const id: u32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const kv = g_sessions.fetchRemove(id) orelse return api.JSValueMakeUndefined(c);
    const sess = kv.value;
    if (sess.psk_cb) |cb| api.JSValueUnprotect(c, @ptrCast(cb));
    if (sess.tls_socket) |so| api.JSValueUnprotect(c, @ptrCast(so));
    if (sess.server_alpn_wire) |aw| std.heap.c_allocator.free(aw);
    ossl.SSL_free(sess.ssl); // also frees rbio & wbio owned by SSL
    ossl.SSL_CTX_free(sess.ctx);
    std.heap.c_allocator.destroy(sess);
    return api.JSValueMakeUndefined(c);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    const ns = api.JSObjectMake(ctx, null, null) orelse return;
    callback.registerCallback(ctx, @ptrCast(ns), "isAvailable", isAvailableNative);
    callback.registerCallback(ctx, @ptrCast(ns), "create", createSessionNative);
    callback.registerCallback(ctx, @ptrCast(ns), "feed", feedNative);
    callback.registerCallback(ctx, @ptrCast(ns), "step", stepNative);
    callback.registerCallback(ctx, @ptrCast(ns), "write", writeNative);
    callback.registerCallback(ctx, @ptrCast(ns), "shutdown", shutdownNative);
    callback.registerCallback(ctx, @ptrCast(ns), "destroy", destroyNative);
    callback.registerCallback(ctx, @ptrCast(ns), "getPeerCertDer", getPeerCertDerNative);
    setObjProp(ctx, @ptrCast(global), "__home_tool_tls_native", @ptrCast(ns));
}
