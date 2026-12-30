//! Pure post-run compiler performance alarm detector (`HOME_PERF_WARN=1`),
//! inspired by Blood's `compiler/diag/perf_alarms.blood` (RFC 0003 Wave 2).
//!
//! Performs zero IO, zero clock reads, and never includes source text, symbol
//! names, or file paths in emitted alarm messages. Emits at most one high-signal
//! `perf warning:` line per compiler invocation.

const std = @import("std");

pub const STAGE_UNEXPLAINED_MIN_MS: u64 = 1_000;
pub const HOST_OBJ_BYPASS_MIN_COMPILED: u64 = 20;

pub const AlarmKind = enum {
    stage_unexplained,
    host_obj_bypass,
    empty_warm_store,
    high_recheck_ratio,
    scc_cold_restart,
    repeated_solve,
    emit_double_build,
    comptime_no_reuse,
    pool_width_low,

    pub fn code(self: AlarmKind) []const u8 {
        return @tagName(self);
    }

    pub fn summary(self: AlarmKind) []const u8 {
        return switch (self) {
            .stage_unexplained => "more than 1000ms and >25% of compiler wall time was unaccounted for by instrumented stages",
            .host_obj_bypass => "compiled >=20 objects while host object cache was active yet never consulted",
            .empty_warm_store => "expected warm incremental store had zero cache hits",
            .high_recheck_ratio => "small edit triggered rechecking >50% of the workspace graph",
            .scc_cold_restart => "strongly connected component solver restarted from cold state",
            .repeated_solve => "same unit ownership/prover query solved multiple times in one run",
            .emit_double_build => "same target artifact emitted twice in one invocation",
            .comptime_no_reuse => "comptime evaluation ran repeatedly with zero cache hits",
            .pool_width_low => "worker pool width dropped below expected parallelism on large build",
        };
    }
};

pub const PhaseTiming = struct {
    name: []const u8,
    wall_ms: u64,
    residual_ms: u64 = 0,
};

pub const CompilerCallRecord = struct {
    wall_ms: u64 = 0,
    unaccounted_ms: u64 = 0,
    phases: []const PhaseTiming = &.{},
    host_obj_cache_active: bool = false,
    host_obj_cache_lookups: u64 = 0,
    objects_compiled: u64 = 0,
    warm_store_expected: bool = false,
    store_hits: u64 = 0,
    total_units: u64 = 0,
    rechecked_units: u64 = 0,
    repeated_solves: u64 = 0,
    emitted_duplicates: u64 = 0,
    comptime_evals: u64 = 0,
    comptime_hits: u64 = 0,
};

pub fn envEnabled() bool {
    const raw = std.c.getenv("HOME_PERF_WARN") orelse return false;
    const val = std.mem.span(raw);
    return std.mem.eql(u8, val, "1") or
        std.mem.eql(u8, val, "true") or
        std.mem.eql(u8, val, "on") or
        std.mem.eql(u8, val, "yes");
}

/// Evaluate a completed compiler run and return the highest-priority performance alarm, if any.
pub fn detectAlarm(rec: CompilerCallRecord) ?AlarmKind {
    // 1. Unexplained wall time: strictly > 1000ms AND strictly > 25% (`4 * u > wall_ms` without overflow).
    if (rec.unaccounted_ms > STAGE_UNEXPLAINED_MIN_MS and rec.unaccounted_ms > rec.wall_ms / 4) {
        return .stage_unexplained;
    }
    for (rec.phases) |p| {
        if (p.residual_ms > STAGE_UNEXPLAINED_MIN_MS and p.residual_ms > p.wall_ms / 4) {
            return .stage_unexplained;
        }
    }

    // 2. Host object cache active yet bypassed for >= 20 compiled objects.
    if (rec.host_obj_cache_active and rec.host_obj_cache_lookups == 0 and rec.objects_compiled >= HOST_OBJ_BYPASS_MIN_COMPILED) {
        return .host_obj_bypass;
    }

    // 3. Expected warm store had zero hits across a non-trivial workspace.
    if (rec.warm_store_expected and rec.total_units >= 16 and rec.store_hits == 0) {
        return .empty_warm_store;
    }

    // 4. Duplicate solve or double emit in a single invocation.
    if (rec.repeated_solves > 0) return .repeated_solve;
    if (rec.emitted_duplicates > 0) return .emit_double_build;

    // 5. High recheck ratio on incremental build.
    if (rec.warm_store_expected and rec.total_units >= 32 and rec.rechecked_units * 2 > rec.total_units) {
        return .high_recheck_ratio;
    }

    // 6. Zero comptime cache reuse on heavy comptime workload.
    if (rec.comptime_evals >= 32 and rec.comptime_hits == 0) {
        return .comptime_no_reuse;
    }

    return null;
}

pub fn formatWarning(buf: []u8, kind: AlarmKind) ![]const u8 {
    return std.fmt.bufPrint(buf, "perf warning [{s}]: {s}\n", .{ kind.code(), kind.summary() });
}

test "perf_alarms: detects stage_unexplained, host_obj_bypass, and clean runs" {
    try std.testing.expect(detectAlarm(.{ .wall_ms = 500, .unaccounted_ms = 50 }) == null);

    try std.testing.expectEqual(
        @as(?AlarmKind, .stage_unexplained),
        detectAlarm(.{ .wall_ms = 3000, .unaccounted_ms = 1200 }),
    );
    try std.testing.expectEqual(
        @as(?AlarmKind, .host_obj_bypass),
        detectAlarm(.{ .host_obj_cache_active = true, .host_obj_cache_lookups = 0, .objects_compiled = 25 }),
    );

    var buf: [256]u8 = undefined;
    const msg = try formatWarning(&buf, .host_obj_bypass);
    try std.testing.expect(std.mem.startsWith(u8, msg, "perf warning [host_obj_bypass]:"));
}
