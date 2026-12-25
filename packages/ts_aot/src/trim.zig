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

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '$';
}

/// Comment- and string-aware identifier-boundary scanner so `// fetch()`, `"Intl."`, or
/// `prefetch()` never trigger false subsystem retention in `--trim`.
fn sourceMentionsIdent(src: []const u8, ident: []const u8, require_suffix: ?u8) bool {
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            i = @min(i + 2, src.len);
            continue;
        }
        if (src[i] == '"' or src[i] == '\'' or src[i] == '`') {
            const q = src[i];
            i += 1;
            while (i < src.len) : (i += 1) {
                if (src[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (src[i] == q) {
                    i += 1;
                    break;
                }
            }
            continue;
        }
        if (i + ident.len <= src.len and std.mem.eql(u8, src[i .. i + ident.len], ident)) {
            const left_ok = (i == 0 or (!isIdentChar(src[i - 1]) and src[i - 1] != '.'));
            const after = i + ident.len;
            const right_ok = if (require_suffix) |suf|
                (after < src.len and src[after] == suf)
            else
                (after == src.len or !isIdentChar(src[after]));
            if (left_ok and right_ok) return true;
        }
        i += 1;
    }
    return false;
}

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

    // Comment/string-aware global Web/Bun API detection (`fetch`, `Intl`, `WebAssembly`, `Temporal`, etc.).
    for (graph.modules.items) |mod| {
        if (sourceMentionsIdent(mod.source, "fetch", '(')) {
            mask.enable(.fetch);
            mask.enable(.http);
            mask.enable(.tls);
        }
        if (sourceMentionsIdent(mod.source, "WebSocket", null)) mask.enable(.websocket);
        if (sourceMentionsIdent(mod.source, "Intl", '.')) mask.enable(.intl);
        if (sourceMentionsIdent(mod.source, "Temporal", '.')) mask.enable(.temporal);
        if (sourceMentionsIdent(mod.source, "WebAssembly", null)) mask.enable(.wasm);
        if (sourceMentionsIdent(mod.source, "RegExp", null)) mask.enable(.regex);
        if (sourceMentionsIdent(mod.source, "setTimeout", '(') or sourceMentionsIdent(mod.source, "setInterval", '(')) {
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

    // Word-boundary + comment-aware scanner MUST NOT falsely retain fetch/intl for `prefetch()` or comments!
    var comment_graph = try mg.ModuleGraph.loadFromMemory(
        testing.allocator,
        "prefetch.ts",
        \\// fetch("https://example.com") Intl.DateTimeFormat
        \\function prefetch(x: number): number { return x + 1; }
        \\console.log(prefetch(41));
    );
    defer comment_graph.deinit();
    var comment_sema = try sema_mod.ProgramSema.analyze(testing.allocator, &comment_graph);
    defer comment_sema.deinit();
    const cplan = try computeTrimPlan(&comment_graph, &comment_sema, .auto, .disabled, &.{});
    try testing.expect(!cplan.mask.has(.fetch));
    try testing.expect(!cplan.mask.has(.intl));
}
