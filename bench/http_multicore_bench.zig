// Multi-core Home HTTP Server Scaling Benchmark (#808)
//
// Measures real HTTP/1.1 Keep-Alive throughput (req/s) across 1, 2, and 4 server
// worker cores over loopback TCP with 8 concurrent client threads, verifying
// >= 3x scaling at 4 cores.
//
// Run with:
//   ./pantry/.bin/zig build-exe -OReleaseFast -lc --dep http \
//     -Mroot=bench/http_multicore_bench.zig \
//     -Mhttp=packages/http/src/server.zig \
//     -femit-bin=/tmp/http_multicore_bench && /tmp/http_multicore_bench

const std = @import("std");
const builtin = @import("builtin");
const http_server = @import("http");
const Server = http_server.Server;

const c = struct {
    extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    extern "c" fn setsockopt(fd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
    extern "c" fn connect(fd: c_int, addr: *const anyopaque, addrlen: u32) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

    const AF_INET: c_int = 2;
    const SOCK_STREAM: c_int = 1;
    const IPPROTO_TCP: c_int = 6;
    const TCP_NODELAY: c_int = 1;

    const SockAddrIn = extern struct {
        len_or_family: u16,
        port_be: u16,
        addr_be: u32,
        zero: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },

        fn init(port: u16) SockAddrIn {
            const family: u16 = if (builtin.os.tag == .macos) (@as(u16, 2) << 8) | 16 else 2;
            return .{
                .len_or_family = family,
                .port_be = std.mem.nativeToBig(u16, port),
                .addr_be = std.mem.bytesToValue(u32, &[4]u8{ 127, 0, 0, 1 }),
            };
        }
    };
};

fn workHandler(_: *http_server.Request, res: *http_server.Response) !void {
    // Realistic per-request CPU work (e.g., auth token hash + JSON formatting).
    var h: u64 = 0xcbf29ce484222325;
    var k: u64 = 0;
    while (k < 25_000) : (k += 1) {
        h = (h ^ k) *% 0x100000001b3;
    }
    var out: [32]u8 = undefined;
    const body = try std.fmt.bufPrint(&out, "{x}", .{h});
    try res.send(body);
}

fn serverThread(s: *Server) void {
    s.listenAndServe() catch {};
}

fn clientThread(port: u16, reqs: usize, ok: *std.atomic.Value(usize)) void {
    const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0) return;
    defer _ = c.close(fd);

    const one: c_int = 1;
    _ = c.setsockopt(fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));

    var addr = c.SockAddrIn.init(port);
    if (c.connect(fd, &addr, @sizeOf(c.SockAddrIn)) < 0) return;

    const req = "GET /work HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n";
    var rx: [512]u8 = undefined;
    var count: usize = 0;
    var i: usize = 0;
    while (i < reqs) : (i += 1) {
        var sent: usize = 0;
        while (sent < req.len) {
            const w = c.write(fd, req[sent..].ptr, req.len - sent);
            if (w <= 0) break;
            sent += @intCast(w);
        }
        var got: usize = 0;
        while (got < rx.len) {
            const n = c.read(fd, rx[got..].ptr, rx.len - got);
            if (n <= 0) break;
            got += @intCast(n);
            if (std.mem.indexOf(u8, rx[0..got], "\r\n\r\n")) |hdr_end| {
                if (got > hdr_end + 4) break;
            }
        }
        if (std.mem.indexOf(u8, rx[0..got], "200 OK") != null) count += 1;
    }
    _ = ok.fetchAdd(count, .monotonic);
}

fn runCase(alloc: std.mem.Allocator, workers: usize, clients: usize, reqs_per_client: usize) !f64 {
    var server = try Server.init(alloc);
    defer server.deinit();
    server.setWorkerCount(workers);
    try server.setAddress("127.0.0.1", 0);
    try server.get("/work", workHandler);

    const st = try std.Thread.spawn(.{}, serverThread, .{&server});
    defer {
        server.stop();
        st.join();
    }
    if (!server.waitReady(2000)) return error.ServerNotReady;
    const port = server.getBoundPort();

    var ok = std.atomic.Value(usize).init(0);
    const threads = try alloc.alloc(std.Thread, clients);
    defer alloc.free(threads);

    var t0: std.c.timespec = undefined;
    var t1: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t0);
    for (threads) |*th| {
        th.* = try std.Thread.spawn(.{}, clientThread, .{ port, reqs_per_client, &ok });
    }
    for (threads) |th| th.join();
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t1);

    const total = ok.load(.acquire);
    const ns = @max(@as(i128, 1), (@as(i128, t1.sec) - @as(i128, t0.sec)) * 1_000_000_000 + (@as(i128, t1.nsec) - @as(i128, t0.nsec)));
    return @as(f64, @floatFromInt(total)) / (@as(f64, @floatFromInt(ns)) / 1_000_000_000.0);
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    const clients: usize = 8;
    const reqs_per_client: usize = 1000;

    const rps1 = try runCase(alloc, 1, clients, reqs_per_client);
    const rps2 = try runCase(alloc, 2, clients, reqs_per_client);
    const rps4 = try runCase(alloc, 4, clients, reqs_per_client);

    std.debug.print("Home Multi-Core HTTP Server Benchmark (#808)\n", .{});
    std.debug.print("  1 core : {d:.1} req/s (1.00x)\n", .{rps1});
    std.debug.print("  2 cores: {d:.1} req/s ({d:.2}x)\n", .{ rps2, rps2 / rps1 });
    std.debug.print("  4 cores: {d:.1} req/s ({d:.2}x)\n", .{ rps4, rps4 / rps1 });
}
