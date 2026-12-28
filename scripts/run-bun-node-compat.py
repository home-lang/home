#!/usr/bin/env python3
"""Run Bun and Node.js compatibility test suites on unified `home` (`zig-js`).

Executes:
1. First-party Node.js & Bun compatibility suites (`tests/compat/nodejs/` and `tests/compat/bun/`)
   under `zig-out/bin/home test` (and optionally cross-checks them under `bun test`).
2. Curated upstream Bun & Node.js test suites pinned in `tests/compat/upstream-passing.json`.
3. Key `home` runtime profile verification contracts (`node_builtin_modules`, `win32_path`, etc.).
"""
from __future__ import annotations

import argparse
import concurrent.futures
import itertools
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lib.proc import run_process_group

_SERIAL_ID_LOCK = threading.Lock()
_SERIAL_ID_COUNTER = itertools.count(1)


def _next_serial_id() -> str:
    with _SERIAL_ID_LOCK:
        return f"{os.getpid()}_{next(_SERIAL_ID_COUNTER)}"


def run_test_file(home_tool: Path, path: Path, mode: str = "test", timeout: int = 30) -> tuple[str, int, str, float]:
    t0 = time.monotonic()
    cmd = [str(home_tool), mode, str(path)]
    with tempfile.TemporaryDirectory(prefix="home-node-compat-") as tmpdir:
        env = os.environ.copy()
        env["NODE_TEST_DIR"] = tmpdir
        env["NODE_TEST_TMPDIR"] = tmpdir
        env["TEST_SERIAL_ID"] = _next_serial_id()
        rc, stdout, stderr = run_process_group(cmd, timeout=timeout, env=env)
        if rc == -9:
            # External host OOM guard SIGKILL during transient memory pressure;
            # retry once after a short pause without masking real test failures.
            time.sleep(1.0)
            rc, stdout, stderr = run_process_group(cmd, timeout=timeout, env=env)
        dt = time.monotonic() - t0
        out = (stdout + "\n" + stderr).strip().splitlines()
        summary = out[-1] if out else ""
        return (str(path), rc, summary, dt)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", "--home-tool", dest="home_bin", type=Path, default=Path("zig-out/bin/home"))
    parser.add_argument("--fast", action="store_true", help="Run fast subset (first-party + smoke + core upstream)")
    parser.add_argument("--skip-bun-cross-check", action="store_true")
    parser.add_argument("--jobs", type=int, default=1)
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    home_tool = args.home_bin.resolve()
    if not home_tool.is_file():
        raise SystemExit(
            f"home binary not found at {home_tool}; build with: ./scripts/build-zig-js.sh && ./pantry/.bin/zig build home -Doptimize=ReleaseSafe"
        )

    failures: list[str] = []
    total_files = 0
    total_passed_cases = 0

    # 1. First-party Node.js & Bun compatibility suites on home-tool
    compat_tests = sorted((repo_root / "tests/compat").rglob("*.test.ts"))
    print(f"=== First-party Node.js & Bun compat suites ({len(compat_tests)} files) ===", flush=True)
    for test_file in compat_tests:
        rel = test_file.relative_to(repo_root)
        _, rc, msg, dt = run_test_file(home_tool, test_file, mode="test", timeout=30)
        total_files += 1
        if rc == 0:
            m = re.search(r"\((\d+) pass", msg)
            if m:
                total_passed_cases += int(m.group(1))
            print(f"PASS  {str(rel):55s} ({dt:4.2f}s) {msg}", flush=True)
        else:
            failures.append(f"{rel}: rc={rc} {msg}")
            print(f"FAIL  {str(rel):55s} ({dt:4.2f}s) rc={rc}: {msg}", flush=True)

    # Cross-check first-party suites under real Bun when installed
    if not args.skip_bun_cross_check:
        try:
            bun_rc, _, _ = run_process_group(["bun", "--version"], timeout=10)
        except FileNotFoundError:
            bun_rc = 127
        if bun_rc == 0:
            print("=== Cross-checking first-party compat suites under Bun ===", flush=True)
            total_files += 1
            bun_rc, bun_stdout, bun_stderr = run_process_group(
                ["bun", "test", "--cwd", str(repo_root / "tests/compat")],
                timeout=60,
            )
            if bun_rc == 0:
                print("PASS  bun test --cwd tests/compat", flush=True)
            else:
                failures.append(f"bun test --cwd tests/compat failed:\n{bun_stdout}\n{bun_stderr}")
                print(f"FAIL  bun test --cwd tests/compat\n{bun_stderr}", flush=True)

    # 2. Core home-tool profile contract checks
    profile_checks = [
        (
            "node_builtin_modules --home-profile",
            [str(home_tool), "run", str(repo_root / "packages/runtime/test/tool_modules/node_builtin_modules.mjs"), "--home-profile"],
        ),
        (
            "tool_win32_path_fixture",
            [sys.executable, str(repo_root / "packages/runtime/test/tool_win32_path_fixture.py"), str(home_tool), str(repo_root / "packages/runtime/test/tool_modules")],
        ),
    ]
    print("=== Runtime profile contracts ===", flush=True)
    for label, cmd in profile_checks:
        t0 = time.monotonic()
        total_files += 1
        rc, stdout, stderr = run_process_group(cmd, timeout=60)
        dt = time.monotonic() - t0
        if rc == 0:
            print(f"PASS  {label:55s} ({dt:4.2f}s)", flush=True)
        else:
            err = (stderr or stdout).strip().splitlines()[-1:] or [f"rc={rc}"]
            failures.append(f"{label}: {err[0]}")
            print(f"FAIL  {label:55s} ({dt:4.2f}s) {err[0]}", flush=True)

    # 3. Curated upstream Bun & Node.js tests
    manifest_path = repo_root / "tests/compat/upstream-passing.json"
    if manifest_path.is_file():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        all_tests = manifest.get("tests") or sorted(set(manifest.get("bun", [])) | set(manifest.get("node", [])))
        entries = manifest.get("fast", all_tests[:50]) if args.fast else all_tests
        print(f"=== Curated upstream Bun & Node.js tests ({len(entries)} files) ===", flush=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futs = []
            for entry in entries:
                if isinstance(entry, str):
                    rel_path, mode = entry, "test"
                else:
                    rel_path, mode = entry["path"], entry.get("mode", "test")
                full = repo_root / rel_path
                if not full.is_file():
                    total_files += 1
                    failures.append(f"missing upstream test: {rel_path}")
                    continue
                futs.append((rel_path, pool.submit(run_test_file, home_tool, full, mode, 20)))
            for rel_path, fut in futs:
                _, rc, msg, dt = fut.result()
                total_files += 1
                if rc == 0:
                    m = re.search(r"\((\d+) pass", msg)
                    if m:
                        total_passed_cases += int(m.group(1))
                    print(f"PASS  {rel_path:65s} ({dt:4.2f}s)", flush=True)
                else:
                    failures.append(f"{rel_path}: rc={rc} {msg}")
                    print(f"FAIL  {rel_path:65s} ({dt:4.2f}s) rc={rc}: {msg}", flush=True)

    print(
        f"\nBun & Node.js compatibility summary: {total_files - len(failures)}/{total_files} suites passed, "
        f"{total_passed_cases} test cases verified, {len(failures)} failures",
        flush=True,
    )
    if failures:
        sys.exit(1)


if __name__ == "__main__":
    main()
