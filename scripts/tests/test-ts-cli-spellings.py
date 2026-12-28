#!/usr/bin/env python3
"""Differential qualification for Goal 17 CLI overrides and spelling combinations.

Covers case-insensitive / single-dash / double-dash / short-alias build-mode
entry and flags, @response-file precedence, TS5023/TS5072/TS5077/TS5093/TS5094/
TS6044/TS6369 diagnostics, --listEmittedFiles (ordinary, --build, --watch),
--rootDir and --removeComments overrides, and strictness sub-flag CLI overrides
across TypeScript 5.7.3 (classic), native TSgo 7.0.2 (native), and Home.

Control file scripts/tests/test-ts-cli-spellings-controls.json contains ONLY
classic (5.7.3) vs native (7.0.2) SDK differences generated via --controls-only,
never Home-derived waivers.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import selectors
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import time
from pathlib import Path

CONTROL = Path(__file__).with_name("test-ts-cli-spellings-controls.json")
WATCH_SENTINEL = re.compile(r"Found \d+ errors?\. Watching for file changes\.")
WATCH_CLOCK_PREFIX = re.compile(r"^(?:\[\d{1,2}:\d{2}:\d{2}(?: [AP]M)?\] |\d{1,2}:\d{2}:\d{2}(?: [AP]M)? - )", re.MULTILINE)


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def compiler_meta(home: str | None, classic: str, native: str) -> dict:
    def info(path_str: str, is_classic: bool = False) -> dict:
        p = Path(path_str)
        ver = _run_process_group([path_str, "--version"], capture_output=True, text=True).stdout
        entry = {
            "path": path_str,
            "sha256": sha256_file(p),
            "version": ver,
        }
        if is_classic:
            impl = p.parent.parent / "lib" / "_tsc.js"
            if impl.exists():
                entry["implementation_sha256"] = sha256_file(impl)
        return entry

    meta = {
        "classic": info(classic, is_classic=True),
        "native": info(native),
    }
    if home:
        meta["home"] = info(home)
    return meta


def clean_env() -> dict[str, str]:
    return {
        k: v
        for k, v in os.environ.items()
        if k not in ("NO_COLOR", "FORCE_COLOR", "CLICOLOR", "CLICOLOR_FORCE")
    }


def normalize_output(text: str, root: Path) -> str:
    resolved = str(root.resolve())
    raw = str(root)
    out = text.replace("\r\n", "\n")
    if resolved:
        out = out.replace(resolved, "<ROOT>")
    if raw and raw != resolved:
        out = out.replace(raw, "<ROOT>")
    out = WATCH_CLOCK_PREFIX.sub("", out)
    # Normalize classic's `<ROOT>/lib/tsconfig.json` vs native's `lib/tsconfig.json`
    # only in verbose build status messages (`Building project '...'`).
    out = out.replace("Building project '<ROOT>/", "Building project '")
    out = out.replace("would build project '<ROOT>/", "would build project '")
    return out


def write_fixture(root: Path, files: dict[str, str]) -> None:
    if root.exists():
        shutil.rmtree(root)
    root.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")


def snapshot_outputs(root: Path, initial_files: set[str]) -> dict[str, str]:
    out: dict[str, str] = {}
    for p in sorted(root.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(root).as_posix()
        if rel in initial_files:
            continue
        if rel.endswith(".tsbuildinfo"):
            out[rel] = "<TSBUILDINFO>"
        else:
            out[rel] = p.read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n")
    return out


def base_proj_cfg(extra: dict | None = None, files: list[str] | None = None) -> str:
    co = {
        "target": "ESNext",
        "module": "ESNext",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
        "declaration": True,
    }
    if extra:
        co.update(extra)
    return json.dumps({"compilerOptions": co, "files": files or ["src/index.ts"]}, indent=2) + "\n"


def build_solution_files(lib_extra: dict | None = None) -> dict[str, str]:
    co = {
        "composite": True,
        "strict": True,
        "target": "ESNext",
        "module": "ESNext",
        "outDir": "dist",
    }
    if lib_extra:
        co.update(lib_extra)
    return {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./lib"}]}, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": co, "files": ["index.ts"]}, indent=2) + "\n",
        "lib/index.ts": "export const val: number = 1;\n",
    }


def matrix_cases() -> list[dict]:
    base_files = {
        "tsconfig.json": base_proj_cfg(),
        "src/index.ts": "export const x: number = 1;\n",
    }
    sol_files = build_solution_files()
    cases: list[dict] = []

    def add(group: str, name: str, steps: list[list[str]], files: dict[str, str]):
        cases.append({
            "group": group,
            "name": name,
            "id": f"{group}/{name}",
            "steps": steps,
            "files": files,
        })

    # 1. build-entry-and-spellings
    add("build-entry-and-spellings", "build-upper-B", [["-B", "--pretty", "false"]], sol_files)
    add("build-entry-and-spellings", "build-single-dash", [["-build", "--pretty", "false"]], sol_files)
    add("build-entry-and-spellings", "build-upper-BUILD", [["--BUILD", "--pretty", "false"]], sol_files)
    add("build-entry-and-spellings", "build-double-dash-b", [["--b", "--pretty", "false"]], sol_files)
    add("build-entry-and-spellings", "build-double-dash-B", [["--B", "--pretty", "false"]], sol_files)
    add("build-entry-and-spellings", "build-upper-short-V-F", [["-b", "-V", "-F", "--pretty", "false"]], sol_files)
    add("build-entry-and-spellings", "build-upper-short-D-dry", [["-b", "-D", "--pretty", "false"]], sol_files)
    add("build-entry-and-spellings", "build-clean-false-force", [["-b", "--clean", "false", "--force", "--pretty", "false"]], sol_files)

    # 2. build-diagnostics-and-rsp
    add("build-diagnostics-and-rsp", "build-rejected-mixed-case", [["-b", "--STRICT", "-outDir", "x", "--pretty", "false"]], sol_files)
    add("build-diagnostics-and-rsp", "build-short-compiler-flags", [["-b", "-p", "tsconfig.json", "-t", "es2020", "-m", "commonjs", "--pretty", "false"]], sol_files)
    add("build-diagnostics-and-rsp", "build-unknown-and-typo", [["-b", "--verbos", "--zzzqqq", "--pretty", "false"]], sol_files)
    add("build-diagnostics-and-rsp", "build-triple-dash-and-eq", [["-b", "---verbose", "--verbose=true", "--pretty", "false"]], sol_files)
    add("build-diagnostics-and-rsp", "build-repeated-build-flag", [["-b", "--BUILD", "--pretty", "false"]], sol_files)
    add("build-diagnostics-and-rsp", "build-rsp-file", [["-b", "@args.rsp"]], {**sol_files, "args.rsp": "--verbose\n--force\n--pretty false\n"})
    add("build-diagnostics-and-rsp", "build-rsp-starts-with-b", [["@args.rsp"]], {**sol_files, "args.rsp": "-b\n--verbose\n--pretty false\n"})

    # 3. normal-diagnostics-and-spellings
    add("normal-diagnostics-and-spellings", "normal-build-only-upper-and-single", [["--VERBOSE", "-clean", "--pretty", "false"]], base_files)
    add("normal-diagnostics-and-spellings", "normal-nonfirst-build-upper-and-single", [["--strict", "--BUILD", "-build", "--pretty", "false"]], base_files)
    add("normal-diagnostics-and-spellings", "normal-nonfirst-short-b-B", [["--strict", "-b", "-B", "--pretty", "false"]], base_files)
    add("normal-diagnostics-and-spellings", "normal-unknown-triple-dash-and-eq", [["-p", "tsconfig.json", "--totallyUnknownFlag", "---strict", "--noEmit=true", "--pretty", "false"]], base_files)
    add("normal-diagnostics-and-spellings", "normal-missing-value-rootDir", [["-p", "tsconfig.json", "--pretty", "false", "--rootDir"]], base_files)
    add("normal-diagnostics-and-spellings", "normal-upper-short-D-false", [["-p", "tsconfig.json", "-D", "false", "--pretty", "false"]], base_files)
    add("normal-diagnostics-and-spellings", "normal-rsp-overridden-by-cli", [["-p", "tsconfig.json", "@opts.rsp", "--outDir", "cli_out", "--declaration", "true", "--pretty", "false"]], {**base_files, "opts.rsp": "--outDir rsp_out\n--declaration false\n"})
    add("normal-diagnostics-and-spellings", "normal-repeated-last-wins", [["-p", "tsconfig.json", "--noEmit", "true", "--NOEMIT", "false", "--outDir", "first", "--OUTDIR", "second", "--pretty", "false"]], base_files)

    # 4. list-emitted-files-and-layout
    add("list-emitted-files-and-layout", "normal-listEmittedFiles", [["-p", "tsconfig.json", "--listEmittedFiles", "--pretty", "false"]], base_files)
    add("list-emitted-files-and-layout", "normal-listEmittedFiles-maps", [["-p", "tsconfig.json", "--sourceMap", "--declarationMap", "--LISTEMITTEDFILES", "--pretty", "false"]], base_files)
    add("list-emitted-files-and-layout", "normal-listEmittedFiles-noEmit", [["-p", "tsconfig.json", "--noEmit", "--listEmittedFiles", "--pretty", "false"]], base_files)
    add("list-emitted-files-and-layout", "normal-listEmittedFiles-cfg-false", [["-p", "tsconfig.json", "--listEmittedFiles", "false", "--pretty", "false"]], {
        "tsconfig.json": base_proj_cfg({"listEmittedFiles": True}),
        "src/index.ts": base_files["src/index.ts"],
    })
    add("list-emitted-files-and-layout", "build-listEmittedFiles", [["-b", "--listEmittedFiles", "--pretty", "false"]], sol_files)
    add("list-emitted-files-and-layout", "build-listEmittedFiles-cfg-false", [["-b", "--listEmittedFiles", "false", "--pretty", "false"]], build_solution_files({"listEmittedFiles": True}))
    add("list-emitted-files-and-layout", "normal-rootDir-and-removeComments", [["-p", "tsconfig.json", "--rootDir", ".", "--removeComments", "--pretty", "false"]], {
        "tsconfig.json": json.dumps({
            "compilerOptions": {"target": "ESNext", "module": "ESNext", "outDir": "dist"},
            "files": ["src/sub/index.ts"],
        }, indent=2) + "\n",
        "src/sub/index.ts": "// strip me\nexport const x = 1;\n",
    })

    # 5. strictness-cli-overrides
    add("strictness-cli-overrides", "strict-true-noImplicitAny-false", [["-p", "tsconfig.json", "--noImplicitAny", "false", "--pretty", "false"]], {
        "tsconfig.json": json.dumps({"compilerOptions": {"strict": True, "noEmit": True}, "files": ["index.ts"]}, indent=2) + "\n",
        "index.ts": "export function f(x) { return x; }\n",
    })
    add("strictness-cli-overrides", "strict-true-strictNullChecks-false", [["-p", "tsconfig.json", "--strictNullChecks", "false", "--pretty", "false"]], {
        "tsconfig.json": json.dumps({"compilerOptions": {"strict": True, "noEmit": True}, "files": ["index.ts"]}, indent=2) + "\n",
        "index.ts": "export const x: number = null;\n",
    })
    add("strictness-cli-overrides", "strict-false-noImplicitAny-true", [["-p", "tsconfig.json", "--strict", "false", "--noImplicitAny", "true", "--pretty", "false"]], {
        "tsconfig.json": json.dumps({"compilerOptions": {"strict": True, "noEmit": True}, "files": ["index.ts"]}, indent=2) + "\n",
        "index.ts": "export function f(x) { const y: number = null; return x; }\n",
    })
    add("strictness-cli-overrides", "noFallthroughCasesInSwitch-override", [["-p", "tsconfig.json", "--noFallthroughCasesInSwitch", "--pretty", "false"]], {
        "tsconfig.json": json.dumps({"compilerOptions": {"strict": True, "noEmit": True}, "files": ["index.ts"]}, indent=2) + "\n",
        "index.ts": "export function f(x: number) { switch (x) { case 1: x++; case 2: return x; } return 0; }\n",
    })
    add("strictness-cli-overrides", "noUncheckedIndexedAccess-override", [["-p", "tsconfig.json", "--noUncheckedIndexedAccess", "--pretty", "false"]], {
        "tsconfig.json": json.dumps({"compilerOptions": {"strict": True, "noEmit": True}, "files": ["index.ts"]}, indent=2) + "\n",
        "index.ts": "export function f(a: number[]): number { return a[0]; }\n",
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch-project-listEmittedFiles",
            "args": ["-p", "tsconfig.json", "-W", "--LISTEMITTEDFILES", "--pretty", "false", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": base_proj_cfg(),
                "src/index.ts": "export const count: number = 1;\n",
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-source", "edits": {"src/index.ts": "export const count: number = 2;\n"}},
            ],
        },
        {
            "id": "watch-project-strict-override",
            "args": ["-p", "tsconfig.json", "--watch", "--noImplicitAny", "false", "--strictNullChecks", "false", "--pretty", "false", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": json.dumps({"compilerOptions": {"strict": True, "noEmit": True}, "files": ["index.ts"]}, indent=2) + "\n",
                "index.ts": "export function f(x) { const y: number = null; return x; }\n",
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "introduce-error", "edits": {"index.ts": "export const bad: number = \"nope\";\n"}},
                {"name": "recover", "edits": {"index.ts": "export function f(x) { const y: number = null; return x; }\n"}},
            ],
        },
        {
            "id": "watch-build-upper-flags-listEmittedFiles",
            "args": ["-B", "-W", "--LISTEMITTEDFILES", "--pretty", "false", "--preserveWatchOutput"],
            "files": build_solution_files(),
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-lib", "edits": {"lib/index.ts": "export const val: number = 2;\n"}},
            ],
        },
    ]


def read_until_watch_sentinel(proc: subprocess.Popen, timeout: float = 30.0) -> str:
    assert proc.stdout is not None
    sel = selectors.DefaultSelector()
    sel.register(proc.stdout, selectors.EVENT_READ)
    buf = ""
    deadline = time.monotonic() + timeout
    try:
        while time.monotonic() < deadline:
            remaining = max(0.05, deadline - time.monotonic())
            events = sel.select(timeout=min(0.25, remaining))
            if not events:
                if proc.poll() is not None:
                    rest = os.read(proc.stdout.fileno(), 65536).decode("utf-8", errors="replace")
                    buf += rest
                    break
                continue
            chunk = os.read(proc.stdout.fileno(), 65536).decode("utf-8", errors="replace")
            if not chunk:
                break
            buf += chunk
            if WATCH_SENTINEL.search(buf):
                # Wait briefly only if the sentinel line hasn't terminated with \n.
                if not buf.endswith("\n"):
                    if sel.select(timeout=0.05):
                        more = os.read(proc.stdout.fileno(), 65536).decode("utf-8", errors="replace")
                        buf += more
                break
    finally:
        sel.close()
    return buf


def collapse_duplicate_watch_cycles(norm: str) -> str:
    # FSEvents on macOS occasionally fires a spurious no-op incremental cycle
    # right after initial startup or duplicates an identical cycle on one write.
    marker = "File change detected. Starting incremental compilation...\n"
    noop = marker + "\nFound 0 errors. Watching for file changes.\n\n"
    if norm.startswith("Starting compilation in watch mode...") and norm.endswith(noop):
        norm = norm[: -len(noop)]
    if norm.count(marker) <= 1:
        return norm
    parts = norm.split(marker)
    head = parts[0]
    cycles = [marker + p for p in parts[1:]]
    deduped: list[str] = []
    for c in cycles:
        if not deduped or deduped[-1] != c:
            deduped.append(c)
    return head + "".join(deduped)


def run_matrix(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(Path(__file__), out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))

    controls = json.loads(CONTROL.read_text(encoding="utf-8")) if CONTROL.exists() else {}
    matrix_controls = controls.setdefault("matrix", {})
    compilers = compiler_meta(None if args.controls_only else args.home, args.classic, args.native)

    observations: list[dict] = []
    failures: list[dict] = []

    for case in matrix_cases():
        cid = case["id"]
        initial_files = set(case["files"].keys())
        per_engine: dict[str, list[dict]] = {}
        for eng, bin_path in engines:
            work = out_dir / "work" / cid.replace("/", "__") / eng
            write_fixture(work, case["files"])
            step_rows: list[dict] = []
            for step_idx, step_args in enumerate(case["steps"]):
                proc = _run_process_group(
                    [bin_path, *step_args],
                    cwd=work,
                    env=clean_env(),
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                norm_out = normalize_output(proc.stdout, work)
                norm_err = normalize_output(proc.stderr, work)
                outputs = snapshot_outputs(work, initial_files)
                row = {
                    "case": cid,
                    "group": case["group"],
                    "step": step_idx,
                    "engine": eng,
                    "args": step_args,
                    "exit": proc.returncode,
                    "raw_stdout": proc.stdout,
                    "raw_stderr": proc.stderr,
                    "normalized_stdout": norm_out,
                    "normalized_stderr": norm_err,
                    "outputs": outputs,
                }
                observations.append(row)
                step_rows.append({
                    "exit": proc.returncode,
                    "normalized_stdout": norm_out,
                    "normalized_stderr": norm_err,
                    "outputs": outputs,
                })
            per_engine[eng] = step_rows

        if args.controls_only:
            matrix_controls[cid] = {
                "classic": per_engine["classic"],
                "native": per_engine["native"],
            }
        else:
            expected = matrix_controls.get(cid)
            if not expected:
                failures.append({"case": cid, "reason": "missing_control"})
                continue
            for sdk in ("classic", "native"):
                if per_engine[sdk] != expected[sdk]:
                    failures.append({
                        "case": cid,
                        "engine": sdk,
                        "reason": "sdk_control_drift",
                        "expected": expected[sdk],
                        "actual": per_engine[sdk],
                    })
            if per_engine["home"] != per_engine["native"] and per_engine["home"] != per_engine["classic"]:
                failures.append({
                    "case": cid,
                    "engine": "home",
                    "reason": "home_mismatch",
                    "classic": per_engine["classic"],
                    "native": per_engine["native"],
                    "home": per_engine["home"],
                })

    if args.controls_only:
        controls["compilers"] = compilers
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "controls-only" if args.controls_only else "matrix",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"matrix: observations={len(observations)} failures={len(failures)} passed={report['passed']}")
    if failures:
        print(json.dumps(failures[:5], indent=2))
        raise SystemExit(1)
    return report


def run_watch(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(Path(__file__), out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))

    controls = json.loads(CONTROL.read_text(encoding="utf-8")) if CONTROL.exists() else {}
    watch_controls = controls.setdefault("watch", {})
    compilers = compiler_meta(None if args.controls_only else args.home, args.classic, args.native)

    observations: list[dict] = []
    failures: list[dict] = []

    for case in watch_cases():
        cid = case["id"]
        initial_files = set(case["files"].keys())
        per_phase: dict[str, dict[str, dict]] = {p["name"]: {} for p in case["phases"]}

        for eng, bin_path in engines:
            work = out_dir / "work" / cid / eng
            write_fixture(work, case["files"])
            time.sleep(0.15)
            proc = subprocess.Popen(
                [bin_path, *case["args"]],
                cwd=work,
                env=clean_env(),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            try:
                for phase in case["phases"]:
                    pname = phase["name"]
                    if phase["edits"]:
                        time.sleep(0.45)
                        # Drain any stale macOS FSEvents startup cycle before writing the edit.
                        drain_sel = selectors.DefaultSelector()
                        drain_sel.register(proc.stdout, selectors.EVENT_READ)
                        try:
                            while drain_sel.select(timeout=0.08):
                                stale = os.read(proc.stdout.fileno(), 65536)
                                if not stale:
                                    break
                        finally:
                            drain_sel.close()
                        for rel, content in phase["edits"].items():
                            p = work / rel
                            p.parent.mkdir(parents=True, exist_ok=True)
                            p.write_text(content, encoding="utf-8")
                    raw_out = read_until_watch_sentinel(proc, timeout=35.0)
                    norm_out = collapse_duplicate_watch_cycles(normalize_output(raw_out, work))
                    outputs = snapshot_outputs(work, initial_files)
                    row = {
                        "case": cid,
                        "phase": pname,
                        "engine": eng,
                        "args": case["args"],
                        "raw_stdout": raw_out,
                        "normalized_stdout": norm_out,
                        "outputs": outputs,
                    }
                    observations.append(row)
                    per_phase[pname][eng] = {
                        "normalized_stdout": norm_out,
                        "outputs": outputs,
                    }
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)

        if args.controls_only:
            watch_controls[cid] = {
                pname: {"classic": per_phase[pname]["classic"], "native": per_phase[pname]["native"]}
                for pname in per_phase
            }
        else:
            expected_case = watch_controls.get(cid)
            if not expected_case:
                failures.append({"case": cid, "reason": "missing_control"})
                continue
            for pname, engines_data in per_phase.items():
                expected = expected_case.get(pname)
                if not expected:
                    failures.append({"case": cid, "phase": pname, "reason": "missing_phase_control"})
                    continue
                for sdk in ("classic", "native"):
                    if engines_data[sdk] != expected[sdk]:
                        failures.append({
                            "case": cid,
                            "phase": pname,
                            "engine": sdk,
                            "reason": "sdk_control_drift",
                            "expected": expected[sdk],
                            "actual": engines_data[sdk],
                        })
                if engines_data["home"] != engines_data["native"] and engines_data["home"] != engines_data["classic"]:
                    failures.append({
                        "case": cid,
                        "phase": pname,
                        "engine": "home",
                        "reason": "home_mismatch",
                        "classic": engines_data["classic"],
                        "native": engines_data["native"],
                        "home": engines_data["home"],
                    })

    if args.controls_only:
        controls["compilers"] = compilers
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "controls-only-watch" if args.controls_only else "watch",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"watch: observations={len(observations)} failures={len(failures)} passed={report['passed']}")
    if failures:
        print(json.dumps(failures[:5], indent=2))
        raise SystemExit(1)
    return report


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--home")
    parser.add_argument("--classic", required=True)
    parser.add_argument("--native", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--watch", action="store_true")
    parser.add_argument("--controls-only", action="store_true")
    args = parser.parse_args()
    if not args.controls_only and not args.home:
        parser.error("--home is required unless --controls-only is set")
    if args.home:
        args.home = os.path.abspath(args.home)
    args.classic = os.path.abspath(args.classic)
    args.native = os.path.abspath(args.native)
    if args.watch:
        run_watch(args)
    else:
        run_matrix(args)


if __name__ == "__main__":
    main()
