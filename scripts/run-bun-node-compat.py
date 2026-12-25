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
import ctypes
import concurrent.futures
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time


# A test that needs more than this is leaking, and would take the host with it.
MEMORY_LIMIT_MB = 1536


class RusageInfo(ctypes.Structure):
    """struct rusage_info_v0; ri_phys_footprint also counts compressed pages, which rss leaves out."""

    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64)
        for name in ("user", "system", "idle_wakeups", "interrupt_wakeups", "pageins", "wired", "resident", "footprint", "start", "exit")
    ]


def footprint_kb(pid: int, rss_kb: int) -> int:
    if sys.platform != "darwin":
        return rss_kb
    info = RusageInfo()
    libc = ctypes.CDLL(None)
    return info.footprint // 1024 if libc.proc_pid_rusage(pid, 0, ctypes.byref(info)) == 0 else rss_kb


def group_memory_mb(pgid: int) -> int:
    listing = subprocess.run(["ps", "-axo", "pid=,pgid=,rss="], capture_output=True, text=True).stdout
    rows = (line.split() for line in listing.splitlines())
    return sum(footprint_kb(int(row[0]), int(row[2])) for row in rows if len(row) == 3 and row[1] == str(pgid)) // 1024


def run_process_group(
    cmd: list[str],
    *,
    timeout: int,
    env: dict[str, str] | None = None,
) -> tuple[int, str, str]:
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
        start_new_session=True,
    )
    try:
        deadline = time.monotonic() + timeout
        while True:
            try:
                stdout, stderr = proc.communicate(timeout=min(0.3, max(0.01, deadline - time.monotonic())))
                return proc.returncode, stdout, stderr
            except subprocess.TimeoutExpired:
                used = group_memory_mb(proc.pid)
                if used > MEMORY_LIMIT_MB:
                    reason = 125, f"used {used} MB, over the {MEMORY_LIMIT_MB} MB limit"
                elif time.monotonic() >= deadline:
                    reason = 124, f"TIMEOUT after {timeout}s"
                else:
                    continue
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.communicate()
            return reason[0], "", reason[1]
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def kill_leftovers(home_tool: Path, before: set[int]) -> list[str]:
    """Kill processes of the runtime under test that outlived their test.

    A test may start a detached child in its own session, which killing the
    test's process group does not reach. Left alone it can grow without bound.
    Only orphans running `home_tool` that did not exist before are considered.
    """
    leftovers = []
    for pid, ppid, command in runtime_processes(home_tool):
        if ppid != 1 or pid in before:
            continue
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            continue
        leftovers.append(command)
    return leftovers


def runtime_processes(home_tool: Path) -> list[tuple[int, int, str]]:
    listing = subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout
    found = []
    for line in listing.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[2].split(" ", 1)[0] == str(home_tool):
            found.append((int(parts[0]), int(parts[1]), parts[2]))
    return found


def run_test_file(home_tool: Path, path: Path, mode: str = "test", timeout: int = 30) -> tuple[str, int, str, float]:
    t0 = time.monotonic()
    cmd = [str(home_tool), mode, str(path)]
    with tempfile.TemporaryDirectory(prefix="home-node-compat-") as tmpdir:
        env = os.environ.copy()
        env["NODE_TEST_DIR"] = tmpdir
        env["NODE_TEST_TMPDIR"] = tmpdir
        env["TEST_SERIAL_ID"] = str(os.getpid())
        before = {pid for pid, _, _ in runtime_processes(home_tool)}
        rc, stdout, stderr = run_process_group(cmd, timeout=timeout, env=env)
        if rc == -9:
            # External host OOM guard SIGKILL during transient memory pressure;
            # retry once after a short pause without masking real test failures.
            time.sleep(1.0)
            rc, stdout, stderr = run_process_group(cmd, timeout=timeout, env=env)
        leftovers = kill_leftovers(home_tool, before)
        dt = time.monotonic() - t0
        if leftovers and rc == 0:
            rc, stderr = 1, f"{stderr}\nleft a process running: {leftovers[0][:200]}"
        out = (stdout + "\n" + stderr).strip().splitlines()
        summary = out[-1] if out else ""
        # The report ends with one count per line.
        counts = re.findall(r"^ (\d+ (?:pass|fail|skip|todo|errors?))$", stderr, re.M)
        if mode == "test" and counts:
            summary = f"({', '.join(counts)})"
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
        bun_check = subprocess.run(["bun", "--version"], capture_output=True, text=True)
        if bun_check.returncode == 0:
            print("=== Cross-checking first-party compat suites under Bun ===", flush=True)
            bun_run = subprocess.run(
                ["bun", "test", "--cwd", str(repo_root / "tests/compat")],
                capture_output=True,
                text=True,
                timeout=60,
            )
            if bun_run.returncode == 0:
                print("PASS  bun test --cwd tests/compat", flush=True)
            else:
                failures.append(f"bun test --cwd tests/compat failed:\n{bun_run.stdout}\n{bun_run.stderr}")
                print(f"FAIL  bun test --cwd tests/compat\n{bun_run.stderr}", flush=True)

    # 2. Core home-tool profile contract checks
    profile_checks = [
        (
            "node_builtin_modules --full-host",
            [str(home_tool), "run", str(repo_root / "packages/runtime/test/tool_modules/node_builtin_modules.mjs"), "--full-host"],
        ),
        (
            "tool_win32_path_fixture",
            [sys.executable, str(repo_root / "packages/runtime/test/tool_win32_path_fixture.py"), str(home_tool), str(repo_root / "packages/runtime/test/tool_modules")],
        ),
    ]
    print("=== Runtime profile contracts ===", flush=True)
    for label, cmd in profile_checks:
        t0 = time.monotonic()
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        dt = time.monotonic() - t0
        if proc.returncode == 0:
            print(f"PASS  {label:55s} ({dt:4.2f}s)", flush=True)
        else:
            err = (proc.stderr or proc.stdout).strip().splitlines()[-1:] or [f"rc={proc.returncode}"]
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
            missing = 0
            for entry in entries:
                if isinstance(entry, str):
                    rel_path, mode = entry, "test"
                else:
                    rel_path, mode = entry["path"], entry.get("mode", "test")
                full = repo_root / rel_path
                if not full.is_file():
                    total_files += 1
                    missing += 1
                    failures.append(f"missing upstream test: {rel_path}")
                    print(f"FAIL  {rel_path:65s} file is missing", flush=True)
                    continue
                futs.append((rel_path, pool.submit(run_test_file, home_tool, full, mode, 20)))
            if missing:
                print(
                    f"{missing} pinned test files are not in this checkout. "
                    "If it is sparse, include packages/runtime/test/test/.",
                    flush=True,
                )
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
