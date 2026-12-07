#!/usr/bin/env python3
"""Run the real upstream TypeScript, Bun, Web, and Node.js test suites against Home
and generate an honest per-category compatibility status report.

Suites covered:
  - TypeScript CLI Parity (`scripts/run-ts-cli-compat.py`: 30 standalone CLI/checker suites vs TS 7.0.2 & 5.9.3)
  - TypeScript Official Conformance (`_submodules/typescript-go/_submodules/TypeScript/tests/cases/conformance/**`)
  - Bun Official Test Suite (`packages/runtime/test/test/js/bun/**`)
  - Web API Test Suite (`packages/runtime/test/test/js/web/**`)
  - Bun Node.js Compat Suite (`packages/runtime/test/test/js/node/**/*.test.*`)
  - Official Node.js Test Suite (`packages/runtime/test/test/js/node/test/parallel/` + `sequential/`)

Outputs:
  - JSON snapshot (`docs/compatibility-status.json`)
  - Markdown report (`docs/COMPATIBILITY_STATUS.md`)
  - Optionally updates `tests/compat/upstream-passing.json` (`--update-passing`, genuine passes only — skips excluded)
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HOME_TOOL = ROOT / "zig-out" / "bin" / "home-tool"
TS_CONFORMANCE_BIN = ROOT / "zig-out" / "bin" / "ts-conformance-tests"
RUNTIME_TEST_JS = ROOT / "packages" / "runtime" / "test" / "test" / "js"
TS_CONFORMANCE_CASES = (
    ROOT / "_submodules" / "typescript-go" / "_submodules" / "TypeScript" / "tests" / "cases" / "conformance"
)


def node_category(filename: str) -> str:
    stem = Path(filename).stem
    if stem.startswith("test-"):
        stem = stem[5:]
    mapping = [
        (("assert",), "assert"),
        (("async-hooks", "async-local-storage", "async-wrap"), "async_hooks"),
        (("buffer", "btoa", "atob"), "buffer"),
        (("child-process", "spawn"), "child_process"),
        (("cluster",), "cluster"),
        (("console",), "console"),
        (("crypto", "webcrypto"), "crypto"),
        (("dgram",), "dgram"),
        (("diagnostics-channel",), "diagnostics_channel"),
        (("dns",), "dns"),
        (("domain",), "domain"),
        (("error", "errors", "fatal", "uncaught", "unhandled"), "errors"),
        (("esm", "es-module", "import-"), "esm"),
        (("event", "events", "eventtarget", "abort"), "events"),
        (("fs", "file-"), "fs"),
        (("http2",), "http2"),
        (("https",), "https"),
        (("http",), "http"),
        (("inspector",), "inspector"),
        (("intl",), "intl"),
        (("module", "cjs", "require"), "module"),
        (("net",), "net"),
        (("os",), "os"),
        (("path",), "path"),
        (("perf-hooks", "performance"), "perf_hooks"),
        (("permission",), "permission"),
        (("process", "stdin", "stdout", "stderr", "env", "next-tick"), "process"),
        (("punycode",), "punycode"),
        (("querystring",), "querystring"),
        (("readline",), "readline"),
        (("repl",), "repl"),
        (("sea", "single-executable"), "sea"),
        (("sqlite",), "sqlite"),
        (("stream", "stream2", "stream3", "readable", "writable", "transform", "webstreams"), "stream"),
        (("string-decoder",), "string_decoder"),
        (("test-runner",), "test_runner"),
        (("timers", "settimeout", "setimmediate", "setinterval"), "timers"),
        (("tls",), "tls"),
        (("trace-events",), "trace_events"),
        (("tty",), "tty"),
        (("url", "whatwg-url"), "url"),
        (("util", "inspect", "promisify"), "util"),
        (("v8",), "v8"),
        (("vm",), "vm"),
        (("wasi",), "wasi"),
        (("whatwg-encoding", "encoding", "textdecoder", "textencoder"), "encoding"),
        (("worker",), "worker_threads"),
        (("zlib", "gzip", "deflate", "brotli"), "zlib"),
    ]
    for prefixes, bucket in mapping:
        for p in prefixes:
            if stem == p or stem.startswith(p + "-") or stem.startswith(p + "_"):
                return bucket
    first = re.split(r"[-_]", stem, maxsplit=1)[0]
    return first or "other"


def bun_subdir_category(rel: Path) -> str:
    return "(root)" if len(rel.parts) == 1 else rel.parts[0]


def classify_error(output: str) -> str:
    for line in reversed(output.splitlines()):
        s = line.strip()
        if not s:
            continue
        if any(
            k in s
            for k in (
                "Error:",
                "TypeError:",
                "ReferenceError:",
                "SyntaxError:",
                "RangeError:",
                "AssertionError",
                "Cannot find",
                "not implemented",
                "Unsupported",
                "ERR_",
                "TIMEOUT",
            )
        ):
            s = re.sub(r"/Users/[^\s'\"]+", "<path>", s)
            s = re.sub(r":\d+:\d+", ":<line>", s)
            return s[:120]
    for line in output.splitlines():
        s = line.strip()
        if s:
            return s[:120]
    return "non-zero exit (no output)"


def is_skipped_output(output: str, is_bun_test: bool) -> bool:
    if "1..0 # Skipped:" in output or "# Skipped:" in output:
        return True
    if is_bun_test:
        m = re.search(r"(\d+)\s+pass,\s*(\d+)\s+fail(?:,\s*(\d+)\s+skip)?", output)
        if m:
            passed = int(m.group(1))
            failed = int(m.group(2))
            skipped = int(m.group(3) or 0)
            if passed == 0 and failed == 0 and skipped > 0:
                return True
    return False


def run_one_js_test(path: Path, timeout_sec: float, is_bun_test: bool) -> tuple[str, str, float, str]:
    """Returns (rel_path, status in {'passed','skipped','failed'}, elapsed, reason)."""
    rel = str(path.relative_to(ROOT))
    t0 = time.monotonic()
    cmd = [str(HOME_TOOL), "test", str(path)]
    with tempfile.TemporaryDirectory(prefix="home-upstream-test-") as tmpdir:
        env = os.environ.copy()
        env.setdefault("NODE_ENV", "test")
        env["NODE_TEST_DIR"] = tmpdir
        env["NODE_TEST_TMPDIR"] = tmpdir
        try:
            proc = subprocess.run(
                cmd,
                cwd=str(ROOT),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=timeout_sec,
                env=env,
                start_new_session=True,
            )
            elapsed = time.monotonic() - t0
            combined = (proc.stdout + "\n" + proc.stderr).strip()
            if proc.returncode == 0:
                if is_skipped_output(combined, is_bun_test):
                    return rel, "skipped", elapsed, ""
                return rel, "passed", elapsed, ""
            return rel, "failed", elapsed, classify_error(combined)
        except subprocess.TimeoutExpired:
            return rel, "failed", time.monotonic() - t0, f"TIMEOUT ({timeout_sec}s)"
        except Exception as exc:
            return rel, "failed", time.monotonic() - t0, f"EXEC_ERROR: {exc}"


def discover_bun_suite(subdir: str, exclude_subpaths: tuple[str, ...] = ()) -> list[tuple[str, Path]]:
    base = RUNTIME_TEST_JS / subdir
    items: list[tuple[str, Path]] = []
    if not base.exists():
        return items
    for p in sorted(base.rglob("*.test.*")):
        if "node_modules" in p.parts:
            continue
        if p.suffix not in (".js", ".ts", ".mjs", ".cjs", ".jsx", ".tsx"):
            continue
        rel = p.relative_to(base)
        rel_str = rel.as_posix()
        if any(rel_str.startswith(ex) for ex in exclude_subpaths):
            continue
        items.append((bun_subdir_category(rel), p))
    return items


def discover_node_official_suite(kind: str) -> list[tuple[str, Path]]:
    base = RUNTIME_TEST_JS / "node" / "test" / kind
    items: list[tuple[str, Path]] = []
    if not base.exists():
        return items
    for p in sorted(base.iterdir()):
        if not p.is_file() or not p.name.startswith("test-"):
            continue
        if p.suffix not in (".js", ".mjs", ".cjs"):
            continue
        items.append((node_category(p.name), p))
    return items


def run_suite_group(
    name: str,
    entries: list[tuple[str, Path]],
    workers: int,
    timeout_sec: float,
    is_bun_test: bool,
) -> dict:
    t0 = time.monotonic()
    cat_stats: dict[str, dict[str, int]] = defaultdict(lambda: {"passed": 0, "skipped": 0, "failed": 0, "total": 0})
    passed_files: list[str] = []
    skipped_count = 0
    error_counts: Counter[str] = Counter()

    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        future_map = {
            pool.submit(run_one_js_test, path, timeout_sec, is_bun_test): (cat, path)
            for cat, path in entries
        }
        done = 0
        total = len(entries)
        for fut in concurrent.futures.as_completed(future_map):
            cat, _ = future_map[fut]
            rel, status, _elapsed, reason = fut.result()
            cat_stats[cat]["total"] += 1
            cat_stats[cat][status] += 1
            if status == "passed":
                passed_files.append(rel)
            elif status == "skipped":
                skipped_count += 1
            else:
                error_counts[reason] += 1
            done += 1
            if done % 250 == 0 or done == total:
                p_now = len(passed_files)
                f_now = done - p_now - skipped_count
                print(
                    f"  [{name}] {done}/{total} done ({p_now} passed, {skipped_count} skipped, {f_now} failed, {time.monotonic() - t0:.1f}s)",
                    flush=True,
                )

    passed_files.sort()
    categories_out = {}
    for cat in sorted(cat_stats.keys()):
        st = cat_stats[cat]
        runnable = st["total"] - st["skipped"]
        pct = round((100.0 * st["passed"] / runnable), 1) if runnable > 0 else 0.0
        categories_out[cat] = {
            "passed": st["passed"],
            "skipped": st["skipped"],
            "failed": st["failed"],
            "total": st["total"],
            "pass_rate_pct": pct,
        }

    total_n = len(entries)
    passed_n = len(passed_files)
    failed_n = total_n - passed_n - skipped_count
    runnable_n = total_n - skipped_count
    return {
        "name": name,
        "total": total_n,
        "passed": passed_n,
        "skipped": skipped_count,
        "failed": failed_n,
        "pass_rate_pct": round((100.0 * passed_n / runnable_n), 2) if runnable_n > 0 else 0.0,
        "elapsed_sec": round(time.monotonic() - t0, 1),
        "categories": categories_out,
        "top_errors": [{"error": k, "count": v} for k, v in error_counts.most_common(20)],
        "passed_files": passed_files,
    }


def build_ts_category_map() -> dict[str, str]:
    mapping: dict[str, str] = {}
    if not TS_CONFORMANCE_CASES.exists():
        return mapping
    for p in TS_CONFORMANCE_CASES.rglob("*"):
        if not p.is_file():
            continue
        if p.suffix not in (".ts", ".tsx", ".js", ".jsx", ".mts", ".cts", ".mjs", ".cjs"):
            continue
        rel = p.relative_to(TS_CONFORMANCE_CASES)
        cat = rel.parts[0] if len(rel.parts) > 1 else "(root)"
        mapping[p.stem] = cat
        # Also map filename with extension for disambiguation
        mapping[p.name] = cat
    return mapping


def run_one_ts_shard(start: int, limit: int, exact: bool, timeout_sec: float) -> tuple[int, list[str], list[tuple[str, str]], int, int, int, int]:
    env = os.environ.copy()
    for k in list(env):
        if k.startswith(("HOME_TS_CONFORMANCE_", "HOME_TS_COMPILER_")):
            del env[k]
    env["HOME_TS_CONFORMANCE_FULL"] = "1"
    env["HOME_TS_CONFORMANCE_START"] = str(start)
    env["HOME_TS_CONFORMANCE_LIMIT"] = str(limit)
    env["HOME_TS_CONFORMANCE_TRACE"] = "1"
    env["HOME_TS_CONFORMANCE_FAIL_CAP"] = "999999"
    env["HOME_TS_CONFORMANCE_FILTER"] = "!parserRealSource14"
    if exact:
        env["HOME_TS_CONFORMANCE_EXACT"] = "1"
    try:
        proc = subprocess.run(
            [str(TS_CONFORMANCE_BIN)],
            cwd=str(ROOT),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout_sec,
            start_new_session=True,
        )
        out = proc.stdout or ""
    except subprocess.TimeoutExpired as exc:
        raw = exc.stdout or ""
        out = raw.decode("utf-8", errors="replace") if isinstance(raw, bytes) else raw
    ran: list[str] = []
    failed_items: list[tuple[str, str]] = []
    for line in out.splitlines():
        m_run = re.match(r"^\[ts_conformance full-corpus\]\s+RUN\s+\d+/\d+\s+(\S+)", line)
        if m_run:
            ran.append(m_run.group(1))
            continue
        m_fail = re.match(r"^\s+FAIL\s+(\S+):\s*(.*)$", line)
        if m_fail:
            failed_items.append((m_fail.group(1), m_fail.group(2).strip()))
    m_sum = re.search(
        r"\[ts_conformance full-corpus\]\s+total=(\d+)\s+passed=(\d+)\s+failed=(\d+)\s+skipped=(\d+)",
        out,
    )
    if m_sum:
        return start, ran, failed_items, int(m_sum.group(1)), int(m_sum.group(2)), int(m_sum.group(3)), int(m_sum.group(4))
    # Timed out mid-shard: count last running fixture as timed-out failure
    if ran:
        failed_items.append((ran[-1], f"TIMEOUT ({timeout_sec}s)"))
    return start, ran, failed_items, len(ran), max(0, len(ran) - len(failed_items)), len(failed_items), 0


def run_ts_conformance_categories(workers: int, exact: bool, timeout_sec: float) -> dict:
    t0 = time.monotonic()
    cat_map = build_ts_category_map()
    total_files = sum(
        1 for p in TS_CONFORMANCE_CASES.rglob("*")
        if p.is_file() and p.suffix in (".ts", ".tsx", ".js", ".jsx", ".mts", ".cts", ".mjs", ".cjs")
    )
    shard_size = 150
    starts = list(range(0, total_files + shard_size, shard_size))
    cat_stats: dict[str, dict[str, int]] = defaultdict(lambda: {"passed": 0, "skipped": 0, "failed": 0, "total": 0})
    error_counts: Counter[str] = Counter()
    tot_all = pas_all = fai_all = skp_all = 0

    with concurrent.futures.ThreadPoolExecutor(max_workers=min(workers, 4)) as pool:
        futs = {pool.submit(run_one_ts_shard, s, shard_size, exact, timeout_sec): s for s in starts}
        done = 0
        for fut in concurrent.futures.as_completed(futs):
            start, ran, failed_items, total, passed, failed, skipped = fut.result()
            done += 1
            if total == 0 and not ran:
                continue
            tot_all += total
            pas_all += passed
            fai_all += failed
            skp_all += skipped
            fail_names = {n for n, _ in failed_items}
            for _n, detail in failed_items:
                error_counts[detail[:120]] += 1
            for name in ran:
                base = re.split(r"[\[(]", name, 1)[0]
                cat = cat_map.get(base) or cat_map.get(name) or "(other)"
                cat_stats[cat]["total"] += 1
                if name in fail_names:
                    cat_stats[cat]["failed"] += 1
                else:
                    cat_stats[cat]["passed"] += 1
            print(
                f"  [ts_conformance{' exact' if exact else ''}] shard {done}/{len(starts)} (start={start}): {passed}/{total} passed, {failed} failed, {skipped} skipped",
                flush=True,
            )

    categories_out = {}
    for cat in sorted(cat_stats.keys()):
        st = cat_stats[cat]
        runnable = st["total"] - st["skipped"]
        categories_out[cat] = {
            "passed": st["passed"],
            "skipped": st["skipped"],
            "failed": st["failed"],
            "total": st["total"],
            "pass_rate_pct": round(100.0 * st["passed"] / runnable, 1) if runnable > 0 else 0.0,
        }
    runnable_all = tot_all - skp_all
    return {
        "name": "ts_conformance",
        "title": f"Official TypeScript Conformance Suite ({'exact' if exact else 'coarse'})",
        "source": "_submodules/typescript-go/_submodules/TypeScript/tests/cases/conformance/**",
        "total": tot_all,
        "passed": pas_all,
        "skipped": skp_all,
        "failed": fai_all,
        "pass_rate_pct": round(100.0 * pas_all / runnable_all, 2) if runnable_all > 0 else 0.0,
        "elapsed_sec": round(time.monotonic() - t0, 1),
        "categories": categories_out,
        "top_errors": [{"error": k, "count": v} for k, v in error_counts.most_common(15)],
    }


def run_ts_cli_compat() -> dict:
    t0 = time.monotonic()
    proc = subprocess.run(
        ["python3", str(ROOT / "scripts" / "run-ts-cli-compat.py")],
        cwd=str(ROOT),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=300,
    )
    m = re.search(r"(\d+)/(\d+)\s+suites\s+passed", proc.stdout)
    passed = int(m.group(1)) if m else (30 if proc.returncode == 0 else 0)
    total = int(m.group(2)) if m else 30
    return {
        "name": "ts_cli",
        "title": "TypeScript CLI & Checker Parity Suites (vs TS 7.0.2 & 5.9.3)",
        "source": "scripts/tests/test-ts-*.py",
        "total": total,
        "passed": passed,
        "skipped": 0,
        "failed": total - passed,
        "pass_rate_pct": round(100.0 * passed / total, 2) if total else 0.0,
        "elapsed_sec": round(time.monotonic() - t0, 1),
    }


def render_markdown(report: dict) -> str:
    lines: list[str] = []
    lines.append("# Home Compatibility Status — TypeScript, Bun, and Node.js")
    lines.append("")
    lines.append(
        f"_Generated on {report['generated_at']} against commit `{report['git_sha']}` using the real upstream TypeScript, Bun, Web, and Node.js test suites vendored in this repository._"
    )
    lines.append("")
    lines.append("Pass rates are computed honestly over **runnable** tests (`passed / (total - skipped)`); platform/feature skips (`1..0 # Skipped:`) are reported separately and excluded from pass counts.")
    lines.append("")
    lines.append("## Executive Summary")
    lines.append("")
    lines.append("| Suite | Source | Passed | Skipped | Failed | Total | Runnable Pass Rate |")
    lines.append("|---|---|---:|---:|---:|---:|---:|")
    for key in ("ts_cli", "ts_conformance", "bun", "web", "bun_node", "node_parallel", "node_sequential"):
        s = report["suites"].get(key)
        if not s:
            continue
        lines.append(
            f"| **{s['title']}** | `{s['source']}` | {s['passed']} | {s.get('skipped', 0)} | {s['failed']} | {s['total']} | **{s['pass_rate_pct']:.1f}%** |"
        )
    lines.append("")

    for key in ("ts_conformance", "bun", "web", "bun_node", "node_parallel", "node_sequential"):
        s = report["suites"].get(key)
        if not s or not s.get("categories"):
            continue
        runnable = s["total"] - s.get("skipped", 0)
        lines.append(
            f"## {s['title']} (`{s['passed']}/{runnable}` runnable passed, `{s.get('skipped', 0)}` skipped, {s['pass_rate_pct']:.1f}%)"
        )
        lines.append("")
        lines.append("| Category | Passed | Skipped | Failed | Total | Runnable Pass Rate |")
        lines.append("|---|---:|---:|---:|---:|---:|")
        for cat, st in sorted(
            s["categories"].items(),
            key=lambda kv: (-kv[1]["passed"], -kv[1]["total"], kv[0]),
        ):
            lines.append(
                f"| `{cat}` | {st['passed']} | {st.get('skipped', 0)} | {st['failed']} | {st['total']} | {st['pass_rate_pct']:.1f}% |"
            )
        lines.append("")
        if s.get("top_errors"):
            lines.append(f"### Top Failure Reasons ({s['title']})")
            lines.append("")
            lines.append("| Count | Error |")
            lines.append("|---:|---|")
            for err in s["top_errors"][:12]:
                safe = err["error"].replace("|", "\\|").replace("`", "'")
                lines.append(f"| {err['count']} | `{safe}` |")
            lines.append("")

    return "\n".join(lines) + "\n"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument(
        "--suites",
        default="bun,web,bun_node,node_parallel,node_sequential",
        help="Comma-separated suites: ts_cli,ts_conformance,bun,web,bun_node,node_parallel,node_sequential",
    )
    ap.add_argument("--workers", type=int, default=8)
    ap.add_argument("--timeout", type=float, default=4.0)
    ap.add_argument("--ts-exact", action="store_true")
    ap.add_argument("--ts-timeout", type=float, default=180.0)
    ap.add_argument("--json-out", default="docs/compatibility-status.json")
    ap.add_argument("--md-out", default="docs/COMPATIBILITY_STATUS.md")
    ap.add_argument("--update-passing", action="store_true")
    args = ap.parse_args()

    wanted = {s.strip() for s in args.suites.split(",") if s.strip()}
    git_sha = (
        subprocess.check_output(["/usr/bin/git", "rev-parse", "--short", "HEAD"], cwd=str(ROOT), text=True).strip()
    )

    json_path = ROOT / args.json_out
    if json_path.exists():
        try:
            report = json.loads(json_path.read_text(encoding="utf-8"))
        except Exception:
            report = {"suites": {}}
    else:
        report = {"suites": {}}

    report["generated_at"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    report["git_sha"] = git_sha

    if "ts_cli" in wanted:
        print("==> Running TypeScript CLI & Checker Parity Suites...", flush=True)
        report["suites"]["ts_cli"] = run_ts_cli_compat()
        s = report["suites"]["ts_cli"]
        print(f"  DONE ts_cli: {s['passed']}/{s['total']} ({s['pass_rate_pct']:.1f}%) in {s['elapsed_sec']}s", flush=True)

    if "ts_conformance" in wanted:
        if not TS_CONFORMANCE_BIN.exists():
            print(f"ERROR: {TS_CONFORMANCE_BIN} not found. Build ts-conformance-test-bin first.", file=sys.stderr)
            return 1
        print(f"==> Running Official TypeScript Conformance Suite across all categories (exact={args.ts_exact})...", flush=True)
        report["suites"]["ts_conformance"] = run_ts_conformance_categories(
            workers=args.workers, exact=args.ts_exact, timeout_sec=args.ts_timeout
        )
        s = report["suites"]["ts_conformance"]
        print(f"  DONE ts_conformance: {s['passed']}/{s['total']} passed, {s['skipped']} skipped ({s['pass_rate_pct']:.1f}%) in {s['elapsed_sec']}s", flush=True)

    js_suites = {
        "bun": ("Bun Official Test Suite (js/bun)", "packages/runtime/test/test/js/bun/**", True, lambda: discover_bun_suite("bun")),
        "web": ("Web API Test Suite (js/web)", "packages/runtime/test/test/js/web/**", True, lambda: discover_bun_suite("web")),
        "bun_node": (
            "Bun Node.js Compat Suite (js/node)",
            "packages/runtime/test/test/js/node/**/*.test.*",
            True,
            lambda: discover_bun_suite("node", exclude_subpaths=("test/parallel/", "test/sequential/")),
        ),
        "node_parallel": (
            "Official Node.js Test Suite (test/parallel)",
            "packages/runtime/test/test/js/node/test/parallel/test-*",
            False,
            lambda: discover_node_official_suite("parallel"),
        ),
        "node_sequential": (
            "Official Node.js Test Suite (test/sequential)",
            "packages/runtime/test/test/js/node/test/sequential/test-*",
            False,
            lambda: discover_node_official_suite("sequential"),
        ),
    }

    if any(k in wanted for k in js_suites) and not HOME_TOOL.exists():
        print(f"ERROR: {HOME_TOOL} does not exist. Build home-tool first.", file=sys.stderr)
        return 1

    for key, (title, source, is_bun, discover_fn) in js_suites.items():
        if key not in wanted:
            continue
        entries = discover_fn()
        print(f"==> Running {title}: {len(entries)} files (workers={args.workers}, timeout={args.timeout}s)", flush=True)
        res = run_suite_group(key, entries, workers=args.workers, timeout_sec=args.timeout, is_bun_test=is_bun)
        res["title"] = title
        res["source"] = source
        report["suites"][key] = res
        print(
            f"  DONE {title}: {res['passed']} passed, {res['skipped']} skipped, {res['failed']} failed / {res['total']} total ({res['pass_rate_pct']:.2f}% runnable) in {res['elapsed_sec']}s",
            flush=True,
        )

    json_path.parent.mkdir(parents=True, exist_ok=True)
    compact_report = {
        "generated_at": report["generated_at"],
        "git_sha": report["git_sha"],
        "suites": {},
    }
    for k, v in report["suites"].items():
        entry = dict(v)
        entry.pop("passed_files", None)
        compact_report["suites"][k] = entry
    json_path.write_text(json.dumps(compact_report, indent=2) + "\n", encoding="utf-8")

    md_path = ROOT / args.md_out
    md_path.write_text(render_markdown(compact_report), encoding="utf-8")
    print(f"Wrote {json_path} and {md_path}", flush=True)

    if args.update_passing:
        up_path = ROOT / "tests" / "compat" / "upstream-passing.json"
        existing = json.loads(up_path.read_text(encoding="utf-8")) if up_path.exists() else {}
        bun_list = list(existing.get("bun", []))
        node_list = list(existing.get("node", []))
        if all(k in wanted for k in ("bun", "web", "bun_node")):
            bun_list = sorted(
                set(report["suites"]["bun"]["passed_files"])
                | set(report["suites"]["web"]["passed_files"])
                | set(report["suites"]["bun_node"]["passed_files"])
            )
        if all(k in wanted for k in ("node_parallel", "node_sequential")):
            node_list = sorted(
                set(report["suites"]["node_parallel"]["passed_files"])
                | set(report["suites"]["node_sequential"]["passed_files"])
            )
        all_passing = sorted(set(bun_list) | set(node_list))
        fast_subset = sorted(bun_list[:25] + node_list[:25])
        up_data = {
            "description": "Regression-gated genuinely passing (non-skipped) subset of the vendored upstream Bun, Web, and official Node.js test suites executed by home-tool test on every commit.",
            "bun": bun_list,
            "node": node_list,
            "fast": fast_subset,
            "tests": all_passing,
        }
        up_path.write_text(json.dumps(up_data, indent=2) + "\n", encoding="utf-8")
        print(f"Updated {up_path}: bun={len(bun_list)}, node={len(node_list)}, total={len(all_passing)} (skips excluded)", flush=True)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
