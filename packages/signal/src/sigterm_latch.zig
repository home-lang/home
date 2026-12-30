//! Async-signal-safe process-wide `SIGTERM` / `SIGINT` bitmask latch,
//! inspired by Blood's `std/rt/sigterm_latch.blood` (RFC 0003 Wave 2).
//!
//! Touches ONLY a single atomic `u32` word (zero heap, zero TLS, zero `errno`)
//! so a process-directed `SIGTERM` delivered to an idle worker thread is latched
//! cleanly for process-group reaping without terminating mid-cleanup.

const std = @import("std");
const builtin = @import("builtin");

pub const SIG_EXT_BIT: u32 = 1 << 0;
pub const SIG_BATCH_BIT: u32 = 1 << 1;
pub const SIG_ALL_BITS: u32 = SIG_EXT_BIT | SIG_BATCH_BIT;

var g_pending_bits: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// Async-signal-safe handler suitable for `sigaction(2)`.
pub fn handleSignal(signo: c_int) callconv(.c) void {
    const SIGTERM_NUM: c_int = 15;
    if (signo == SIGTERM_NUM) {
        _ = g_pending_bits.fetchOr(SIG_ALL_BITS, .release);
    }
}

/// Latch pending bits programmatically (used by tests or synthetic triggers).
pub fn latchAll() void {
    _ = g_pending_bits.fetchOr(SIG_ALL_BITS, .release);
}

fn clearBits(mask: u32) bool {
    var cur = g_pending_bits.load(.acquire);
    while ((cur & mask) != 0) {
        if (g_pending_bits.cmpxchgWeak(cur, cur & ~mask, .acq_rel, .acquire)) |prev| {
            cur = prev;
        } else {
            return true;
        }
    }
    return false;
}

/// Atomically consume the external driver `SIGTERM` bit, preserving any active
/// batch-window bit for concurrent child process-group reapers.
pub fn takeExternal() bool {
    return clearBits(SIG_EXT_BIT);
}

/// Atomically consume the batch-window `SIGTERM` bit without disturbing the
/// external driver bit.
pub fn takeBatch() bool {
    return clearBits(SIG_BATCH_BIT);
}

pub fn isPending(mask: u32) bool {
    return (g_pending_bits.load(.acquire) & mask) != 0;
}

pub fn resetForTest() void {
    g_pending_bits.store(0, .release);
}

/// Install `handleSignal` via POSIX `sigaction` on macOS/Linux.
pub fn installPosixSigterm() bool {
    if (comptime builtin.os.tag == .windows) return false;
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    return true;
}

test "sigterm_latch: independent external and batch bit consumption" {
    resetForTest();
    try std.testing.expect(!takeExternal());
    try std.testing.expect(!takeBatch());

    handleSignal(15);
    try std.testing.expect(isPending(SIG_EXT_BIT));
    try std.testing.expect(isPending(SIG_BATCH_BIT));

    // Consuming external bit keeps batch bit intact.
    try std.testing.expect(takeExternal());
    try std.testing.expect(!takeExternal());
    try std.testing.expect(isPending(SIG_BATCH_BIT));

    // Consuming batch bit clears it cleanly.
    try std.testing.expect(takeBatch());
    try std.testing.expect(!takeBatch());
}
