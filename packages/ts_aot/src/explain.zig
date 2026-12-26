//! Impact-Ranked `--explain` Deoptimization Reporter (`HM9103`–`HM9111`, Text + JSON/LSP) (#1091, D017).

const std = @import("std");
const aot_rt = @import("aot_rt");
const Feature = aot_rt.feature_mask.Feature;
const sema_mod = @import("sema.zig");
const trim_mod = @import("trim.zig");
const opt_mod = @import("opt.zig");

/// Format a human-readable impact-ranked `--explain` report sorted from worst penalty to least.
pub fn formatTextReport(
    allocator: std.mem.Allocator,
    sema: *const sema_mod.ProgramSema,
    trim_plan: ?trim_mod.TrimPlan,
) ![]u8 {
    return formatTextReportWithStats(allocator, sema, trim_plan, null);
}

/// Format a human-readable `--explain` report including optional SSA optimizer statistics.
pub fn formatTextReportWithStats(
    allocator: std.mem.Allocator,
    sema: *const sema_mod.ProgramSema,
    trim_plan: ?trim_mod.TrimPlan,
    opt_stats: ?opt_mod.OptStats,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const summary = try std.fmt.allocPrint(
        allocator,
        "Home AOT --explain summary: {d} shapes inferred, {d} direct calls, {d} devirtualized, {d} dynamic, {d} deopt site(s)\n",
        .{
            sema.shapes.items.len,
            sema.direct_calls,
            sema.devirtualized_calls,
            sema.dynamic_calls,
            sema.deopt_sites.items.len,
        },
    );
    defer allocator.free(summary);
    try out.appendSlice(allocator, summary);

    if (opt_stats) |st| {
        const oline = try std.fmt.allocPrint(
            allocator,
            "Home AOT optimizer: {d} inlined, {d} folded, {d} CSE, {d} LICM, {d} BCE, {d} SROA elims, {d} vectorized, {d} tail loops, {d} dead insts, {d} dead fns\n",
            .{
                st.inlined_calls,
                st.constants_folded,
                st.cse_eliminated,
                st.licm_hoisted,
                st.bounds_checks_eliminated,
                st.allocs_eliminated,
                st.loops_vectorized,
                st.tail_loops_created,
                st.dead_insts_removed,
                st.dead_funcs_stripped,
            },
        );
        defer allocator.free(oline);
        try out.appendSlice(allocator, oline);
    }

    if (trim_plan) |tp| {
        const tline = try tp.formatReport(allocator);
        defer allocator.free(tline);
        try out.appendSlice(allocator, tline);
    }

    for (sema.deopt_sites.items, 0..) |site, idx| {
        const line = try std.fmt.allocPrint(
            allocator,
            "  #{d} [impact={d}] HM{d} ({s} in {s}, loop_depth={d}): {s}\n       fix: {s}\n",
            .{
                idx + 1,
                site.impact_score,
                @intFromEnum(site.code),
                site.function_name,
                site.module_path,
                site.loop_depth,
                site.message,
                site.fix_hint,
            },
        );
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    }

    return out.toOwnedSlice(allocator);
}

/// Format a structured JSON `--explain=json` report consumable by `ts_lsp` and CI dashboards.
pub fn formatJsonReport(
    allocator: std.mem.Allocator,
    sema: *const sema_mod.ProgramSema,
    trim_plan: ?trim_mod.TrimPlan,
) ![]u8 {
    return formatJsonReportWithStats(allocator, sema, trim_plan, null);
}

/// Format a structured JSON `--explain=json` report with full `trimPlan` and optional `optStats`.
pub fn formatJsonReportWithStats(
    allocator: std.mem.Allocator,
    sema: *const sema_mod.ProgramSema,
    trim_plan: ?trim_mod.TrimPlan,
    opt_stats: ?opt_mod.OptStats,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const head = try std.fmt.allocPrint(
        allocator,
        "{{\"shapes\":{d},\"directCalls\":{d},\"devirtualizedCalls\":{d},\"dynamicCalls\":{d},\"usesEval\":{},\"savedKb\":{d}",
        .{
            sema.shapes.items.len,
            sema.direct_calls,
            sema.devirtualized_calls,
            sema.dynamic_calls,
            sema.uses_eval or sema.uses_new_function,
            if (trim_plan) |tp| tp.saved_kb else @as(u32, 0),
        },
    );
    defer allocator.free(head);
    try out.appendSlice(allocator, head);

    if (trim_plan) |tp| {
        const tp_hdr = try std.fmt.allocPrint(
            allocator,
            ",\"trimPlan\":{{\"needsEvalVm\":{},\"savedKb\":{d},\"keptCount\":{d},\"strippedCount\":{d},\"kept\":[",
            .{ tp.needs_eval_vm, tp.saved_kb, tp.kept_count, tp.stripped_count },
        );
        defer allocator.free(tp_hdr);
        try out.appendSlice(allocator, tp_hdr);
        var first = true;
        inline for (0..32) |idx| {
            const f: Feature = @enumFromInt(idx);
            if (tp.mask.has(f)) {
                if (!first) try out.append(allocator, ',');
                first = false;
                const s = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(f.name(), .{})});
                defer allocator.free(s);
                try out.appendSlice(allocator, s);
            }
        }
        try out.appendSlice(allocator, "],\"stripped\":[");
        first = true;
        inline for (0..32) |idx| {
            const f: Feature = @enumFromInt(idx);
            if (!tp.mask.has(f)) {
                if (!first) try out.append(allocator, ',');
                first = false;
                const s = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(f.name(), .{})});
                defer allocator.free(s);
                try out.appendSlice(allocator, s);
            }
        }
        try out.appendSlice(allocator, "]}");
    }

    if (opt_stats) |st| {
        const st_json = try std.fmt.allocPrint(
            allocator,
            ",\"optStats\":{{\"inlinedCalls\":{d},\"closuresDevirtualized\":{d},\"localsPromoted\":{d},\"localLoadsForwarded\":{d},\"boxesEliminated\":{d},\"constantsFolded\":{d},\"algebraicSimplified\":{d},\"vrpSimplified\":{d},\"branchesFolded\":{d},\"blocksPruned\":{d},\"allocsStackPromoted\":{d},\"loadsForwarded\":{d},\"allocsEliminated\":{d},\"cseEliminated\":{d},\"licmHoisted\":{d},\"loopsUnswitched\":{d},\"loopsUnrolled\":{d},\"boundsChecksEliminated\":{d},\"loopsVectorized\":{d},\"tailLoopsCreated\":{d},\"guardsEliminated\":{d},\"deadInstsRemoved\":{d},\"deadFuncsStripped\":{d},\"stringsGcFreed\":{d}}}",
            .{
                st.inlined_calls,
                st.closures_devirtualized,
                st.locals_promoted,
                st.local_loads_forwarded,
                st.boxes_eliminated,
                st.constants_folded,
                st.algebraic_simplified,
                st.vrp_simplified,
                st.branches_folded,
                st.blocks_pruned,
                st.allocs_stack_promoted,
                st.loads_forwarded,
                st.allocs_eliminated,
                st.cse_eliminated,
                st.licm_hoisted,
                st.loops_unswitched,
                st.loops_unrolled,
                st.bounds_checks_eliminated,
                st.loops_vectorized,
                st.tail_loops_created,
                st.guards_eliminated,
                st.dead_insts_removed,
                st.dead_funcs_stripped,
                st.strings_gc_freed,
            },
        );
        defer allocator.free(st_json);
        try out.appendSlice(allocator, st_json);
    }

    try out.appendSlice(allocator, ",\"deopts\":[");

    for (sema.deopt_sites.items, 0..) |site, i| {
        if (i > 0) try out.append(allocator, ',');
        const entry = try std.fmt.allocPrint(
            allocator,
            "{{\"code\":\"HM{d}\",\"impact\":{d},\"module\":{f},\"function\":{f},\"loopDepth\":{d},\"message\":{f},\"fix\":{f}}}",
            .{
                @intFromEnum(site.code),
                site.impact_score,
                std.json.fmt(site.module_path, .{}),
                std.json.fmt(site.function_name, .{}),
                site.loop_depth,
                std.json.fmt(site.message, .{}),
                std.json.fmt(site.fix_hint, .{}),
            },
        );
        defer allocator.free(entry);
        try out.appendSlice(allocator, entry);
    }

    try out.appendSlice(allocator, "]}\n");
    return out.toOwnedSlice(allocator);
}

test "explain formats impact-ranked text and valid JSON reports for HM9103-HM9111 (#1091)" {
    const testing = std.testing;
    const mg = @import("module_graph.zig");
    const src =
        \\function parsePayload(raw: any) {
        \\  const obj = JSON.parse(raw);
        \\  delete obj.secret;
        \\  return eval("obj");
        \\}
    ;
    var graph = try mg.ModuleGraph.loadFromMemory(testing.allocator, "api.ts", src);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(testing.allocator, &graph);
    defer sema.deinit();
    const tp = try trim_mod.computeTrimPlan(&graph, &sema, .auto, .auto, &.{});
    const sample_opt = opt_mod.OptStats{ .inlined_calls = 3, .constants_folded = 7, .bounds_checks_eliminated = 2 };

    const txt = try formatTextReportWithStats(testing.allocator, &sema, tp, sample_opt);
    defer testing.allocator.free(txt);
    try testing.expect(std.mem.indexOf(u8, txt, "#1 [impact=220] HM9108") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "HM9107") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "HM9106") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "Home AOT optimizer: 3 inlined, 7 folded") != null);

    const js = try formatJsonReportWithStats(testing.allocator, &sema, tp, sample_opt);
    defer testing.allocator.free(js);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, js, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("deopts").?.array.items.len >= 4);
    try testing.expect(parsed.value.object.get("trimPlan") != null);
    try testing.expectEqual(@as(i64, 3), parsed.value.object.get("optStats").?.object.get("inlinedCalls").?.integer);
}
