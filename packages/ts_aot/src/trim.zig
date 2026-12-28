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

fn isRegexPrecedingKeyword(tok: []const u8) bool {
    const kws = [_][]const u8{
        "return", "case", "throw", "yield", "await", "typeof", "void", "delete", "in", "of", "instanceof", "else", "do", "new",
    };
    for (kws) |kw| {
        if (std.mem.eql(u8, tok, kw)) return true;
    }
    return false;
}

/// Unified comment-, string-, regex-, and template-expression-aware lexical scanner used for
/// both identifier detection and regex-literal detection so keywords, regex literals, and
/// nested template `${...}` expressions are tokenized identically and accurately.
fn scanSource(src: []const u8, ident: ?[]const u8, require_suffix: ?u8, detect_regex: bool) bool {
    var i: usize = 0;
    var tpl_depth: usize = 0;
    var brace_stack: [32]usize = @splat(0);
    var prev_non_ws: u8 = 0;
    var prev_ident_can_precede_regex = false;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            i = @min(i + 2, src.len);
            continue;
        }
        // Detect / skip regex literals (`/pattern/flags`) after expression-start punctuation or
        // regex-preceding keywords (`return /don't/;`) so quotes inside regexes don't eat code.
        if (c == '/' and i + 1 < src.len and src[i + 1] != '/' and src[i + 1] != '*' and
            (prev_non_ws == 0 or prev_ident_can_precede_regex or std.mem.indexOfScalar(u8, "=(,[!&|?:;{}~+-*%^<>", prev_non_ws) != null))
        {
            if (detect_regex) return true;
            i += 1;
            var in_cc = false;
            while (i < src.len and src[i] != '\n') : (i += 1) {
                if (src[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (src[i] == '[') in_cc = true else if (src[i] == ']') in_cc = false else if (src[i] == '/' and !in_cc) {
                    i += 1;
                    while (i < src.len and isIdentChar(src[i])) : (i += 1) {}
                    break;
                }
            }
            prev_non_ws = ')';
            prev_ident_can_precede_regex = false;
            continue;
        }
        if (c == '"' or c == '\'') {
            i += 1;
            while (i < src.len) : (i += 1) {
                if (src[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (src[i] == c) {
                    i += 1;
                    break;
                }
            }
            prev_non_ws = '"';
            prev_ident_can_precede_regex = false;
            continue;
        }
        if (c == '`') {
            // Skip template literal text chunks, but descend into `${ ... }` interpolation expressions!
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\') {
                    i = @min(i + 2, src.len);
                    continue;
                }
                if (src[i] == '$' and i + 1 < src.len and src[i + 1] == '{') {
                    if (tpl_depth < brace_stack.len) {
                        brace_stack[tpl_depth] = 1;
                        tpl_depth += 1;
                    }
                    i += 2;
                    prev_non_ws = '{';
                    prev_ident_can_precede_regex = false;
                    break;
                }
                if (src[i] == '`') {
                    i += 1;
                    prev_non_ws = '`';
                    prev_ident_can_precede_regex = false;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if (tpl_depth > 0) {
            if (c == '{') {
                brace_stack[tpl_depth - 1] += 1;
                prev_non_ws = '{';
                prev_ident_can_precede_regex = false;
                i += 1;
                continue;
            }
            if (c == '}') {
                brace_stack[tpl_depth - 1] -= 1;
                if (brace_stack[tpl_depth - 1] == 0) {
                    tpl_depth -= 1;
                    // Resume scanning template literal text until next `${` or closing `` ` ``!
                    i += 1;
                    while (i < src.len) {
                        if (src[i] == '\\') {
                            i = @min(i + 2, src.len);
                            continue;
                        }
                        if (src[i] == '$' and i + 1 < src.len and src[i + 1] == '{') {
                            if (tpl_depth < brace_stack.len) {
                                brace_stack[tpl_depth] = 1;
                                tpl_depth += 1;
                            }
                            i += 2;
                            prev_non_ws = '{';
                            prev_ident_can_precede_regex = false;
                            break;
                        }
                        if (src[i] == '`') {
                            i += 1;
                            prev_non_ws = '`';
                            prev_ident_can_precede_regex = false;
                            break;
                        }
                        i += 1;
                    }
                    continue;
                }
            }
        }
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$') {
            const start = i;
            i += 1;
            while (i < src.len and isIdentChar(src[i])) : (i += 1) {}
            const tok = src[start..i];
            if (ident) |wanted| {
                if (std.mem.eql(u8, tok, wanted)) {
                    const left_is_global_dot = (start >= 11 and std.mem.eql(u8, src[start - 11 .. start], "globalThis.") and
                        (start == 11 or !isIdentChar(src[start - 12])));
                    const left_ok = (start == 0 or (src[start - 1] != '.' or left_is_global_dot));
                    var right_ok = true;
                    if (require_suffix) |suf| {
                        var k = i;
                        while (k < src.len and (src[k] == ' ' or src[k] == '\t')) : (k += 1) {}
                        right_ok = (k < src.len and src[k] == suf);
                    }
                    if (left_ok and right_ok) return true;
                }
            }
            prev_ident_can_precede_regex = isRegexPrecedingKeyword(tok);
            prev_non_ws = src[i - 1];
            continue;
        }
        if (c != ' ' and c != '\t' and c != '\r' and c != '\n') {
            prev_non_ws = c;
            prev_ident_can_precede_regex = false;
        }
        i += 1;
    }
    return false;
}

/// Comment-, string-, regex-, and template-expression-aware identifier scanner so
/// `// fetch()`, `"Intl."`, or `prefetch()` never trigger false retention while
/// `${fetch(url)}`, `globalThis.fetch`, `fetch (url)`, and `/regex/` ARE detected!
fn sourceMentionsIdent(src: []const u8, ident: []const u8, require_suffix: ?u8) bool {
    return scanSource(src, ident, require_suffix, false);
}

fn sourceHasRegexLiteral(src: []const u8) bool {
    return scanSource(src, null, null, true);
}

/// Compute the whole-program `TrimPlan` from analyzed graph, sema, and CLI policy.
pub fn computeTrimPlan(
    graph: *const mg.ModuleGraph,
    sema: *const sema_mod.ProgramSema,
    policy: TrimPolicy,
    eval_policy: EvalPolicy,
    keep_features: []const []const u8,
) TrimError!TrimPlan {
    const eval_reachable = sema.uses_eval or sema.uses_new_function or graph.builtins_used.has(.eval_vm);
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
        if (sourceMentionsIdent(mod.source, "RegExp", null) or sourceHasRegexLiteral(mod.source)) mask.enable(.regex);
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

    // Template literal interpolation `${fetch(url)}`, regex literal `/don't/`, and `globalThis.fetch` MUST be retained!
    var tpl_graph = try mg.ModuleGraph.loadFromMemory(
        testing.allocator,
        "tpl.ts",
        \\const r = /don't/;
        \\const s = `${fetch("https://example.com")}`;
        \\console.log(r, s);
    );
    defer tpl_graph.deinit();
    var tpl_sema = try sema_mod.ProgramSema.analyze(testing.allocator, &tpl_graph);
    defer tpl_sema.deinit();
    const tplan = try computeTrimPlan(&tpl_graph, &tpl_sema, .auto, .disabled, &.{});
    try testing.expect(tplan.mask.has(.fetch));
    try testing.expect(tplan.mask.has(.regex));
}
