// Home Programming Language - Signal Handling
// Cross-platform signal handling with handlers and masking

const std = @import("std");
const builtin = @import("builtin");
pub const sigterm_latch = @import("sigterm_latch.zig");

const is_darwin = builtin.os.tag.isDarwin();

/// Signal types (OS-accurate POSIX signal numbers)
pub const Signal = enum(i32) {
    SIGHUP = 1, // Hangup
    SIGINT = 2, // Interrupt (Ctrl+C)
    SIGQUIT = 3, // Quit
    SIGILL = 4, // Illegal instruction
    SIGTRAP = 5, // Trace trap
    SIGABRT = 6, // Abort
    SIGBUS = if (is_darwin) 10 else 7, // Bus error
    SIGFPE = 8, // Floating point exception
    SIGKILL = 9, // Kill (cannot be caught)
    SIGUSR1 = if (is_darwin) 30 else 10, // User-defined signal 1
    SIGSEGV = 11, // Segmentation fault
    SIGUSR2 = if (is_darwin) 31 else 12, // User-defined signal 2
    SIGPIPE = 13, // Broken pipe
    SIGALRM = 14, // Alarm clock
    SIGTERM = 15, // Termination
    SIGCHLD = if (is_darwin) 20 else 17, // Child status changed
    SIGCONT = if (is_darwin) 19 else 18, // Continue
    SIGSTOP = if (is_darwin) 17 else 19, // Stop (cannot be caught)
    SIGTSTP = if (is_darwin) 18 else 20, // Stop typed at terminal
    SIGTTIN = 21, // Background read from tty
    SIGTTOU = 22, // Background write to tty
    SIGURG = if (is_darwin) 16 else 23, // Urgent condition on socket
    SIGXCPU = 24, // CPU time limit exceeded
    SIGXFSZ = 25, // File size limit exceeded
    SIGVTALRM = 26, // Virtual alarm clock
    SIGPROF = 27, // Profiling alarm clock
    SIGWINCH = 28, // Window size change
    SIGIO = if (is_darwin) 23 else 29, // I/O now possible
    SIGPWR = if (is_darwin) 29 else 30, // Power failure / SIGINFO slot on Darwin

    pub fn toInt(self: Signal) i32 {
        return @intFromEnum(self);
    }

    pub fn fromInt(value: i32) ?Signal {
        inline for (@typeInfo(Signal).@"enum".field_values) |fvalue| {
            if (value == fvalue) return @enumFromInt(value);
        }
        return null;
    }

    /// Get human-readable signal name
    pub fn name(self: Signal) []const u8 {
        return switch (self) {
            .SIGHUP => "SIGHUP",
            .SIGINT => "SIGINT",
            .SIGQUIT => "SIGQUIT",
            .SIGILL => "SIGILL",
            .SIGTRAP => "SIGTRAP",
            .SIGABRT => "SIGABRT",
            .SIGBUS => "SIGBUS",
            .SIGFPE => "SIGFPE",
            .SIGKILL => "SIGKILL",
            .SIGUSR1 => "SIGUSR1",
            .SIGSEGV => "SIGSEGV",
            .SIGUSR2 => "SIGUSR2",
            .SIGPIPE => "SIGPIPE",
            .SIGALRM => "SIGALRM",
            .SIGTERM => "SIGTERM",
            .SIGCHLD => "SIGCHLD",
            .SIGCONT => "SIGCONT",
            .SIGSTOP => "SIGSTOP",
            .SIGTSTP => "SIGTSTP",
            .SIGTTIN => "SIGTTIN",
            .SIGTTOU => "SIGTTOU",
            .SIGURG => "SIGURG",
            .SIGXCPU => "SIGXCPU",
            .SIGXFSZ => "SIGXFSZ",
            .SIGVTALRM => "SIGVTALRM",
            .SIGPROF => "SIGPROF",
            .SIGWINCH => "SIGWINCH",
            .SIGIO => "SIGIO",
            .SIGPWR => "SIGPWR",
        };
    }
};

/// Signal handler function type
pub const Handler = *const fn (signal: Signal) void;

/// Default signal actions
pub const Action = enum {
    default, // Default action (usually terminate)
    ignore, // Ignore the signal
    handler, // Call custom handler
};

// Async-signal-safe atomic handler table (covers signals 0..63)
var handlers: [64]std.atomic.Value(?Handler) = @splat(std.atomic.Value(?Handler).init(null));
var original_handlers: [64]std.atomic.Value(?*const anyopaque) = @splat(std.atomic.Value(?*const anyopaque).init(null));

/// Send a signal to a process
pub fn kill(pid: std.posix.pid_t, sig: Signal) !void {
    if (builtin.os.tag == .windows) {
        return error.OperationNotSupported;
    }

    try std.posix.kill(pid, @enumFromInt(@as(u6, @intCast(sig.toInt()))));
}

/// Send a signal to the current process
pub fn raise(sig: Signal) !void {
    if (builtin.os.tag == .windows) {
        return error.OperationNotSupported;
    }

    const c = struct {
        extern "c" fn raise(c_int) c_int;
    };

    const result = c.raise(@intCast(sig.toInt()));
    if (result != 0) {
        return error.RaiseFailed;
    }
}

fn toPosixSig(sig: Signal) std.posix.SIG {
    const Tag = @typeInfo(std.posix.SIG).@"enum".tag_type;
    return @enumFromInt(@as(Tag, @intCast(sig.toInt())));
}

fn validateCatchableSignal(sig: Signal) !usize {
    if (sig == .SIGKILL or sig == .SIGSTOP) {
        return error.InvalidSignal;
    }
    const sig_num = sig.toInt();
    if (sig_num <= 0 or sig_num >= handlers.len) {
        return error.InvalidSignal;
    }
    return @intCast(sig_num);
}

fn posixSignalTrampoline(s: std.posix.SIG) callconv(.c) void {
    const sig_num: i32 = @intCast(@intFromEnum(s));
    if (sig_num <= 0 or sig_num >= handlers.len) return;
    const sig_enum = Signal.fromInt(sig_num) orelse return;
    if (handlers[@intCast(sig_num)].load(.acquire)) |h| {
        h(sig_enum);
    }
}

/// Set a signal handler (Unix-only, uses POSIX sigaction with SA_RESTART)
pub fn setHandler(sig: Signal, handler: Handler) !void {
    if (builtin.os.tag == .windows) {
        return error.OperationNotSupported;
    }

    const idx = try validateCatchableSignal(sig);

    // Store the handler atomically BEFORE installing the OS signal handler;
    // restore previous entry if sigaction fails.
    const prev = handlers[idx].swap(handler, .acq_rel);

    const act = std.posix.Sigaction{
        .handler = .{ .handler = posixSignalTrampoline },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    var old_act: std.posix.Sigaction = undefined;

    const rc = std.posix.system.sigaction(toPosixSig(sig), &act, &old_act);
    if (std.posix.errno(rc) != .SUCCESS) {
        handlers[idx].store(prev, .release);
        return error.InvalidSignal;
    }

    const old_ptr: ?*const anyopaque = if (old_act.handler.handler) |h| @ptrCast(h) else null;
    original_handlers[idx].store(old_ptr, .release);
}

/// Reset signal to default handler
pub fn resetHandler(sig: Signal) !void {
    if (builtin.os.tag == .windows) {
        return error.OperationNotSupported;
    }

    const idx = try validateCatchableSignal(sig);

    const act = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    const rc = std.posix.system.sigaction(toPosixSig(sig), &act, null);
    if (std.posix.errno(rc) != .SUCCESS) {
        return error.InvalidSignal;
    }

    handlers[idx].store(null, .release);
}

/// Ignore a signal
pub fn ignore(sig: Signal) !void {
    if (builtin.os.tag == .windows) {
        return error.OperationNotSupported;
    }

    const idx = try validateCatchableSignal(sig);

    const act = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    const rc = std.posix.system.sigaction(toPosixSig(sig), &act, null);
    if (std.posix.errno(rc) != .SUCCESS) {
        return error.InvalidSignal;
    }

    // Clear stale handler pointer so ignore() leaves no dangling callback
    handlers[idx].store(null, .release);
}

/// Block a signal (add to current thread's signal mask via pthread_sigmask)
pub fn block(sig: Signal) !void {
    if (builtin.os.tag == .windows) {
        return error.OperationNotSupported;
    }

    _ = try validateCatchableSignal(sig);

    var set = std.posix.sigemptyset();
    std.posix.sigaddset(&set, toPosixSig(sig));

    if (builtin.link_libc) {
        var old_set: std.c.sigset_t = undefined;
        const result = std.c.pthread_sigmask(@intCast(std.posix.SIG.BLOCK), &set, &old_set);
        if (result != 0) {
            return error.BlockFailed;
        }
    } else {
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &set, null);
    }
}

/// Unblock a signal (remove from current thread's signal mask via pthread_sigmask)
pub fn unblock(sig: Signal) !void {
    if (builtin.os.tag == .windows) {
        return error.OperationNotSupported;
    }

    _ = try validateCatchableSignal(sig);

    var set = std.posix.sigemptyset();
    std.posix.sigaddset(&set, toPosixSig(sig));

    if (builtin.link_libc) {
        var old_set: std.c.sigset_t = undefined;
        const result = std.c.pthread_sigmask(@intCast(std.posix.SIG.UNBLOCK), &set, &old_set);
        if (result != 0) {
            return error.UnblockFailed;
        }
    } else {
        std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &set, null);
    }
}

/// Set an alarm to deliver SIGALRM after specified seconds
pub fn alarm(seconds: u32) u32 {
    if (builtin.os.tag == .windows) {
        return 0;
    }

    const c = struct {
        extern "c" fn alarm(c_uint) c_uint;
    };

    return c.alarm(seconds);
}

/// Cancel pending alarm
pub fn cancelAlarm() void {
    _ = alarm(0);
}

/// Signal set for managing multiple signals
pub const SignalSet = struct {
    signals: std.AutoHashMap(i32, void),

    pub fn init(allocator: std.mem.Allocator) SignalSet {
        return .{
            .signals = std.AutoHashMap(i32, void).init(allocator),
        };
    }

    pub fn deinit(self: *SignalSet) void {
        self.signals.deinit();
    }

    pub fn add(self: *SignalSet, sig: Signal) !void {
        try self.signals.put(sig.toInt(), {});
    }

    pub fn remove(self: *SignalSet, sig: Signal) void {
        _ = self.signals.remove(sig.toInt());
    }

    pub fn contains(self: *SignalSet, sig: Signal) bool {
        return self.signals.contains(sig.toInt());
    }

    pub fn clear(self: *SignalSet) void {
        self.signals.clearRetainingCapacity();
    }

    /// Block all signals in this set
    pub fn blockAll(self: *SignalSet) !void {
        var iter = self.signals.keyIterator();
        while (iter.next()) |sig_num| {
            if (Signal.fromInt(sig_num.*)) |sig| {
                try block(sig);
            }
        }
    }

    /// Unblock all signals in this set
    pub fn unblockAll(self: *SignalSet) !void {
        var iter = self.signals.keyIterator();
        while (iter.next()) |sig_num| {
            if (Signal.fromInt(sig_num.*)) |sig| {
                try unblock(sig);
            }
        }
    }
};

test "signal enum" {
    const testing = std.testing;

    try testing.expectEqual(@as(i32, 2), Signal.SIGINT.toInt());
    try testing.expectEqual(@as(i32, 15), Signal.SIGTERM.toInt());

    try testing.expectEqualStrings("SIGINT", Signal.SIGINT.name());
    try testing.expectEqualStrings("SIGTERM", Signal.SIGTERM.name());

    const sig = Signal.fromInt(2);
    try testing.expect(sig != null);
    try testing.expectEqual(Signal.SIGINT, sig.?);
}

test "signal set" {
    const testing = std.testing;

    var set = SignalSet.init(testing.allocator);
    defer set.deinit();

    try set.add(.SIGINT);
    try set.add(.SIGTERM);

    try testing.expect(set.contains(.SIGINT));
    try testing.expect(set.contains(.SIGTERM));
    try testing.expect(!set.contains(.SIGHUP));

    set.remove(.SIGINT);
    try testing.expect(!set.contains(.SIGINT));
    try testing.expect(set.contains(.SIGTERM));
}

test "raise signal to self" {
    // This test is commented out because raising SIGTERM would kill the test process
    // Uncomment only for manual testing
    // try raise(.SIGTERM);
}
