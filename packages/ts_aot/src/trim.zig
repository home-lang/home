//! Whole-Program `--trim` Dead-API Elimination & `--trim-report` Generator (#1090, D017).
//!
//! Computes the minimal `RuntimeFeatureMask` from `ModuleGraph` + `ProgramSema` + CLI `--keep`
//! overrides, enforcing `--no-eval` fail-closed and reporting exact stripped subsystems and KB saved.

const std = @import("std");
const aot_rt = @import("aot_rt");
const Feature = aot_rt.feature_mask.Feature;
const RuntimeFeatureMask = aot_rt.RuntimeFeatureMask;
const mg = @import("module_graph.zig");
const sema_mod = @import("sema.zig");

pub const TrimPolicy = enum { auto, aggressive, off };
pub const EvalPolicy = enum { auto, allow, disabled };

pub const TrimError = error{
    EvalForbiddenByNoEval,
    UnknownKeepFeature,
} || std.mem.Allocator.Error;

pub const TrimPlan = struct {
    mask: RuntimeFeatureMask,
    needs_eval_vm: bool,
    saved_kb: u32,
    kept_count: u32,
    stripped_count: u32,

    /// Render `--trim-report` showing kept vs stripped runtime subsystems and estimated savings.
    pub fn formatReport(self: TrimPlan, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);

        const hdr = try std.fmt.allocPrint(
            allocator,
            "Home AOT --trim report: kept {d} subsystems, stripped {d} subsystems (~{d} KB saved, eval_vm={s})\n",
            .{ self.kept_count, self.stripped_count, self.saved_kb, if (self.needs_eval_vm) "retained" else "stripped" },
        );
        defer allocator.free(hdr);
        try out.appendSlice(allocator, hdr);

        try out.appendSlice(allocator, "  Kept:     ");
        var first = true;
        inline for (0..32) |idx| {
            const f: Feature = @enumFromInt(idx);
            if (self.mask.has(f)) {
                if (!first) try out.appendSlice(allocator, ", ");
                first = false;
                try out.appendSlice(allocator, f.name());
            }
        }
        try out.appendSlice(allocator, "\n  Stripped: ");
        first = true;
        inline for (0..32) |idx| {
            const f: Feature = @enumFromInt(idx);
            if (!self.mask.has(f)) {
                if (!first) try out.appendSlice(allocator, ", ");
                first = false;
                try out.appendSlice(allocator, f.name());
            }
        }
        try out.append(allocator, '\n');
        return out.toOwnedSlice(allocator);
    }
};

/// Compute the whole-program `TrimPlan` from analyzed graph, sema, and CLI policy.
pub fn computeTrimPlan(
    graph: *const mg.ModuleGraph,
    sema: *const sema_mod.ProgramSema,
    policy: TrimPolicy,
    eval_policy: EvalPolicy,
    keep_features: []const []const u8,
) TrimError!TrimPlan {
    const eval_reachable = sema.uses_eval or sema.uses_new_function;
    if (eval_policy == .disabled and eval_reachable) {
        return error.EvalForbiddenByNoEval;
    }

    var mask: RuntimeFeatureMask = switch (policy) {
        .off => .{ .bits = RuntimeFeatureMask.all_noeval_bits },
        .auto, .aggressive => graph.builtins_used,
    };

    // Scan module sources for global Web/Bun APIs (`fetch`, `Intl`, `WebAssembly`, `Temporal`, `Bun.serve`, etc.).
    for (graph.modules.items) |mod| {
        if (std.mem.indexOf(u8, mod.source, "fetch(") != null) {
            mask.enable(.fetch);
            mask.enable(.http);
            mask.enable(.tls);
        }
        if (std.mem.indexOf(u8, mod.source, "WebSocket") != null) mask.enable(.websocket);
        if (std.mem.indexOf(u8, mod.source, "Intl.") != null) mask.enable(.intl);
        if (std.mem.indexOf(u8, mod.source, "Temporal.") != null) mask.enable(.temporal);
        if (std.mem.indexOf(u8, mod.source, "WebAssembly") != null) mask.enable(.wasm);
        if (std.mem.indexOf(u8, mod.source, "RegExp") != null) mask.enable(.regex);
        if (std.mem.indexOf(u8, mod.source, "setTimeout") != null or std.mem.indexOf(u8, mod.source, "setInterval") != null) {
            mask.enable(.timers);
        }
    }

    // Dynamic `require(expr)` under `auto` preserves common Node APIs conservatively; `aggressive` strips unless `--keep`.
    if (policy == .auto and graph.has_dynamic_require) {
        mask.enable(.fs);
        mask.enable(.path);
        mask.enable(.buffer);
        mask.enable(.events);
        mask.enable(.streams);
    }

    // Apply explicit `--keep=<feature>` overrides.
    for (keep_features) |kf| {
        const feat = Feature.parse(kf) orelse return error.UnknownKeepFeature;
        mask.enable(feat);
    }

    const needs_eval_vm = (eval_policy == .allow) or (eval_policy == .auto and eval_reachable);
    if (needs_eval_vm) {
        mask.enable(.eval_vm);
    } else {
        mask.disable(.eval_vm);
    }

    var kept: u32 = 0;
    var stripped: u32 = 0;
    inline for (0..32) |idx| {
        const f: Feature = @enumFromInt(idx);
        if (mask.has(f)) kept += 1 else stripped += 1;
    }

    return .{
        .mask = mask,
        .needs_eval_vm = needs_eval_vm,
        .saved_kb = mask.estimatedSavedKb(),
        .kept_count = kept,
        .stripped_count = stripped,
    };
}

test "computeTrimPlan strips unused subsystems, enforces --no-eval, honors --keep, and renders --trim-report (#1090)" {
    const testing = std.testing;
    const src =
        \\import { readFileSync } from "node:fs";
        \\console.log(readFileSync("a.txt"));
    ;
    var graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "cli.ts", src);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(testing.allocator, &graph);
    defer sema.deinit();

    const plan = try computeTrimPlan(&graph, &sema, .auto, .disabled, &.{"sqlite"});
    try testing.expect(plan.mask.has(.fs));
    try testing.expect(plan.mask.has(.sqlite));
    try testing.expect(!plan.mask.has(.intl));
    try testing.expect(!plan.mask.has(.wasm));
    try testing.expect(!plan.needs_eval_vm);
    try testing.expect(plan.saved_kb > 7000);

    const report = try plan.formatReport(testing.allocator);
    defer testing.allocator.free(report);
    try testing.expect(std.mem.indexOf(u8, report, "eval_vm=stripped") != null);
    try testing.expect(std.mem.indexOf(u8, report, "sqlite") != null);

    // --no-eval MUST fail closed when eval() is reachable!
    var bad_graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "eval.ts", "function f() { return eval('1+1'); }");
    defer bad_graph.deinit();
    var bad_sema = try sema_mod.ProgramSema.analyze(testing.allocator, &bad_graph);
    defer bad_sema.deinit();
    try testing.expectError(error.EvalForbiddenByNoEval, computeTrimPlan(&bad_graph, &bad_sema, .auto, .disabled, &.{}));
}
