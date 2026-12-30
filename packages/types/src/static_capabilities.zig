//! Zero-cost compile-time capability / effect resolution (`needs` / `provide`,
//! `service` / `layer`), inspired by Blood's static effect system (RFC 0003).
//!
//! - Every service call resolves statically at compile time (zero runtime vtable
//!   overhead, compatible with D008 direct native codegen and `--kernel`).
//! - Empty `needs {}` cleanly defines pure functions allowed inside `requires`/`ensures`
//!   contracts (RFC 0002) and `comptime`.
//! - Wrapping layers stack left-to-right above base providers and drop LIFO.
//! - Parallel worker scopes require every captured service to be marked `shareable`.

const std = @import("std");

pub const CapabilityError = error{
    MissingProvider,
    ServiceNotShareable,
    ImpureContractCall,
    DuplicateService,
};

pub const ServiceDef = struct {
    name: []const u8,
    shareable: bool = false,
    default_layer: ?[]const u8 = null,
};

pub const LayerDef = struct {
    name: []const u8,
    provides_service: []const u8,
    /// Services required to construct or run this layer (may include `provides_service` for wrapping layers).
    needs: []const []const u8 = &.{},
    shareable: bool = false,
    stateful: bool = false,
};

pub const ProvideFrame = struct {
    service: []const u8,
    layer: []const u8,
    shareable: bool,
    depth: usize,
};

pub const CapabilityResolver = struct {
    allocator: std.mem.Allocator,
    services: std.StringHashMap(ServiceDef),
    layers: std.StringHashMap(LayerDef),
    provide_stack: std.ArrayList(ProvideFrame) = .empty,
    teardown_order: std.ArrayList([]const u8) = .empty,
    scope_depth: usize = 0,

    pub fn init(allocator: std.mem.Allocator) CapabilityResolver {
        return .{
            .allocator = allocator,
            .services = std.StringHashMap(ServiceDef).init(allocator),
            .layers = std.StringHashMap(LayerDef).init(allocator),
        };
    }

    pub fn deinit(self: *CapabilityResolver) void {
        self.services.deinit();
        self.layers.deinit();
        self.provide_stack.deinit(self.allocator);
        self.teardown_order.deinit(self.allocator);
    }

    pub fn registerService(self: *CapabilityResolver, def: ServiceDef) !void {
        if (self.services.contains(def.name)) return error.DuplicateService;
        try self.services.put(def.name, def);
    }

    pub fn registerLayer(self: *CapabilityResolver, def: LayerDef) !void {
        try self.layers.put(def.name, def);
    }

    /// Enter a `provide { L1, L2, ... }` block. Wrapping layers (`layer S.Wrap: S needs { S }`)
    /// resolve their inner dependency against the previously stacked provider in the same or outer scope.
    pub fn enterProvide(self: *CapabilityResolver, layer_names: []const []const u8) !void {
        self.scope_depth += 1;
        errdefer self.scope_depth -|= 1;

        for (layer_names) |lname| {
            const layer = self.layers.get(lname) orelse return error.MissingProvider;
            for (layer.needs) |req| {
                if (self.resolveProvider(req) == null) return error.MissingProvider;
            }
            try self.provide_stack.append(self.allocator, .{
                .service = layer.provides_service,
                .layer = layer.name,
                .shareable = layer.shareable,
                .depth = self.scope_depth,
            });
        }
    }

    /// Exit a `provide` block, recording stateful layers in strict LIFO teardown order.
    pub fn exitProvide(self: *CapabilityResolver) !void {
        while (self.provide_stack.items.len > 0) {
            const top = self.provide_stack.items[self.provide_stack.items.len - 1];
            if (top.depth < self.scope_depth) break;
            _ = self.provide_stack.pop();
            if (self.layers.get(top.layer)) |l| {
                if (l.stateful) try self.teardown_order.append(self.allocator, top.layer);
            }
        }
        self.scope_depth -|= 1;
    }

    /// Resolve the active innermost provider layer for `service_name` (or its default layer).
    pub fn resolveProvider(self: *const CapabilityResolver, service_name: []const u8) ?[]const u8 {
        var i: usize = self.provide_stack.items.len;
        while (i > 0) {
            i -= 1;
            const frame = self.provide_stack.items[i];
            if (std.mem.eql(u8, frame.service, service_name)) return frame.layer;
        }
        if (self.services.get(service_name)) |svc| {
            return svc.default_layer;
        }
        return null;
    }

    /// Verify every capability required by a call site is satisfied (either lexically
    /// provided or declared in the caller's own `needs` row). When `in_parallel_worker`
    /// is true, every resolved service/layer must be `shareable`.
    pub fn checkCallNeeds(
        self: *const CapabilityResolver,
        callee_needs: []const []const u8,
        caller_needs: []const []const u8,
        in_parallel_worker: bool,
    ) CapabilityError!void {
        for (callee_needs) |req| {
            const in_caller = blk: {
                for (caller_needs) |c| {
                    if (std.mem.eql(u8, c, req)) break :blk true;
                }
                break :blk false;
            };
            const provided = self.resolveProvider(req);
            if (!in_caller and provided == null) return error.MissingProvider;

            if (in_parallel_worker) {
                var is_shareable = false;
                if (provided) |lname| {
                    if (self.layers.get(lname)) |l| is_shareable = l.shareable;
                } else if (self.services.get(req)) |svc| {
                    is_shareable = svc.shareable;
                }
                if (!is_shareable) return error.ServiceNotShareable;
            }
        }
    }

    /// RFC 0002 purity check: functions called inside `requires`/`ensures` contracts
    /// or `comptime` must declare empty `needs {}`.
    pub fn checkContractPurity(callee_needs: []const []const u8) CapabilityError!void {
        if (callee_needs.len > 0) return error.ImpureContractCall;
    }
};

test "CapabilityResolver: wrapping layers stack, drop LIFO, enforce shareable and purity" {
    var cr = CapabilityResolver.init(std.testing.allocator);
    defer cr.deinit();

    try cr.registerService(.{ .name = "std.sys.Fs", .shareable = true });
    try cr.registerService(.{ .name = "std.sys.Clock", .shareable = true });
    try cr.registerLayer(.{ .name = "std.sys.MemFs", .provides_service = "std.sys.Fs", .shareable = true, .stateful = true });
    try cr.registerLayer(.{ .name = "Fs.AuditWrap", .provides_service = "std.sys.Fs", .needs = &.{"std.sys.Fs"}, .shareable = false, .stateful = true });

    // Without provide or caller needs -> MissingProvider.
    try std.testing.expectError(error.MissingProvider, cr.checkCallNeeds(&.{"std.sys.Fs"}, &.{}, false));

    // Provide base + wrapping layer: innermost wins.
    try cr.enterProvide(&.{ "std.sys.MemFs", "Fs.AuditWrap" });
    try std.testing.expectEqualStrings("Fs.AuditWrap", cr.resolveProvider("std.sys.Fs").?);
    try cr.checkCallNeeds(&.{"std.sys.Fs"}, &.{}, false);

    // Parallel worker rejects non-shareable wrapping layer!
    try std.testing.expectError(error.ServiceNotShareable, cr.checkCallNeeds(&.{"std.sys.Fs"}, &.{}, true));

    // LIFO stateful teardown order: Fs.AuditWrap drops before std.sys.MemFs.
    try cr.exitProvide();
    try std.testing.expectEqual(@as(usize, 2), cr.teardown_order.items.len);
    try std.testing.expectEqualStrings("Fs.AuditWrap", cr.teardown_order.items[0]);
    try std.testing.expectEqualStrings("std.sys.MemFs", cr.teardown_order.items[1]);

    // Purity check rejects any non-empty `needs` inside contracts.
    try CapabilityResolver.checkContractPurity(&.{});
    try std.testing.expectError(error.ImpureContractCall, CapabilityResolver.checkContractPurity(&.{"std.sys.Clock"}));
}
