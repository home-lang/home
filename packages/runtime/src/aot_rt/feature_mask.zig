//! Modular Runtime Feature Mask & AOT Builtin Shim Registry (#1078, #1090, D017).
//!
//! Replaces the monolithic unconditional 29-file `evalBuiltin()` startup loop in
//! `packages/runtime/src/jsc/tool_builtins.zig` with a granular 32-bit feature bitmask
//! and lazy AOT-compiled builtin descriptors so `--trim` can dead-strip unused subsystems
//! and emit compact `ERR_FEATURE_REMOVED` stubs.

const std = @import("std");

pub const Feature = enum(u5) {
    console = 0,
    process = 1,
    timers = 2,
    fs = 3,
    path = 4,
    os = 5,
    crypto = 6,
    http = 7,
    tls = 8,
    sqlite = 9,
    zlib = 10,
    glob = 11,
    markdown = 12,
    yaml = 13,
    dns = 14,
    sockets = 15,
    spawn = 16,
    tty = 17,
    vm = 18,
    events = 19,
    buffer = 20,
    streams = 21,
    async_hooks = 22,
    intl = 23,
    temporal = 24,
    wasm = 25,
    regex = 26,
    v8_compat = 27,
    eval_vm = 28,
    worker_threads = 29,
    fetch = 30,
    websocket = 31,

    pub fn bit(self: Feature) u32 {
        return @as(u32, 1) << @intFromEnum(self);
    }

    pub fn name(self: Feature) []const u8 {
        return @tagName(self);
    }

    /// Estimated stripped binary savings (KB) when this subsystem is trimmed out.
    pub fn estimatedKb(self: Feature) u32 {
        return switch (self) {
            .intl => 3400,
            .wasm => 1800,
            .temporal => 620,
            .eval_vm => 2400,
            .sqlite => 1250,
            .tls => 1100,
            .crypto => 480,
            .zlib => 360,
            .http, .fetch => 310,
            .regex => 290,
            .streams => 180,
            .markdown => 150,
            .yaml => 130,
            .sockets, .websocket => 140,
            .fs, .spawn => 120,
            .buffer, .events, .glob, .dns, .vm, .v8_compat, .worker_threads => 85,
            .console, .process, .timers, .path, .os, .tty, .async_hooks => 40,
        };
    }

    pub fn parse(s: []const u8) ?Feature {
        inline for (0..32) |idx| {
            const feat: Feature = @enumFromInt(idx);
            if (std.mem.eql(u8, s, @tagName(feat))) return feat;
        }
        if (std.mem.eql(u8, s, "eval")) return .eval_vm;
        if (std.mem.eql(u8, s, "child_process")) return .spawn;
        if (std.mem.eql(u8, s, "net")) return .sockets;
        if (std.mem.eql(u8, s, "gzip")) return .zlib;
        return null;
    }
};

pub const RuntimeFeatureMask = struct {
    bits: u32 = minimal_default_bits,

    pub const minimal_default_bits: u32 =
        Feature.console.bit() | Feature.process.bit();

    pub const all_noeval_bits: u32 = ~Feature.eval_vm.bit();
    pub const all_bits: u32 = 0xFFFF_FFFF;

    pub fn empty() RuntimeFeatureMask {
        return .{ .bits = 0 };
    }

    pub fn minimal() RuntimeFeatureMask {
        return .{ .bits = minimal_default_bits };
    }

    pub fn enable(self: *RuntimeFeatureMask, f: Feature) void {
        self.bits |= f.bit();
    }

    pub fn disable(self: *RuntimeFeatureMask, f: Feature) void {
        self.bits &= ~f.bit();
    }

    pub fn has(self: RuntimeFeatureMask, f: Feature) bool {
        return (self.bits & f.bit()) != 0;
    }

    pub fn merge(self: *RuntimeFeatureMask, other: RuntimeFeatureMask) void {
        self.bits |= other.bits;
    }

    /// Map a Node/Bun/Home built-in module specifier (e.g. `node:fs`, `bun:sqlite`) to its feature.
    pub fn enableForSpecifier(self: *RuntimeFeatureMask, spec: []const u8) bool {
        const clean = if (std.mem.startsWith(u8, spec, "node:"))
            spec["node:".len..]
        else if (std.mem.startsWith(u8, spec, "bun:"))
            spec["bun:".len..]
        else if (std.mem.startsWith(u8, spec, "home:"))
            spec["home:".len..]
        else
            spec;

        if (std.mem.eql(u8, clean, "fs") or std.mem.eql(u8, clean, "fs/promises")) {
            self.enable(.fs);
            self.enable(.path);
            self.enable(.buffer);
            return true;
        }
        if (std.mem.eql(u8, clean, "path") or std.mem.eql(u8, clean, "path/posix") or std.mem.eql(u8, clean, "path/win32")) {
            self.enable(.path);
            return true;
        }
        if (std.mem.eql(u8, clean, "crypto")) {
            self.enable(.crypto);
            self.enable(.buffer);
            return true;
        }
        if (std.mem.eql(u8, clean, "http") or std.mem.eql(u8, clean, "http2")) {
            self.enable(.http);
            self.enable(.sockets);
            self.enable(.streams);
            self.enable(.events);
            self.enable(.buffer);
            return true;
        }
        if (std.mem.eql(u8, clean, "https") or std.mem.eql(u8, clean, "tls")) {
            self.enable(.tls);
            self.enable(.http);
            self.enable(.sockets);
            self.enable(.crypto);
            return true;
        }
        if (std.mem.eql(u8, clean, "sqlite")) {
            self.enable(.sqlite);
            return true;
        }
        if (std.mem.eql(u8, clean, "zlib")) {
            self.enable(.zlib);
            self.enable(.buffer);
            return true;
        }
        if (std.mem.eql(u8, clean, "child_process")) {
            self.enable(.spawn);
            self.enable(.events);
            self.enable(.streams);
            return true;
        }
        if (std.mem.eql(u8, clean, "net") or std.mem.eql(u8, clean, "dgram")) {
            self.enable(.sockets);
            self.enable(.events);
            return true;
        }
        if (std.mem.eql(u8, clean, "dns") or std.mem.eql(u8, clean, "dns/promises")) {
            self.enable(.dns);
            return true;
        }
        if (std.mem.eql(u8, clean, "events")) {
            self.enable(.events);
            return true;
        }
        if (std.mem.eql(u8, clean, "buffer") or std.mem.eql(u8, clean, "string_decoder")) {
            self.enable(.buffer);
            return true;
        }
        if (std.mem.eql(u8, clean, "stream") or std.mem.eql(u8, clean, "stream/promises") or std.mem.eql(u8, clean, "stream/web")) {
            self.enable(.streams);
            self.enable(.events);
            self.enable(.buffer);
            return true;
        }
        if (std.mem.eql(u8, clean, "os")) {
            self.enable(.os);
            return true;
        }
        if (std.mem.eql(u8, clean, "tty")) {
            self.enable(.tty);
            return true;
        }
        if (std.mem.eql(u8, clean, "vm")) {
            self.enable(.vm);
            self.enable(.eval_vm);
            return true;
        }
        if (std.mem.eql(u8, clean, "async_hooks")) {
            self.enable(.async_hooks);
            return true;
        }
        if (std.mem.eql(u8, clean, "v8")) {
            self.enable(.v8_compat);
            return true;
        }
        if (std.mem.eql(u8, clean, "worker_threads")) {
            self.enable(.worker_threads);
            return true;
        }
        if (std.mem.eql(u8, clean, "timers") or std.mem.eql(u8, clean, "timers/promises")) {
            self.enable(.timers);
            return true;
        }
        if (std.mem.eql(u8, clean, "util") or std.mem.eql(u8, clean, "url") or std.mem.eql(u8, clean, "assert")) {
            return true;
        }
        return false;
    }

    pub fn estimatedSavedKb(self: RuntimeFeatureMask) u32 {
        var saved: u32 = 0;
        inline for (0..32) |idx| {
            const feat: Feature = @enumFromInt(idx);
            if (!self.has(feat)) saved += feat.estimatedKb();
        }
        return saved;
    }

    pub fn formatRemovedError(allocator: std.mem.Allocator, feat: Feature) ![]u8 {
        return std.fmt.allocPrint(
            allocator,
            "ERR_FEATURE_REMOVED: runtime feature '{s}' was stripped by --trim; rebuild with --keep={s} or --trim=off",
            .{ feat.name(), feat.name() },
        );
    }
};

/// Descriptor for each of the 29 modular builtin shims (replacing eager `evalBuiltin` in `tool_builtins.zig`).
pub const AotBuiltinShim = struct {
    id: []const u8,
    feature: Feature,
    lazy_init_symbol: []const u8,
};

pub const BUILTIN_SHIMS = [_]AotBuiltinShim{
    .{ .id = "events", .feature = .events, .lazy_init_symbol = "__home_shim_events_init" },
    .{ .id = "buffer", .feature = .buffer, .lazy_init_symbol = "__home_shim_buffer_init" },
    .{ .id = "string_decoder", .feature = .buffer, .lazy_init_symbol = "__home_shim_string_decoder_init" },
    .{ .id = "tty", .feature = .tty, .lazy_init_symbol = "__home_shim_tty_init" },
    .{ .id = "streams", .feature = .streams, .lazy_init_symbol = "__home_shim_streams_init" },
    .{ .id = "zlib", .feature = .zlib, .lazy_init_symbol = "__home_shim_zlib_init" },
    .{ .id = "glob", .feature = .glob, .lazy_init_symbol = "__home_shim_glob_init" },
    .{ .id = "file", .feature = .fs, .lazy_init_symbol = "__home_shim_file_init" },
    .{ .id = "async_hooks", .feature = .async_hooks, .lazy_init_symbol = "__home_shim_async_hooks_init" },
    .{ .id = "performance", .feature = .process, .lazy_init_symbol = "__home_shim_performance_init" },
    .{ .id = "markdown", .feature = .markdown, .lazy_init_symbol = "__home_shim_markdown_init" },
    .{ .id = "timers", .feature = .timers, .lazy_init_symbol = "__home_shim_timers_init" },
    .{ .id = "spawn", .feature = .spawn, .lazy_init_symbol = "__home_shim_spawn_init" },
    .{ .id = "exec", .feature = .spawn, .lazy_init_symbol = "__home_shim_exec_init" },
    .{ .id = "sqlite", .feature = .sqlite, .lazy_init_symbol = "__home_shim_sqlite_init" },
    .{ .id = "v8", .feature = .v8_compat, .lazy_init_symbol = "__home_shim_v8_init" },
    .{ .id = "net", .feature = .sockets, .lazy_init_symbol = "__home_shim_net_init" },
    .{ .id = "dns", .feature = .dns, .lazy_init_symbol = "__home_shim_dns_init" },
    .{ .id = "path_win32", .feature = .path, .lazy_init_symbol = "__home_shim_path_win32_init" },
    .{ .id = "vm", .feature = .vm, .lazy_init_symbol = "__home_shim_vm_init" },
    .{ .id = "parse_args", .feature = .process, .lazy_init_symbol = "__home_shim_parse_args_init" },
    .{ .id = "node_extras", .feature = .process, .lazy_init_symbol = "__home_shim_node_extras_init" },
    .{ .id = "bun_extras", .feature = .process, .lazy_init_symbol = "__home_shim_bun_extras_init" },
    .{ .id = "net_dgram", .feature = .sockets, .lazy_init_symbol = "__home_shim_net_dgram_init" },
    .{ .id = "http_wire", .feature = .http, .lazy_init_symbol = "__home_shim_http_wire_init" },
    .{ .id = "node_compat_ext", .feature = .process, .lazy_init_symbol = "__home_shim_node_compat_ext_init" },
    .{ .id = "yaml", .feature = .yaml, .lazy_init_symbol = "__home_shim_yaml_init" },
    .{ .id = "crypto", .feature = .crypto, .lazy_init_symbol = "__home_shim_crypto_init" },
    .{ .id = "builtins_core", .feature = .console, .lazy_init_symbol = "__home_shim_builtins_core_init" },
};

test "RuntimeFeatureMask maps specifiers, trims unused subsystems, and formats ERR_FEATURE_REMOVED (#1078)" {
    const testing = std.testing;
    var mask = RuntimeFeatureMask.minimal();
    try testing.expect(mask.has(.console));
    try testing.expect(!mask.has(.sqlite));
    try testing.expect(!mask.has(.intl));
    try testing.expect(!mask.has(.eval_vm));

    try testing.expect(mask.enableForSpecifier("node:fs"));
    try testing.expect(mask.has(.fs));
    try testing.expect(mask.has(.path));
    try testing.expect(mask.has(.buffer));
    try testing.expect(!mask.has(.sqlite));

    try testing.expect(mask.estimatedSavedKb() > 8000);
    const msg = try RuntimeFeatureMask.formatRemovedError(testing.allocator, .sqlite);
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "ERR_FEATURE_REMOVED") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "--keep=sqlite") != null);
}
