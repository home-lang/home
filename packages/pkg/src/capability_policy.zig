//! Zero-trust compile-time package capability & FFI sandboxing (RFC 0003).
//!
//! Security model inspired by Blood's `package.blood` / `workspace.blood` grants:
//! - Fetched external dependencies default to `caps: []` and `allow_ffi: false`.
//! - Fetched dependencies can NEVER use `unsafe` / raw pointers even when `allow_ffi: true`
//!   is granted (only `std`, the compiler, and local packages declaring `ffi` can).
//! - Direct dependencies receive `intersect(dep_grant.caps, dep_manifest.caps)`.
//! - Transitive dependencies require an explicit root `Grant { via: [...], caps, allow_ffi }`;
//!   `grants` declared inside fetched dependencies are ignored.
//! - `@export` / `@c_fn` callbacks in fetched deps must be allowlisted by exact name.

const std = @import("std");

pub const HostCap = enum(u4) {
    fs = 0,
    net = 1,
    process = 2,
    env = 3,
    stdio = 4,
    tty = 5,
    clock = 6,
    random = 7,
    db = 8,
    scheduler = 9,

    pub fn parse(name: []const u8) ?HostCap {
        inline for (std.meta.fields(HostCap)) |f| {
            if (std.ascii.eqlIgnoreCase(name, f.name)) {
                return @enumFromInt(f.value);
            }
        }
        return null;
    }
};

pub const CapSet = struct {
    bits: u16 = 0,

    pub const empty = CapSet{ .bits = 0 };
    pub const all = CapSet{ .bits = (1 << 10) - 1 };

    pub fn fromSlice(caps: []const HostCap) CapSet {
        var s = CapSet.empty;
        for (caps) |c| s.add(c);
        return s;
    }

    pub fn add(self: *CapSet, cap: HostCap) void {
        self.bits |= (@as(u16, 1) << @intFromEnum(cap));
    }

    pub fn contains(self: CapSet, cap: HostCap) bool {
        return (self.bits & (@as(u16, 1) << @intFromEnum(cap))) != 0;
    }

    pub fn isSubsetOf(self: CapSet, allowed: CapSet) bool {
        return (self.bits & ~allowed.bits) == 0;
    }

    pub fn intersect(a: CapSet, b: CapSet) CapSet {
        return .{ .bits = a.bits & b.bits };
    }

    pub fn missing(requested: CapSet, allowed: CapSet) CapSet {
        return .{ .bits = requested.bits & ~allowed.bits };
    }
};

pub const PackageOrigin = enum {
    std_lib,
    local_workspace,
    fetched_external,
};

pub const DepGrant = struct {
    name: []const u8,
    caps: CapSet = CapSet.empty,
    allow_ffi: bool = false,
    allow_callbacks: []const []const u8 = &.{},
};

pub const TransitiveGrant = struct {
    /// Chain starting at a direct dependency of the root package, ending at target dep.
    via: []const []const u8,
    caps: CapSet = CapSet.empty,
    allow_ffi: bool = false,
    allow_callbacks: []const []const u8 = &.{},
};

pub const PackageUsage = struct {
    name: []const u8,
    origin: PackageOrigin,
    /// Dependency path from root (e.g. `["http"]` for direct, `["http", "tls"]` for transitive).
    via_chain: []const []const u8,
    /// Package's own declared cap ceiling (optional for local workspace members).
    declared_caps: ?CapSet = null,
    /// Host capabilities actually used by the package's code.
    used_caps: CapSet = CapSet.empty,
    uses_ffi: bool = false,
    uses_unsafe_raw_ptr: bool = false,
    exported_callbacks: []const []const u8 = &.{},
};

pub const PolicyViolation = error{
    UngrantedHostCapability,
    UngrantedFfi,
    FetchedUnsafeForbidden,
    UngrantedCallback,
    InvalidTransitiveGrantRoot,
};

pub const RootCapabilityPolicy = struct {
    root_caps: CapSet = CapSet.all,
    direct_deps: []const DepGrant = &.{},
    transitive_grants: []const TransitiveGrant = &.{},

    fn findDirect(self: *const RootCapabilityPolicy, name: []const u8) ?DepGrant {
        for (self.direct_deps) |d| {
            if (std.mem.eql(u8, d.name, name)) return d;
        }
        return null;
    }

    fn findTransitive(self: *const RootCapabilityPolicy, via: []const []const u8) ?TransitiveGrant {
        for (self.transitive_grants) |g| {
            if (g.via.len != via.len) continue;
            var match = true;
            for (g.via, via) |a, b| {
                if (!std.mem.eql(u8, a, b)) {
                    match = false;
                    break;
                }
            }
            if (match) return g;
        }
        return null;
    }

    fn callbackAllowed(allowlist: []const []const u8, cb: []const u8) bool {
        for (allowlist) |allowed| {
            if (std.mem.eql(u8, allowed, cb)) return true;
        }
        return false;
    }

    /// Statically validate one package's actual host capabilities, FFI usage,
    /// callbacks, and `unsafe` raw-pointer usage against the root manifest policy.
    pub fn checkPackage(self: *const RootCapabilityPolicy, pkg: PackageUsage) PolicyViolation!void {
        // Hard security boundary: downloaded packages may NEVER use `unsafe` raw pointers,
        // even if `allow_ffi: true` is granted.
        if (pkg.origin == .fetched_external and pkg.uses_unsafe_raw_ptr) {
            return error.FetchedUnsafeForbidden;
        }

        if (pkg.origin == .std_lib) return;

        if (pkg.origin == .local_workspace) {
            const ceiling = pkg.declared_caps orelse self.root_caps;
            if (!pkg.used_caps.isSubsetOf(ceiling)) return error.UngrantedHostCapability;
            return;
        }

        // Fetched external dependency: default caps = empty, allow_ffi = false.
        var granted_caps = CapSet.empty;
        var allow_ffi = false;
        var allow_callbacks: []const []const u8 = &.{};

        if (pkg.via_chain.len == 1) {
            if (self.findDirect(pkg.via_chain[0])) |d| {
                granted_caps = d.caps;
                allow_ffi = d.allow_ffi;
                allow_callbacks = d.allow_callbacks;
            }
        } else if (pkg.via_chain.len > 1) {
            // Root of transitive `via` must be a declared direct dependency.
            if (self.findDirect(pkg.via_chain[0]) == null) {
                return error.InvalidTransitiveGrantRoot;
            }
            if (self.findTransitive(pkg.via_chain)) |g| {
                granted_caps = g.caps;
                allow_ffi = g.allow_ffi;
                allow_callbacks = g.allow_callbacks;
            }
        }

        // Narrow by root_caps and by the package's own declared caps (if any).
        granted_caps = CapSet.intersect(granted_caps, self.root_caps);
        if (pkg.declared_caps) |decl| {
            granted_caps = CapSet.intersect(granted_caps, decl);
        }

        if (!pkg.used_caps.isSubsetOf(granted_caps)) return error.UngrantedHostCapability;
        if (pkg.uses_ffi and !allow_ffi) return error.UngrantedFfi;
        for (pkg.exported_callbacks) |cb| {
            if (!callbackAllowed(allow_callbacks, cb)) return error.UngrantedCallback;
        }
    }
};

test "RootCapabilityPolicy: zero-trust defaults, transitive grants, callbacks, and fetched unsafe ban" {
    const policy = RootCapabilityPolicy{
        .root_caps = CapSet.all,
        .direct_deps = &.{
            .{ .name = "http", .caps = CapSet.fromSlice(&.{ .net, .clock }), .allow_ffi = false },
            .{ .name = "ui", .caps = CapSet.empty, .allow_ffi = true, .allow_callbacks = &.{"home_ui_relayout_cb"} },
        },
        .transitive_grants = &.{
            .{ .via = &.{ "http", "tls" }, .caps = CapSet.fromSlice(&.{.fs}), .allow_ffi = false },
        },
    };

    // Pure fetched dep with no grants passes with empty caps.
    try policy.checkPackage(.{
        .name = "csv",
        .origin = .fetched_external,
        .via_chain = &.{"csv"},
        .used_caps = CapSet.empty,
    });

    // Fetched dep using Fs without grant -> UngrantedHostCapability.
    try std.testing.expectError(error.UngrantedHostCapability, policy.checkPackage(.{
        .name = "csv",
        .origin = .fetched_external,
        .via_chain = &.{"csv"},
        .used_caps = CapSet.fromSlice(&.{.fs}),
    }));

    // Transitive `http -> tls` with explicit root Grant for `.fs` passes, `.net` fails.
    try policy.checkPackage(.{
        .name = "tls",
        .origin = .fetched_external,
        .via_chain = &.{ "http", "tls" },
        .used_caps = CapSet.fromSlice(&.{.fs}),
    });
    try std.testing.expectError(error.UngrantedHostCapability, policy.checkPackage(.{
        .name = "tls",
        .origin = .fetched_external,
        .via_chain = &.{ "http", "tls" },
        .used_caps = CapSet.fromSlice(&.{ .fs, .net }),
    }));

    // Callback allowlist check on `ui`.
    try policy.checkPackage(.{
        .name = "ui",
        .origin = .fetched_external,
        .via_chain = &.{"ui"},
        .uses_ffi = true,
        .exported_callbacks = &.{"home_ui_relayout_cb"},
    });
    try std.testing.expectError(error.UngrantedCallback, policy.checkPackage(.{
        .name = "ui",
        .origin = .fetched_external,
        .via_chain = &.{"ui"},
        .uses_ffi = true,
        .exported_callbacks = &.{"rogue_cb"},
    }));

    // Even with `allow_ffi: true`, fetched packages can NEVER use `unsafe` raw pointers!
    try std.testing.expectError(error.FetchedUnsafeForbidden, policy.checkPackage(.{
        .name = "ui",
        .origin = .fetched_external,
        .via_chain = &.{"ui"},
        .uses_ffi = true,
        .uses_unsafe_raw_ptr = true,
    }));
}
