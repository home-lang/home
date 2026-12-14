//! Impact-Ranked `--explain` Deoptimization Reporter (`HM9103`–`HM9111`, Text + JSON/LSP) (#1091, D017).

const std = @import("std");
const sema_mod = @import("sema.zig");
const trim_mod = @import("trim.zig");

/// Format a human-readable impact-ranked `--explain` report sorted from worst penalty to least.
pub fn formatTextReport(
    allocator: std.mem.Allocator,
    sema: *const sema_mod.ProgramSema,
    trim_plan: ?trim_mod.TrimPlan,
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
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const head = try std.fmt.allocPrint(
        allocator,
        "{{\"shapes\":{d},\"directCalls\":{d},\"devirtualizedCalls\":{d},\"dynamicCalls\":{d},\"usesEval\":{},\"savedKb\":{d},\"deopts\":[",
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

    const txt = try formatTextReport(testing.allocator, &sema, tp);
    defer testing.allocator.free(txt);
    try testing.expect(std.mem.indexOf(u8, txt, "#1 [impact=220] HM9108") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "HM9107") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "HM9106") != null);

    const js = try formatJsonReport(testing.allocator, &sema, tp);
    defer testing.allocator.free(js);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, js, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("deopts").?.array.items.len >= 4);
}
