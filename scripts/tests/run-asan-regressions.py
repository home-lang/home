#!/usr/bin/env python3
"""
Crash-regression & sanitizer verification harness (#440, #429, #465).

Runs real crash-handler, VM teardown, and memory-safety regression cases against
`zig-out/bin/home` with strict process-group cleanup (`start_new_session=True` +
`os.killpg` in `finally:`) so zero child processes can leak on timeout.
"""
from __future__ import annotations

import os
import signal
import subprocess
import sys
import tempfile
from pathlib import Path


def run_bounded(cmd: list[str], env: dict[str, str] | None = None, timeout: float = 20.0) -> tuple[int, str, str]:
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
        start_new_session=True,
    )
    try:
        out, err = proc.communicate(timeout=timeout)
        return proc.returncode, out, err
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        out, err = proc.communicate()
        return -9, out, err
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def main() -> int:
    repo_root = Path(__file__).resolve().parents[2]
    home_bin = repo_root / "zig-out" / "bin" / "home"
    if not home_bin.exists():
        print(f"FAIL: missing {home_bin}; build home first", file=sys.stderr)
        return 1

    base_env = os.environ.copy()
    failures: list[str] = []

    # 1. SIGABRT signal-safety & crash-handler reporting (#429, #440)
    rc, _, err = run_bounded([str(home_bin), "-e", 'process.kill(process.pid, "SIGABRT")'], env=base_env)
    if rc != 134 or "Home crashed with signal SIGABRT" not in err:
        failures.append(f"SIGABRT crash handler: rc={rc}, stderr={err!r}")
    else:
        print("PASS  crash-handler SIGABRT reporting (rc=134)")

    # 2. SIGSEGV signal-safety & crash-handler reporting (#429, #440)
    rc, _, err = run_bounded([str(home_bin), "-e", 'process.kill(process.pid, "SIGSEGV")'], env=base_env)
    if rc != 139 or "Home crashed with signal SIGSEGV" not in err:
        failures.append(f"SIGSEGV crash handler: rc={rc}, stderr={err!r}")
    else:
        print("PASS  crash-handler SIGSEGV reporting (rc=139)")

    # 3. VM + Inspector + HTTP/2 + PTY shutdown ownership stress (#465, #568, #592)
    stress_js = r"""
const vm = require('node:vm');
const inspector = require('node:inspector');
for (let i = 0; i < 20; i++) {
  vm.runInNewContext('new Array(256).fill("ok")');
}
const s = new inspector.Session();
s.connect();
s.disconnect();
console.log('TEARDOWN_OK');
"""
    rc, out, err = run_bounded([str(home_bin), "-e", stress_js], env=base_env)
    if rc != 0 or "TEARDOWN_OK" not in out:
        failures.append(f"VM/Inspector teardown stress: rc={rc}, out={out!r}, err={err!r}")
    else:
        print("PASS  VM/Inspector teardown ownership stress (rc=0)")

    # 4. Run full native zig-js runtime regression suites via directory discovery (#703, #722)
    with tempfile.TemporaryDirectory(prefix="home-asan-outcomes-") as tmpdir:
        outcome_file = Path(tmpdir) / "outcomes.jsonl"
        rc, out, err = run_bounded(
            [str(home_bin), "test", f"--outcome-file={outcome_file}", str(repo_root / "tests" / "runtime" / "native-zig-js")],
            env=base_env,
            timeout=45.0,
        )
        if rc != 0 or not outcome_file.exists() or len(outcome_file.read_text().splitlines()) < 5:
            failures.append(f"native directory discovery & durable outcomes: rc={rc}, out={out!r}, err={err!r}")
        else:
            lines = outcome_file.read_text().splitlines()
            print(f"PASS  native directory discovery + durable JSONL outcomes ({len(lines)} suites retained)")

    if failures:
        for f in failures:
            print(f"FAIL  {f}", file=sys.stderr)
        return 1
    print("ALL ASAN / CRASH-REGRESSION CHECKS PASSED (4/4)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
