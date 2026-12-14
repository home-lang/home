#!/usr/bin/env python3
"""Run all TypeScript CLI compatibility suites against `home-tsc`.

Supports both full mode (all 30 standalone `scripts/tests/test-ts-*.py` suites,
used in CI) and `--fast` mode (high-signal subset for pre-commit hooks).
"""
from __future__ import annotations

import argparse
import concurrent.futures
import glob
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def run_process_group(cmd: list[str], *, timeout: int) -> tuple[int, str, str]:
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
        return proc.returncode, stdout, stderr
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.communicate()
        return 124, "", f"TIMEOUT after {timeout}s"
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass

FAST_SUITES = [
    "test-ts-project-inventory.py",
    "test-ts-unmodeled-any-ratchet.py",
    "test-ts-declaration-cli.py",
    "test-ts-declaration-diagnostics-cli.py",
    "test-ts-declaration-index-cli.py",
    "test-ts-generic-indexed-cli.py",
    "test-ts-import-type-declaration-cli.py",
    "test-ts-list-files-cli.py",
    "test-ts-option-identity-cli.py",
    "test-ts-optional-indexed-cli.py",
    "test-ts-optional-object-cli.py",
    "test-ts-library-array-cli.py",
    "test-ts-recursive-interface-cli.py",
    "test-ts-buildinfo-no-emit-on-error.py",
    "test-ts-no-emit-on-error-cli.py",
    "test-ts-sound-mode-cli.py",
]

# Corpus survey controls run in conformance-gate.yml with its compiled test binary.
EXCLUDED_SUITES = {
    "test-ts-corpus-survey-controls.py",
}


def run_suite(
    script: Path,
    home: Path,
    ref_native: Path,
    ref_classic: Path,
    out_root: Path,
    timeout: int,
) -> tuple[str, int, str, float]:
    name = script.name
    out_dir = out_root / name.removesuffix(".py")
    help_proc = subprocess.run(
        [sys.executable, str(script), "--help"],
        capture_output=True,
        text=True,
        timeout=15,
    )
    help_txt = help_proc.stdout + help_proc.stderr
    cmd = [sys.executable, str(script)]
    if "--home" in help_txt:
        cmd += ["--home", str(home)]
    if "--reference" in help_txt:
        cmd += ["--reference", str(ref_native)]
    if "--native" in help_txt:
        cmd += ["--native", str(ref_native)]
    if "--classic" in help_txt:
        cmd += ["--classic", str(ref_classic)]
    if "--output" in help_txt:
        cmd += ["--output", str(out_dir)]
    t0 = time.monotonic()
    rc, stdout, stderr = run_process_group(cmd, timeout=timeout)
    dt = time.monotonic() - t0
    lines = (stderr or stdout).strip().splitlines()
    msg = lines[-1] if lines else ""
    return (name, rc, msg, dt)


def ensure_native_reference(native_path: Path) -> Path:
    """Return an installed TypeScript 7.x CLI, bootstrapping via Pantry into a cache dir if needed."""
    if native_path.is_file():
        return native_path.resolve()
    cache_root = Path.home() / ".cache/home-lang/ts-reference-7.0.2"
    cached_tsc = cache_root / "node_modules/typescript/bin/tsc"
    if cached_tsc.is_file():
        return cached_tsc.resolve()
    cache_root.mkdir(parents=True, exist_ok=True)
    pkg_json = cache_root / "package.json"
    pkg_json.write_text('{"name":"home-ts-reference","private":true,"dependencies":{"typescript":"7.0.2"}}\n', encoding="utf-8")
    pantry = shutil.which("pantry")
    cmd = [pantry, "install"] if pantry else ["bun", "install", "--ignore-scripts"]
    print(f"Bootstrapping TypeScript 7.0.2 reference compiler in {cache_root} via {cmd[0]}...", flush=True)
    proc = subprocess.run(cmd, cwd=cache_root, capture_output=True, text=True, timeout=180)
    if proc.returncode != 0 or not cached_tsc.is_file():
        raise SystemExit(
            f"Failed to install TypeScript 7.0.2 reference compiler via {' '.join(cmd)}:\n{proc.stdout}\n{proc.stderr}"
        )
    return cached_tsc.resolve()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", type=Path, default=Path("zig-out/bin/home-tsc"))
    parser.add_argument(
        "--native",
        "--reference",
        dest="native",
        type=Path,
        default=Path.home() / ".cache/home-lang/ts-reference-7.0.2/node_modules/typescript/bin/tsc",
    )
    parser.add_argument(
        "--classic",
        type=Path,
        default=Path("node_modules/typescript/bin/tsc"),
    )
    parser.add_argument("--output", type=Path, default=None)
    parser.add_argument("--fast", action="store_true", help="Run fast pre-commit subset")
    parser.add_argument("--jobs", type=int, default=min(2, max(1, (os.cpu_count() or 2) // 2)))
    parser.add_argument("--timeout", type=int, default=300)
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    home = args.home.resolve()
    ref_classic = args.classic.resolve()
    ref_native = ensure_native_reference(args.native)

    if not home.is_file():
        raise SystemExit(f"home-tsc not found at {home}; build with: zig build home-tsc -Doptimize=ReleaseFast -Denable_jsc=false")
    if not ref_classic.is_file():
        raise SystemExit(f"classic tsc not found at {ref_classic}; install deps via pantry")

    tests_dir = repo_root / "scripts/tests"
    if args.fast:
        scripts = [tests_dir / name for name in FAST_SUITES if (tests_dir / name).is_file()]
    else:
        scripts = sorted(
            Path(p)
            for p in glob.glob(str(tests_dir / "test-ts-*.py"))
            if Path(p).name not in EXCLUDED_SUITES
        )

    temp_dir = None
    if args.output is not None:
        out_root = args.output.resolve()
        if out_root.exists():
            shutil.rmtree(out_root)
        out_root.mkdir(parents=True, exist_ok=True)
    else:
        temp_dir = tempfile.TemporaryDirectory(prefix="home-ts-cli-compat-")
        out_root = Path(temp_dir.name)

    try:
        passed: list[str] = []
        failed: list[tuple[str, int, str]] = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futs = [
                pool.submit(run_suite, s, home, ref_native, ref_classic, out_root, args.timeout)
                for s in scripts
            ]
            for fut in concurrent.futures.as_completed(futs):
                name, rc, msg, dt = fut.result()
                if rc == 0:
                    passed.append(name)
                    print(f"PASS  {name:44s} ({dt:5.1f}s) {msg[:80]}", flush=True)
                else:
                    failed.append((name, rc, msg))
                    print(f"FAIL  {name:44s} ({dt:5.1f}s) rc={rc}: {msg}", flush=True)
        print(
            f"\nTypeScript CLI compatibility: {len(passed)}/{len(scripts)} passed, {len(failed)} failed",
            flush=True,
        )
        if failed:
            sys.exit(1)
    finally:
        if temp_dir is not None:
            temp_dir.cleanup()


if __name__ == "__main__":
    main()
