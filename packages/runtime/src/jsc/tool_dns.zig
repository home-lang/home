//! Native resolver bridge for the repository-tool host's owning task queue.
const std = @import("std");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const fs = @import("tool_fs.zig");
const native = @import("tool_dns_lookup.zig");

const Query = struct { hostname: []u8, family: u8, flags: u32 };

/// The arguments (hostname, family, flags), or null when they are not that.
fn queryFrom(c: *types.JSContextRef, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) ?Query {
    if (count != 3 or !api.JSValueIsString(c, args[0]) or !api.JSValueIsNumber(c, args[1]) or !api.JSValueIsNumber(c, args[2])) return null;
    const family = api.JSValueToNumber(c, args[1], exception);
    const flags = api.JSValueToNumber(c, args[2], exception);
    if ((family != 0 and family != 4 and family != 6) or !std.math.isFinite(flags) or flags < 0 or flags > std.math.maxInt(u32) or @trunc(flags) != flags) return null;
    const hostname = fs.string(c, args[0], std.heap.smp_allocator) orelse return null;
    return .{ .hostname = hostname, .family = @intFromFloat(family), .flags = @intFromFloat(flags) };
}

/// Look a name up and write the outcome as JSON. Blocks for as long as the
/// system's resolver does. Null only when there is no memory for the answer.
fn answerTo(query: Query) ?[]u8 {
    const allocator = std.heap.smp_allocator;
    var answer = native.lookup(allocator, query.hostname, query.family, query.flags) catch |err|
        return std.json.Stringify.valueAlloc(allocator, .{ .host_error = @errorName(err) }, .{}) catch null;
    defer answer.deinit(allocator);
    return std.json.Stringify.valueAlloc(allocator, .{ .records = answer.records.items, .failure = answer.failure }, .{}) catch null;
}

fn lookup(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count == 0) return api.JSValueMakeNumber(c, @floatFromInt(native.hintsMask()));
    const query = queryFrom(c, count, args, exception) orelse return api.JSValueMakeNull(c);
    defer std.heap.smp_allocator.free(query.hostname);
    const json = answerTo(query) orelse return api.JSValueMakeNull(c);
    defer std.heap.smp_allocator.free(json);
    return fs.text(c, json);
}

/// A lookup on its own thread, so the program goes on while the resolver waits
/// for a server.
const Background = struct {
    const State = enum(u8) { free, running, done };
    state: std.atomic.Value(State) = .init(.free),
    id: std.atomic.Value(u64) = .init(0),
    query: Query = undefined,
    json: ?[]u8 = null,
    wake: *const fn () void = undefined,
};

var background: [32]Background = @splat(.{});
var next_id: std.atomic.Value(u64) = .init(1);

fn work(slot: *Background) void {
    slot.json = answerTo(slot.query);
    std.heap.smp_allocator.free(slot.query.hostname);
    const wake = slot.wake;
    slot.state.store(.done, .release);
    wake();
}

/// Start a lookup on another thread. Its id, or null when that cannot be done
/// now and the caller has to wait for the answer itself. `wake` is called, on
/// that thread, when there is something to take.
pub fn start(c: *types.JSContextRef, count: usize, args: [*c]const ?*types.JSValue, wake: *const fn () void) ?*types.JSValue {
    const query = queryFrom(c, count, args, null) orelse return api.JSValueMakeNull(c);
    for (&background) |*slot| {
        if (slot.state.cmpxchgStrong(.free, .running, .acq_rel, .acquire) != null) continue;
        const id = next_id.fetchAdd(1, .monotonic);
        slot.query = query;
        slot.json = null;
        slot.wake = wake;
        slot.id.store(id, .release);
        const thread = std.Thread.spawn(.{}, work, .{slot}) catch {
            slot.id.store(0, .release);
            slot.state.store(.free, .release);
            break;
        };
        thread.detach();
        return api.JSValueMakeNumber(c, @floatFromInt(id));
    }
    std.heap.smp_allocator.free(query.hostname);
    return api.JSValueMakeNull(c);
}

/// The outcome of a lookup that was started, once. Undefined while it runs.
pub fn take(c: *types.JSContextRef, id: u64) ?*types.JSValue {
    for (&background) |*slot| {
        if (slot.id.load(.acquire) != id) continue;
        if (slot.state.load(.acquire) != .done) return api.JSValueMakeUndefined(c);
        const json = slot.json;
        slot.id.store(0, .release);
        slot.state.store(.free, .release);
        const text = json orelse return api.JSValueMakeNull(c);
        defer std.heap.smp_allocator.free(text);
        return fs.text(c, text);
    }
    return api.JSValueMakeNull(c);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    @import("callback.zig").registerCallback(ctx, global, "__home_tool_dns_lookup", lookup);
}
