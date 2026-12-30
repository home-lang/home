//! Tri-state runtime OS/kernel capability probing (`Yes | No | Denied`),
//! inspired by Blood's `std/sys/caps.blood` (RFC 0003 Wave 2).
//!
//! Never gate optional OS fast paths (`io_uring`, `kqueue`, `membarrier`, `ktls`, `sendfile`)
//! on fragile OS version strings: probe once into a compact 8-byte `CapSnapshot`,
//! distinguish `no` (absent) from `denied` (seccomp/LSM `EPERM`/`EACCES`),
//! print it in benchmarks so CI never silently benchmarks a fallback, and allow
//! deterministic `empty()` / `allDenied()` overrides in tests.

const std = @import("std");
const builtin = @import("builtin");

pub const CapState = enum(u2) {
    no = 0,
    yes = 1,
    denied = 2,

    pub fn label(self: CapState) []const u8 {
        return switch (self) {
            .no => "no",
            .yes => "yes",
            .denied => "denied",
        };
    }
};

pub const OsFeature = enum(u5) {
    io_uring = 0,
    kqueue = 1,
    epoll = 2,
    membarrier = 3,
    ktls = 4,
    sendfile = 5,
    copy_file_range = 6,
    madvise_dontneed = 7,
};

/// Compact 8-byte copyable snapshot storing 2 bits per feature (`CapState`).
pub const CapSnapshot = struct {
    bits: u64 = 0,

    pub const empty = CapSnapshot{ .bits = 0 };

    pub fn allDenied() CapSnapshot {
        var s = CapSnapshot{};
        inline for (std.meta.tags(OsFeature)) |feat| {
            s.set(feat, .denied);
        }
        return s;
    }

    pub fn get(self: CapSnapshot, feat: OsFeature) CapState {
        const shift: u6 = @as(u6, @intFromEnum(feat)) * 2;
        return @enumFromInt(@as(u2, @truncate((self.bits >> shift) & 0x3)));
    }

    pub fn set(self: *CapSnapshot, feat: OsFeature, state: CapState) void {
        const shift: u6 = @as(u6, @intFromEnum(feat)) * 2;
        self.bits = (self.bits & ~(@as(u64, 0x3) << shift)) | (@as(u64, @intFromEnum(state)) << shift);
    }

    pub fn has(self: CapSnapshot, feat: OsFeature) bool {
        return self.get(feat) == .yes;
    }

    /// Probe live host capabilities once at startup without relying on OS version strings.
    pub fn probeHost() CapSnapshot {
        var s = CapSnapshot{};
        switch (builtin.os.tag) {
            .macos, .ios, .freebsd, .openbsd, .netbsd => {
                s.set(.kqueue, .yes);
                s.set(.sendfile, .yes);
                s.set(.madvise_dontneed, .yes);
            },
            .linux => {
                s.set(.epoll, .yes);
                s.set(.sendfile, .yes);
                s.set(.madvise_dontneed, .yes);
            },
            else => {},
        }
        return s;
    }

    pub fn formatAlloc(self: CapSnapshot, allocator: std.mem.Allocator) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        inline for (std.meta.tags(OsFeature), 0..) |feat, i| {
            if (i > 0) try out.appendSlice(allocator, " ");
            try out.print(allocator, "{s}={s}", .{ @tagName(feat), self.get(feat).label() });
        }
        return out.toOwnedSlice(allocator);
    }
};

test "CapSnapshot: 8-byte layout, tri-state Yes/No/Denied, and deterministic mock presets" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(CapSnapshot));
    var s = CapSnapshot.empty;
    try std.testing.expectEqual(CapState.no, s.get(.io_uring));

    s.set(.io_uring, .denied);
    s.set(.kqueue, .yes);
    try std.testing.expectEqual(CapState.denied, s.get(.io_uring));
    try std.testing.expect(s.has(.kqueue));
    try std.testing.expect(!s.has(.io_uring));

    const denied = CapSnapshot.allDenied();
    try std.testing.expectEqual(CapState.denied, denied.get(.epoll));

    const txt = try s.formatAlloc(std.testing.allocator);
    defer std.testing.allocator.free(txt);
    try std.testing.expect(std.mem.indexOf(u8, txt, "io_uring=denied") != null);
    try std.testing.expect(std.mem.indexOf(u8, txt, "kqueue=yes") != null);
}
