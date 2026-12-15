const std = @import("std");

pub var enabled: bool = false;

fn nowNsSlow() u64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const ts = std.Io.Clock.awake.now(io);
    return @intCast(@max(0, ts.nanoseconds));
}

pub inline fn nowNs() u64 {
    if (!enabled) return 0;
    return nowNsSlow();
}

pub const Counter = std.atomic.Value(u64);

pub inline fn add(c: *Counter, delta: u64) void {
    if (!enabled) return;
    _ = c.fetchAdd(delta, .monotonic);
}

fn addElapsedSlow(c: *Counter, t0: u64) void {
    const t1 = nowNsSlow();
    if (t1 > t0) _ = c.fetchAdd(t1 - t0, .monotonic);
}

pub inline fn addElapsed(c: *Counter, t0: u64) void {
    if (!enabled) return;
    addElapsedSlow(c, t0);
}

// Top-level CLI phases (wall clock)
pub var cli_total_ns: Counter = Counter.init(0);
pub var cli_setup_ns: Counter = Counter.init(0);
pub var cli_read_roots_ns: Counter = Counter.init(0);
pub var cli_closure_ns: Counter = Counter.init(0);
pub var cli_compile_ns: Counter = Counter.init(0);
pub var cli_post_ns: Counter = Counter.init(0);

// Program.compileAllParallel wall clock phases
pub var prog_bind_ns: Counter = Counter.init(0);
pub var prog_resolve_ns: Counter = Counter.init(0);
pub var prog_globals_ns: Counter = Counter.init(0);
pub var prog_collectors_ns: Counter = Counter.init(0);
pub var prog_decls_ns: Counter = Counter.init(0);
pub var prog_commonjs_ns: Counter = Counter.init(0);
pub var prog_providers_ns: Counter = Counter.init(0);
pub var prog_parallel_ns: Counter = Counter.init(0);
pub var prog_post_ns: Counter = Counter.init(0);

// Cumulative thread-time in Program & Driver
pub var prog_import_globals_ns: Counter = Counter.init(0);
pub var prog_owners_lock_ns: Counter = Counter.init(0);
pub var drv_markers_ns: Counter = Counter.init(0);
pub var drv_lex_ns: Counter = Counter.init(0);
pub var drv_parse_ns: Counter = Counter.init(0);
pub var drv_bind_ns: Counter = Counter.init(0);
pub var drv_chk_init_ns: Counter = Counter.init(0);
pub var drv_chk_run_ns: Counter = Counter.init(0);
pub var drv_chk_deinit_ns: Counter = Counter.init(0);

// Cumulative thread-time inside Checker.checkSourceFile
pub var chk_pre_passes_ns: Counter = Counter.init(0);
pub var chk_prereg_ns: Counter = Counter.init(0);
pub var chk_stmts_ns: Counter = Counter.init(0);
pub var chk_post_passes_ns: Counter = Counter.init(0);
pub var chk_publish_ns: Counter = Counter.init(0);

// Fine-grained checker counters & timers
pub var chk_type_alias_ns: Counter = Counter.init(0);
pub var chk_iface_decl_ns: Counter = Counter.init(0);
pub var chk_class_decl_ns: Counter = Counter.init(0);
pub var chk_fn_decl_ns: Counter = Counter.init(0);
pub var chk_var_decl_ns: Counter = Counter.init(0);
pub var chk_eval_cond_cnt: Counter = Counter.init(0);
pub var chk_eval_mapped_cnt: Counter = Counter.init(0);
pub var chk_alias_memo_hit: Counter = Counter.init(0);
pub var chk_alias_memo_miss: Counter = Counter.init(0);
pub var chk_alias_memo_skip: Counter = Counter.init(0);
pub var chk_cond_both_branches: Counter = Counter.init(0);

// Wave 2 drilldown timers
pub var chk_pre_directives_ns: Counter = Counter.init(0);
pub var chk_pre_decl_space_ns: Counter = Counter.init(0);
pub var chk_pre_jsdoc_ns: Counter = Counter.init(0);
pub var chk_pre_other_ns: Counter = Counter.init(0);
pub var chk_resolve_generic_ns: Counter = Counter.init(0);
pub var chk_resolve_generic_cnt: Counter = Counter.init(0);
pub var chk_inst_iface_ns: Counter = Counter.init(0);
pub var chk_inst_iface_cnt: Counter = Counter.init(0);
pub var chk_subst_ns: Counter = Counter.init(0);
pub var chk_subst_cnt: Counter = Counter.init(0);
pub var chk_reg_display_ns: Counter = Counter.init(0);
pub var chk_reg_display_cnt: Counter = Counter.init(0);

// Wave 3 sub-timers
pub var chk_var_ann_ns: Counter = Counter.init(0);
pub var chk_var_init_ns: Counter = Counter.init(0);
pub var chk_var_assign_ns: Counter = Counter.init(0);
pub var chk_switch_ns: Counter = Counter.init(0);
pub var chk_ident_ns: Counter = Counter.init(0);
pub var chk_ident_cnt: Counter = Counter.init(0);
pub var chk_class_p1_ns: Counter = Counter.init(0);
pub var chk_class_p2_ns: Counter = Counter.init(0);
pub var chk_call_expr_ns: Counter = Counter.init(0);
pub var chk_call_args_ns: Counter = Counter.init(0);
pub var chk_call_infer_ns: Counter = Counter.init(0);
pub var chk_call_subst_ns: Counter = Counter.init(0);
pub var chk_call_chk_ns: Counter = Counter.init(0);
pub var chk_cp1_fin_ns: Counter = Counter.init(0);

// Post-pass hotspots inside checkSourceFile
pub var chk_post_unreachable_ns: Counter = Counter.init(0);
pub var chk_post_uba_ns: Counter = Counter.init(0);
pub var chk_post_scoped_ns: Counter = Counter.init(0);
pub var chk_post_expando_ns: Counter = Counter.init(0);
pub var chk_post_unused_ns: Counter = Counter.init(0);
pub var chk_post_reconcile_ns: Counter = Counter.init(0);
pub var chk_post_other_ns: Counter = Counter.init(0);

fn ms(c: *const Counter) f64 {
    return @as(f64, @floatFromInt(c.load(.monotonic))) / 1_000_000.0;
}

pub fn dump() void {
    if (!enabled) return;
    std.debug.print(
        \\=== HOME_TSC_PROFILE ===
        \\CLI wall (ms): total={d:.2} setup={d:.2} roots={d:.2} closure={d:.2} compile={d:.2} post={d:.2}
        \\PROG wall (ms): bind={d:.2} resolve={d:.2} globals={d:.2} collectors={d:.2} decls={d:.2} cjs={d:.2} providers={d:.2} parallel={d:.2} post={d:.2}
        \\PROG cpu (ms): import_globals={d:.2} owners_lock={d:.2}
        \\
    , .{
        ms(&cli_total_ns),       ms(&cli_setup_ns),       ms(&cli_read_roots_ns), ms(&cli_closure_ns),
        ms(&cli_compile_ns),     ms(&cli_post_ns),        ms(&prog_bind_ns),      ms(&prog_resolve_ns),
        ms(&prog_globals_ns),    ms(&prog_collectors_ns), ms(&prog_decls_ns),     ms(&prog_commonjs_ns),
        ms(&prog_providers_ns),  ms(&prog_parallel_ns),   ms(&prog_post_ns),      ms(&prog_import_globals_ns),
        ms(&prog_owners_lock_ns),
    });
    std.debug.print(
        \\DRV cpu (ms): markers={d:.2} lex={d:.2} parse={d:.2} bind={d:.2} chk_init={d:.2} chk_run={d:.2} chk_deinit={d:.2}
        \\CHK cpu (ms): pre={d:.2} prereg={d:.2} stmts={d:.2} post={d:.2} publish={d:.2}
        \\CHK stmts (ms): alias={d:.2} iface={d:.2} class={d:.2} fn={d:.2} var={d:.2}
        \\CHK post (ms): unreach={d:.2} uba={d:.2} scoped={d:.2} expando={d:.2} unused={d:.2} reconcile={d:.2} other={d:.2}
        \\CHK counts: eval_cond={d} eval_mapped={d} cond_both={d} alias_hit={d} alias_miss={d} alias_skip={d}
        \\
    , .{
        ms(&drv_markers_ns),     ms(&drv_lex_ns),         ms(&drv_parse_ns),      ms(&drv_bind_ns),
        ms(&drv_chk_init_ns),    ms(&drv_chk_run_ns),     ms(&drv_chk_deinit_ns), ms(&chk_pre_passes_ns),
        ms(&chk_prereg_ns),      ms(&chk_stmts_ns),       ms(&chk_post_passes_ns), ms(&chk_publish_ns),
        ms(&chk_type_alias_ns),  ms(&chk_iface_decl_ns),  ms(&chk_class_decl_ns), ms(&chk_fn_decl_ns),
        ms(&chk_var_decl_ns),    ms(&chk_post_unreachable_ns), ms(&chk_post_uba_ns), ms(&chk_post_scoped_ns),
        ms(&chk_post_expando_ns), ms(&chk_post_unused_ns), ms(&chk_post_reconcile_ns), ms(&chk_post_other_ns),
        chk_eval_cond_cnt.load(.monotonic), chk_eval_mapped_cnt.load(.monotonic),
        chk_cond_both_branches.load(.monotonic), chk_alias_memo_hit.load(.monotonic),
        chk_alias_memo_miss.load(.monotonic), chk_alias_memo_skip.load(.monotonic),
    });
    std.debug.print(
        \\CHK pre (ms): dir={d:.2} decl_space={d:.2} jsdoc={d:.2} other={d:.2}
        \\CHK hot (ms/cnt): res_gen={d:.2}/{d} inst_iface={d:.2}/{d} subst={d:.2}/{d} reg_disp={d:.2}/{d}
        \\CHK sub (ms): var_ann={d:.2} var_init={d:.2} var_assign={d:.2} switch={d:.2} ident={d:.2}/{d} class_p1={d:.2}(fin={d:.2}) class_p2={d:.2} call={d:.2}(a={d:.2},i={d:.2},s={d:.2},c={d:.2})
        \\
    , .{
        ms(&chk_pre_directives_ns), ms(&chk_pre_decl_space_ns), ms(&chk_pre_jsdoc_ns), ms(&chk_pre_other_ns),
        ms(&chk_resolve_generic_ns), chk_resolve_generic_cnt.load(.monotonic),
        ms(&chk_inst_iface_ns), chk_inst_iface_cnt.load(.monotonic),
        ms(&chk_subst_ns), chk_subst_cnt.load(.monotonic),
        ms(&chk_reg_display_ns), chk_reg_display_cnt.load(.monotonic),
        ms(&chk_var_ann_ns), ms(&chk_var_init_ns), ms(&chk_var_assign_ns),
        ms(&chk_switch_ns), ms(&chk_ident_ns), chk_ident_cnt.load(.monotonic),
        ms(&chk_class_p1_ns), ms(&chk_cp1_fin_ns), ms(&chk_class_p2_ns), ms(&chk_call_expr_ns),
        ms(&chk_call_args_ns), ms(&chk_call_infer_ns), ms(&chk_call_subst_ns), ms(&chk_call_chk_ns),
    });
}
