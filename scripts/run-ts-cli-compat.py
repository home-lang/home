#!/usr/bin/env python3
"""Run all TypeScript CLI compatibility suites against `home-tsc`.

Supports both full mode (every standalone `scripts/tests/test-ts-*.py` suite,
used in CI) and `--fast` mode (high-signal subset for pre-commit hooks). A suite
that requires `--mode` runs once per mode. `--shard I/N` runs one part of the
list, so that CI can spread it over several machines.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import glob
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lib.proc import run_bounded, run_captured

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


# The suites' recorded controls come from these two compilers.
NATIVE_VERSION = "7.0.2"
CLASSIC_VERSION = "5.7.3"
FAILURE_LINES = 25

# These controls were recorded below a directory with a tsconfig.json, which
# TypeScript 7 rejects when files are named on the command line (TS5112).
RECORDED_INSIDE_A_PROJECT = {
    "test-ts-declaration-inference.py",
    "test-ts-pretty-formatting.py",
    "test-ts-syntax-maps.py",
}


def read_help(script: Path) -> str:
    _, help_out, help_err = run_captured([sys.executable, str(script), "--help"], timeout=60)
    return help_out + help_err


def required_modes(help_txt: str) -> list[str]:
    """Return the values of a required `--mode`; argparse brackets an optional one."""
    usage = " ".join(help_txt.split("\n\n", 1)[0].split())
    match = re.search(r"(?<!\[)--mode \{([^}]+)\}", usage)
    return match[1].split(",") if match else []


def parse_shard(value: str) -> tuple[int, int]:
    match = re.fullmatch(r"([1-9]\d*)/([1-9]\d*)", value)
    if not match or int(match[1]) > int(match[2]):
        raise argparse.ArgumentTypeError(f"expected I/N with 1 <= I <= N, got {value!r}")
    return int(match[1]), int(match[2])


def run_suite(
    script: Path,
    mode: str | None,
    help_txt: str,
    home: Path,
    ref_native: Path,
    ref_classic: Path,
    out_root: Path,
    timeout: int,
) -> tuple[str, int, str, float]:
    name = script.name if mode is None else f"{script.name} --mode {mode}"
    label = script.stem if mode is None else f"{script.stem}-{mode}"
    out_dir = out_root / label
    if script.name in RECORDED_INSIDE_A_PROJECT:
        project = out_root / "inside-a-project"
        project.mkdir(exist_ok=True)
        (project / "tsconfig.json").write_text('{"files": []}\n', encoding="utf-8")
        out_dir = project / label
    cmd = [sys.executable, str(script)]
    if mode is not None:
        cmd += ["--mode", mode]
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
    # TypeScript does not watch a folder this close to the root of the disk, such
    # as `/tmp/project`, so give the suites' projects a deeper temporary folder.
    with tempfile.TemporaryDirectory(prefix="home-ts-suite-") as scratch:
        work = Path(scratch) / "projects"
        work.mkdir()
        rc, stdout, stderr = run_captured(cmd, timeout=timeout, env={**os.environ, "TMPDIR": str(work)})
    dt = time.monotonic() - t0
    logs = out_root / "logs"
    logs.mkdir(exist_ok=True)
    (logs / f"{label}.log").write_text(
        f"$ {' '.join(cmd)}\nexit {rc} after {dt:.1f}s\n--- stdout\n{stdout}\n--- stderr\n{stderr}\n",
        encoding="utf-8", errors="replace",
    )
    lines = (stderr or stdout).strip().splitlines()
    if rc == 0:
        msg = lines[-1] if lines else ""
    else:
        # The last line alone is often only a closing bracket.
        msg = "\n".join(f"      {line[:400]}" for line in lines[-FAILURE_LINES:])
    return (name, rc, msg, dt)


def reference_path(version: str) -> Path:
    return Path.home() / f".cache/home-lang/ts-reference-{version}/node_modules/typescript/bin/tsc"


def ensure_reference(tsc: Path, version: str) -> Path:
    """Return an installed TypeScript CLI, bootstrapping `version` into a cache dir if needed."""
    if tsc.is_file():
        return tsc.resolve()
    cached_tsc = reference_path(version)
    if cached_tsc.is_file():
        return cached_tsc.resolve()
    cache_root = cached_tsc.parents[3]
    cache_root.mkdir(parents=True, exist_ok=True)
    pkg_json = cache_root / "package.json"
    pkg_json.write_text(
        f'{{"name":"home-ts-reference","private":true,"dependencies":{{"typescript":"{version}"}}}}\n',
        encoding="utf-8",
    )
    pantry = shutil.which("pantry")
    cmd = [pantry, "install"] if pantry else ["bun", "install", "--ignore-scripts"]
    print(f"Bootstrapping TypeScript {version} reference compiler in {cache_root} via {cmd[0]}...", flush=True)
    proc = run_bounded(cmd, cwd=str(cache_root), timeout=180)
    if proc.timed_out or proc.returncode != 0 or not cached_tsc.is_file():
        raise SystemExit(
            f"Failed to install TypeScript {version} reference compiler via {' '.join(cmd)}:\n{proc.stdout}\n{proc.stderr}"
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
        default=reference_path(NATIVE_VERSION),
    )
    parser.add_argument(
        "--classic",
        type=Path,
        default=reference_path(CLASSIC_VERSION),
    )
    parser.add_argument("--output", type=Path, default=None)
    parser.add_argument("--fast", action="store_true", help="Run fast pre-commit subset")
    parser.add_argument("--jobs", type=int, default=min(2, max(1, (os.cpu_count() or 2) // 2)))
    parser.add_argument("--timeout", type=int, default=300)
    parser.add_argument("--shard", type=parse_shard, default=(1, 1), metavar="I/N",
                        help="Run only part I of N")
    parser.add_argument("--list", action="store_true", help="Print the selected runs and exit")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    home = args.home.resolve()
    tests_dir = repo_root / "scripts/tests"
    if args.fast:
        scripts = [tests_dir / name for name in FAST_SUITES if (tests_dir / name).is_file()]
    else:
        scripts = sorted(
            Path(p)
            for p in glob.glob(str(tests_dir / "test-ts-*.py"))
            if Path(p).name not in EXCLUDED_SUITES
        )

    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        helps = dict(zip(scripts, pool.map(read_help, scripts)))
    runs = [(s, mode) for s in scripts for mode in (required_modes(helps[s]) or [None])]
    index, count = args.shard
    runs = runs[index - 1::count]
    if args.list:
        for script, mode in runs:
            print(script.name if mode is None else f"{script.name} --mode {mode}")
        return

    if not home.is_file():
        raise SystemExit(f"home-tsc not found at {home}; build with: zig build home-tsc -Doptimize=ReleaseFast -Denable_jsc=false")
    ref_native = ensure_reference(args.native, NATIVE_VERSION)
    ref_classic = ensure_reference(args.classic, CLASSIC_VERSION)

    temp_dir = None
    if args.output is not None:
        out_root = args.output.resolve()
        protected = {repo_root.resolve(), Path.cwd().resolve(), Path.home().resolve(), Path("/")}
        if out_root in protected or any(p.is_relative_to(out_root) for p in (repo_root.resolve(), Path.cwd().resolve())):
            raise SystemExit(
                f"Refusing to delete protected directory for --output: {out_root}. "
                "Pass a dedicated subdirectory."
            )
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
                pool.submit(run_suite, s, mode, helps[s], home, ref_native, ref_classic, out_root, args.timeout)
                for s, mode in runs
            ]
            for fut in concurrent.futures.as_completed(futs):
                name, rc, msg, dt = fut.result()
                if rc == 0:
                    passed.append(name)
                    print(f"PASS  {name:60s} ({dt:5.1f}s) {msg[:80]}", flush=True)
                else:
                    failed.append((name, rc, msg))
                    print(f"FAIL  {name:60s} ({dt:5.1f}s) rc={rc}\n{msg}", flush=True)
        print(
            f"\nTypeScript CLI compatibility: {len(passed)}/{len(runs)} passed, {len(failed)} failed",
            flush=True,
        )
        if failed:
            sys.exit(1)
    finally:
        if temp_dir is not None:
            temp_dir.cleanup()


if __name__ == "__main__":
    main()
