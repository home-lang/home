//! Wait for a socket to become readable on Windows, within a time limit.
//!
//! `std.Io.Threaded` cannot put a time limit on a socket read there: a timed
//! `net_read` or `net_receive` fails with `error.ConcurrencyUnavailable`. Its
//! sockets are AFD handles, and AFD has a poll request with a time limit of its
//! own. That request reads nothing, so no data is lost when the time runs out.

const std = @import("std");
const windows = std.os.windows;

/// `AFD_POLL_*`: ways in which a read no longer blocks.
const receive = 0x0001;
const receive_expedited = 0x0002;
const disconnect = 0x0008;
const abort = 0x0010;
const local_close = 0x0020;

/// `AFD_POLL_INFO` with room for one handle.
const PollInfo = extern struct {
    /// In units of 100 ns. Negative values count from now.
    timeout: i64,
    handle_count: u32 = 1,
    exclusive: u32 = 0,
    handle: windows.HANDLE,
    events: u32,
    status: u32 = 0,
};

/// Returns once `socket` has data, has ended or has failed; the read that
/// follows reports which. Fails with `error.Timeout` when none happens in time.
pub fn readable(io: std.Io, socket: std.Io.net.Socket.Handle, timeout: std.Io.Timeout) !void {
    const duration = timeout.toDurationFromNow(io) orelse return;
    // Zero would mean the start of 1601 rather than now.
    const ticks: i64 = @intCast(std.math.clamp(@divFloor(duration.raw.nanoseconds, 100), 1, std.math.maxInt(i64)));
    const request: PollInfo = .{
        .timeout = -ticks,
        .handle = socket,
        .events = receive | receive_expedited | disconnect | abort | local_close,
    };
    var response: PollInfo = undefined;
    const result = try io.operate(.{ .device_io_control = .{
        .file = .{ .handle = socket, .flags = .{ .nonblocking = true } },
        .code = windows.IOCTL.AFD.POLL,
        .in = std.mem.asBytes(&request),
        .out = std.mem.asBytes(&response),
    } });
    switch (result.device_io_control.u.Status) {
        .SUCCESS => {},
        .TIMEOUT => return error.Timeout,
        .INSUFFICIENT_RESOURCES => return error.SystemResources,
        else => |status| return windows.unexpectedStatus(status),
    }
}
