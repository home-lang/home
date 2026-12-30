//! Clotmon: pure, deterministic adaptive scheduler monitor with 0% idle CPU,
//! starvation wake hatch, jittered controller epochs, PSI memory-pressure keepalive,
//! and zero-alloc NDJSON stats emission (`home.tasks.stats.v1`), inspired by
//! Blood's `std/rt/clotmon.blood` (RFC 0003 Wave 2).

const std = @import("std");

pub const SLEEP_BASE_NS: u64 = 20_000; // 20 us while work is queued
pub const SLEEP_MAX_NS: u64 = 10_000_000; // 10 ms backoff ceiling
pub const STARVATION_NS: u64 = 1_000_000_000; // 1 s with queued work and no completion
pub const CONTROLLER_EPOCH_BASE_NS: u64 = 230_000_000; // 230 ms (avoids 100 ms CFS resonance)
pub const CONTROLLER_JITTER_NS: u64 = 23_000_000; // +-23 ms
pub const DEFAULT_KEEPALIVE_NS: u64 = 5_000_000_000; // 5 s spare worker keepalive
pub const PRESSURE_FULL_BP: u64 = 10_000; // 100.00% in basis points

pub const ClotmonObservation = struct {
    now_ns: u64,
    queued_work: u64,
    runnable_workers: u32,
    blocked_workers: u32,
    completed_total: u64,
    /// Memory pressure in basis points (`0..=10000`).
    mem_pressure_bp: u64 = 0,
    mem_pressure_high: bool = false,
};

pub const ClotmonTick = struct {
    /// `0` means disarm indefinitely (park on futex for 0% idle CPU).
    next_sleep_ns: u64,
    starvation_wake: bool,
    controller_due: bool,
    keepalive_ns: u64,
};

/// Scale the 5 s spare-worker keepalive smoothly down with memory pressure (basis points)
/// and to `0` immediately under `mem_pressure_high`.
pub fn keepaliveForPressureNs(base_keepalive_ns: u64, mem_pressure_bp: u64, mem_pressure_high: bool) u64 {
    if (mem_pressure_high or mem_pressure_bp >= PRESSURE_FULL_BP) return 0;
    const remain_bp = PRESSURE_FULL_BP - mem_pressure_bp;
    return @intCast((@as(u128, base_keepalive_ns) * remain_bp) / PRESSURE_FULL_BP);
}

pub const ClotmonState = struct {
    current_sleep_ns: u64 = SLEEP_BASE_NS,
    last_completed_total: u64 = 0,
    last_progress_ns: u64 = 0,
    last_starvation_wake_ns: u64 = 0,
    next_epoch_ns: u64 = CONTROLLER_EPOCH_BASE_NS,
    jitter_seed: u64 = 0x517cc1b727220a95,

    pub fn init(start_ns: u64) ClotmonState {
        return .{
            .last_progress_ns = start_ns,
            .next_epoch_ns = start_ns +| CONTROLLER_EPOCH_BASE_NS,
        };
    }

    fn nextJitteredEpoch(self: *ClotmonState) u64 {
        self.jitter_seed = self.jitter_seed *% 6364136223846793005 +% 1442695040888963407;
        const span = CONTROLLER_JITTER_NS * 2 + 1;
        const offset = self.jitter_seed % span;
        return (CONTROLLER_EPOCH_BASE_NS - CONTROLLER_JITTER_NS) + offset;
    }

    pub fn tick(self: *ClotmonState, obs: ClotmonObservation) ClotmonTick {
        const keepalive = keepaliveForPressureNs(DEFAULT_KEEPALIVE_NS, obs.mem_pressure_bp, obs.mem_pressure_high);

        // Progress check for starvation hatch.
        if (obs.completed_total != self.last_completed_total or obs.queued_work == 0) {
            self.last_completed_total = obs.completed_total;
            self.last_progress_ns = obs.now_ns;
        }

        var starvation_wake = false;
        if (obs.queued_work > 0 and obs.now_ns >= self.last_progress_ns +| STARVATION_NS) {
            if (self.last_starvation_wake_ns == 0 or obs.now_ns >= self.last_starvation_wake_ns +| STARVATION_NS) {
                starvation_wake = true;
                self.last_starvation_wake_ns = obs.now_ns;
            }
        }

        var controller_due = false;
        if (obs.now_ns >= self.next_epoch_ns) {
            controller_due = true;
            self.next_epoch_ns = obs.now_ns +| self.nextJitteredEpoch();
        }

        // Completely idle -> disarm (0% idle CPU).
        if (obs.queued_work == 0 and obs.runnable_workers == 0 and obs.blocked_workers == 0) {
            self.current_sleep_ns = SLEEP_BASE_NS;
            return .{
                .next_sleep_ns = 0,
                .starvation_wake = false,
                .controller_due = controller_due,
                .keepalive_ns = keepalive,
            };
        }

        if (obs.queued_work > 0) {
            self.current_sleep_ns = SLEEP_BASE_NS;
        } else {
            self.current_sleep_ns = @min(self.current_sleep_ns *| 2, SLEEP_MAX_NS);
        }

        return .{
            .next_sleep_ns = self.current_sleep_ns,
            .starvation_wake = starvation_wake,
            .controller_due = controller_due,
            .keepalive_ns = keepalive,
        };
    }

    /// Zero-allocation NDJSON stats line (`home.tasks.stats.v1`) into caller buffer.
    pub fn writeStatsJson(buf: []u8, obs: ClotmonObservation, tick_out: ClotmonTick) ![]const u8 {
        return std.fmt.bufPrint(
            buf,
            "{{\"schema\":\"home.tasks.stats.v1\",\"now_ns\":{d},\"queued\":{d},\"runnable\":{d},\"blocked\":{d},\"completed\":{d},\"next_sleep_ns\":{d},\"keepalive_ns\":{d},\"starvation_wake\":{}}}\n",
            .{
                obs.now_ns,
                obs.queued_work,
                obs.runnable_workers,
                obs.blocked_workers,
                obs.completed_total,
                tick_out.next_sleep_ns,
                tick_out.keepalive_ns,
                tick_out.starvation_wake,
            },
        );
    }
};

test "ClotmonState: disarms at 0% idle CPU, wakes on starvation, scales keepalive under PSI" {
    var st = ClotmonState.init(0);

    // Completely idle -> next_sleep_ns == 0 (disarm).
    const idle = st.tick(.{
        .now_ns = 1000,
        .queued_work = 0,
        .runnable_workers = 0,
        .blocked_workers = 0,
        .completed_total = 0,
    });
    try std.testing.expectEqual(@as(u64, 0), idle.next_sleep_ns);
    try std.testing.expectEqual(DEFAULT_KEEPALIVE_NS, idle.keepalive_ns);

    // Queued work with no progress for >= 1s triggers rate-limited starvation wake.
    const t1 = st.tick(.{
        .now_ns = 10_000,
        .queued_work = 4,
        .runnable_workers = 1,
        .blocked_workers = 0,
        .completed_total = 0,
        .mem_pressure_bp = 5_000,
    });
    try std.testing.expectEqual(SLEEP_BASE_NS, t1.next_sleep_ns);
    try std.testing.expect(!t1.starvation_wake);
    try std.testing.expectEqual(DEFAULT_KEEPALIVE_NS / 2, t1.keepalive_ns);

    const t2 = st.tick(.{
        .now_ns = 1_100_000_000,
        .queued_work = 4,
        .runnable_workers = 1,
        .blocked_workers = 0,
        .completed_total = 0,
        .mem_pressure_high = true,
    });
    try std.testing.expect(t2.starvation_wake);
    try std.testing.expect(t2.controller_due);
    try std.testing.expectEqual(@as(u64, 0), t2.keepalive_ns);

    var json_buf: [256]u8 = undefined;
    const line = try ClotmonState.writeStatsJson(&json_buf, .{
        .now_ns = 1_100_000_000,
        .queued_work = 4,
        .runnable_workers = 1,
        .blocked_workers = 0,
        .completed_total = 0,
    }, t2);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"home.tasks.stats.v1\"") != null);
}
