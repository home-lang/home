#!/usr/bin/env python3
"""Goal 27 differential matrix and watch runner for --traceResolution parity."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import select
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import tempfile
import time
from pathlib import Path

CONTROL = Path(__file__).with_name("test-ts-trace-resolution-controls.json")
WATCH_TS_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\s*-\s*", re.MULTILINE)
BUILD_TS_RE = re.compile(r"^\[\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\]\s*", re.MULTILINE)


def sha256_file(path: Path | str) -> str:
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def compiler_info(path: str) -> dict:
    p = Path(path).resolve()
    proc = _run_process_group([str(p), "--version"], capture_output=True, text=True, timeout=30)
    info = {
        "path": str(p),
        "sha256": sha256_file(p),
        "version": proc.stdout,
    }
    impl = p.parent.parent / "lib/_tsc.js"
    if impl.exists():
        info["implementation_sha256"] = sha256_file(impl)
    return info


def normalize_output(text: str, work_dir: Path) -> str:
    s = text.replace("\r\n", "\n")
    wd = str(work_dir.resolve())
    real_wd = os.path.realpath(wd)
    for prefix in sorted({wd, real_wd}, key=len, reverse=True):
        s = s.replace(prefix + "/", "<ROOT>/").replace(prefix, "<ROOT>")
    s = WATCH_TS_RE.sub("", s)
    s = BUILD_TS_RE.sub("", s)
    return s.replace("\x1bc", "")


def extract_trace_blocks(norm_text: str) -> list[dict]:
    """Extract ordered project module-resolution trace blocks (skipping SDK @typescript/lib-* lookups)."""
    blocks: list[dict] = []
    cur: dict | None = None
    skip = False
    for ln in norm_text.splitlines():
        if ln.startswith("======== Resolving module '"):
            if "@typescript/lib-" in ln or "__lib_node_modules_lookup_" in ln:
                cur = None
                skip = True
                continue
            skip = False
            cur = {
                "start": ln,
                "kind": None,
                "milestones": [],
                "end": None,
            }
            continue
        if skip:
            if ln.startswith("======== Module name '"):
                skip = False
            continue
        if cur is None:
            continue
        if (
            ln.startswith("Explicitly specified module resolution kind:")
            or ln.startswith("Module resolution kind is not specified, using ")
        ):
            if cur["kind"] is None:
                cur["kind"] = ln
        elif (
            ln.startswith("File name '") and "extension - stripping it." in ln
            or ln.startswith("'paths' option is specified,")
            or ln.startswith("Module name '") and ", matched pattern '" in ln
            or ln.startswith("Trying substitution '")
            or ln.startswith("'package.json' has 'types' field '")
        ):
            cur["milestones"].append(ln)
        elif ln.startswith("======== Module name '"):
            cur["end"] = ln
            blocks.append(cur)
            cur = None
    return blocks


def dedupe_blocks(blocks: list[dict]) -> list[dict]:
    """Deduplicate identical repeated trace blocks within one cycle (TSgo traces each pass)."""
    seen: list[dict] = []
    for b in blocks:
        if b not in seen:
            seen.append(b)
    return seen


def extract_diagnostics(norm_text: str) -> list[str]:
    return [ln for ln in norm_text.splitlines() if ": error TS" in ln or ln.startswith("error TS")]


def extract_project_list_files(norm_text: str) -> list[str]:
    return [ln for ln in norm_text.splitlines() if ln.startswith("<ROOT>/src/")]


def collect_emitted_names(work_dir: Path) -> list[str]:
    names: list[str] = []
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.startswith("dist/") or "/dist/" in rel:
            names.append(rel)
    return names


def write_fixture(work_dir: Path, files: dict[str, str]) -> None:
    if work_dir.exists():
        shutil.rmtree(work_dir)
    work_dir.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        p = work_dir / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content.encode("utf-8"))


def apply_edits(work_dir: Path, edits: dict[str, str | None]) -> None:
    for rel, content in edits.items():
        p = work_dir / rel
        if content is None:
            if p.exists():
                p.unlink()
            continue
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content.encode("utf-8"))


def cfg(extra: dict | None = None, include: list[str] | None = None) -> str:
    co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "Bundler",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        co.update(extra)
    obj: dict = {"compilerOptions": co}
    if include is not None:
        obj["include"] = include
    return json.dumps(obj, indent=2) + "\n"


def solution_files(app_trace: bool = False) -> dict[str, str]:
    lib_co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "Bundler",
        "strict": True,
        "composite": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    app_co = dict(lib_co)
    if app_trace:
        app_co["traceResolution"] = True
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": lib_co, "include": ["src/**/*"]}, indent=2) + "\n",
        "lib/src/a.ts": "export function getA(): number {\n    return 1;\n}\n",
        "lib/src/c.ts": "export function getC(): number {\n    return 2;\n}\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": app_co,
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/b.ts": "import { getA } from '../../lib/src/a';\nexport const b: number = getA() + 1;\n",
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(group: str, name: str, steps: list[dict], files: dict[str, str], is_json: bool = False, check_list_order: bool = False) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
            "is_json": is_json,
            "check_list_order": check_list_order,
        })

    # 1. Relative TS import
    add("resolve", "relative-ts", [{"args": ["--traceResolution", "--noEmit"]}], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 2. NodeNext .js -> .ts extension stripping
    add("resolve", "nodenext-js-remap", [{"args": ["--traceResolution", "--noEmit"]}], {
        "package.json": json.dumps({"name": "pkg", "type": "module"}, indent=2) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a.js';\nexport const b: number = a + 1;\n",
    })

    # 3. paths without baseUrl resolves cleanly under tsconfig dir (no TS6059)
    add("resolve", "paths-without-baseurl", [{"args": ["--traceResolution", "--noEmit"]}], {
        "tsconfig.json": cfg({"paths": {"@lib/*": ["./src/lib/*"]}}, ["src/**/*"]),
        "src/lib/a.ts": "export const a: number = 1;\n",
        "src/main.ts": "import { a } from '@lib/a';\nexport const b: number = a + 1;\n",
    })

    # 4. Multi-target paths fallback
    add("resolve", "paths-multi-target-fallback", [{"args": ["--traceResolution", "--noEmit"]}], {
        "tsconfig.json": cfg({"paths": {"@lib/*": ["./src/nope/*", "./src/lib/*"]}}, ["src/**/*"]),
        "src/lib/a.ts": "export const a: number = 1;\n",
        "src/main.ts": "import { a } from '@lib/a';\nexport const b: number = a + 1;\n",
    })

    # 5. node_modules package with package.json types + Package ID
    add("resolve", "node-modules-package-types", [{"args": ["--traceResolution", "--noEmit"]}], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "node_modules/my-pkg/package.json": json.dumps({"name": "my-pkg", "version": "1.0.0", "types": "./index.d.ts"}, indent=2) + "\n",
        "node_modules/my-pkg/index.d.ts": "export declare const x: number;\n",
        "src/main.ts": "import { x } from 'my-pkg';\nexport const y: number = x + 1;\n",
    })

    # 6. Missing module traces failure banner and emits TS2307
    add("resolve", "missing-module", [{"args": ["--traceResolution", "--noEmit"]}], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/main.ts": "import { nope } from './missing';\nexport const y = nope;\n",
    })

    # 7. Positional CLI root file without tsconfig
    add("resolve", "positional-cli-file", [{"args": ["--traceResolution", "--noEmit", "--module", "ESNext", "--moduleResolution", "Bundler", "src/b.ts"]}], {
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 8. tsconfig.json traceResolution: true without CLI flag
    add("config", "tsconfig-trace-true", [{"args": ["--noEmit"]}], {
        "tsconfig.json": cfg({"traceResolution": True}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 9. CLI --traceResolution false overrides tsconfig traceResolution: true
    add("config", "cli-disable-trace", [{"args": ["--traceResolution", "false", "--noEmit"]}], {
        "tsconfig.json": cfg({"traceResolution": True}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 10. --showConfig includes traceResolution: true
    add("config", "show-config", [{"args": ["--showConfig"]}], {
        "tsconfig.json": cfg({"traceResolution": True}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    }, is_json=True)

    # 11. --traceResolution --listFilesOnly stops before emit and traces before file list
    add("ordering", "trace-with-list-files-only", [{"args": ["--traceResolution", "--listFilesOnly"]}], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    }, check_list_order=True)

    # 12. Solution -b --traceResolution cold + warm (warm skips traces)
    add("build", "solution-cli-trace-cold-and-warm", [
        {"args": ["-b", "--traceResolution"]},
        {"args": ["-b", "--traceResolution"]},
    ], solution_files(app_trace=False))

    # 13. Solution with app traceResolution: true -> CLI -b --traceResolution false disables, -b --force traces
    add("build", "solution-config-trace-and-cli-disable", [
        {"args": ["-b", "--traceResolution", "false"]},
        {"args": ["-b", "--force"]},
    ], solution_files(app_trace=True))

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/trace-resolution-rebuild",
            "args": ["--watch", "--preserveWatchOutput", "--traceResolution"],
            "files": {
                "tsconfig.json": cfg({}, ["src/**/*"]),
                "src/a.ts": "export const a: number = 1;\n",
                "src/c.ts": "export const c: number = 2;\n",
                "src/b.ts": "import { a } from './a';\nexport const b: number = a;\n",
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "add-import-c", "edits": {"src/b.ts": "import { a } from './a';\nimport { c } from './c';\nexport const b: number = a + c;\n"}},
                {"name": "add-missing", "edits": {"src/b.ts": "import { a } from './a';\nimport { nope } from './missing';\nexport const b: number = a + nope;\n"}},
            ],
        },
        {
            "id": "watch/solution-build-trace",
            "args": ["-b", "--watch", "--preserveWatchOutput", "--traceResolution"],
            "files": solution_files(app_trace=False),
            "phases": [
                {"name": "initial", "edits": {}},
                {
                    "name": "edit-app-add-c",
                    "edits": {
                        "app/src/b.ts": (
                            "import { getA } from '../../lib/src/a';\n"
                            "import { getC } from '../../lib/src/c';\n"
                            "export const b: number = getA() + getC();\n"
                        ),
                    },
                },
                {
                    "name": "edit-lib-body",
                    "edits": {
                        "lib/src/a.ts": "export function getA(): number {\n    return 2;\n}\n",
                    },
                },
            ],
        },
    ]


def compare_step(h_row: dict, c_row: dict, n_row: dict, is_json: bool, check_list_order: bool) -> bool:
    for ref in (c_row, n_row):
        if h_row["exit"] != ref["exit"]:
            continue
        if h_row["normalized_stderr"] != ref["normalized_stderr"]:
            continue
        if h_row["emitted"] != ref["emitted"]:
            continue
        if is_json:
            if h_row["parsed_json"] is not None and h_row["parsed_json"] == ref["parsed_json"]:
                return True
        else:
            if (
                h_row["trace_blocks"] == ref["trace_blocks"]
                and h_row["diagnostics"] == ref["diagnostics"]
                and (not check_list_order or (h_row["list_files"] == ref["list_files"] and h_row["trace_before_list"] == ref["trace_before_list"]))
            ):
                return True
    return False


def compare_watch_phase(h_row: dict, c_row: dict, n_row: dict) -> bool:
    for ref in (c_row, n_row):
        if (
            h_row["has_errors"] == ref["has_errors"]
            and h_row["trace_blocks"] == ref["trace_blocks"]
            and h_row["diagnostics"] == ref["diagnostics"]
        ):
            return True
    return False


def drain_fd(fd: int, seconds: float) -> str:
    end = time.monotonic() + seconds
    chunks: list[bytes] = []
    while True:
        rem = end - time.monotonic()
        if rem <= 0:
            break
        r, _, _ = select.select([fd], [], [], min(rem, 0.05))
        if not r:
            continue
        data = os.read(fd, 65536)
        if not data:
            break
        chunks.append(data)
    return b"".join(chunks).decode("utf-8", errors="replace")


def wait_for_watch_cycle(proc: subprocess.Popen, timeout: float = 25.0) -> str:
    assert proc.stdout is not None
    fd = proc.stdout.fileno()
    buf = ""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buf += chunk.decode("utf-8", errors="replace")
            if "Watching for file changes." in buf:
                buf += drain_fd(fd, 0.25)
                return buf
    return buf


def load_controls() -> dict:
    if CONTROL.exists():
        return json.loads(CONTROL.read_text(encoding="utf-8"))
    return {}


def run_matrix(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in matrix_cases():
        case_id = case["id"]
        is_json = case["is_json"]
        check_list_order = case["check_list_order"]
        by_step: dict[int, dict[str, dict]] = {}
        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g27-{case['name']}-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                for step_idx, step in enumerate(case["steps"]):
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=work_dir,
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    norm_out = normalize_output(proc.stdout, work_dir)
                    norm_err = normalize_output(proc.stderr, work_dir)
                    parsed_json = None
                    if is_json and proc.returncode == 0:
                        try:
                            parsed_json = json.loads(norm_out)
                        except json.JSONDecodeError:
                            parsed_json = None
                    trace_blocks = dedupe_blocks(extract_trace_blocks(norm_out))
                    diagnostics = extract_diagnostics(norm_out)
                    list_files = extract_project_list_files(norm_out)
                    lines = norm_out.splitlines()
                    trace_idx = [i for i, ln in enumerate(lines) if ln.startswith("======== Resolving module '") and "@typescript/lib-" not in ln]
                    list_idx = [i for i, ln in enumerate(lines) if ln.startswith("<ROOT>/src/")]
                    trace_before_list = bool(trace_idx and list_idx and max(trace_idx) < min(list_idx))
                    emitted = collect_emitted_names(work_dir)
                    row = {
                        "case": case_id,
                        "group": case["group"],
                        "step": step_idx,
                        "engine": eng_name,
                        "args": step["args"],
                        "exit": proc.returncode,
                        "trace_blocks": trace_blocks,
                        "diagnostics": diagnostics,
                        "list_files": list_files,
                        "trace_before_list": trace_before_list,
                        "parsed_json": parsed_json,
                        "normalized_stderr": norm_err,
                        "emitted": emitted,
                    }
                    observations.append(row)
                    by_step.setdefault(step_idx, {})[eng_name] = row

        for step_idx, step_rows in sorted(by_step.items()):
            c_row = step_rows["classic"]
            n_row = step_rows["native"]
            key = f"{case_id}#{step_idx}"
            if args.controls_only:
                same_exit = c_row["exit"] == n_row["exit"]
                same_err = c_row["normalized_stderr"] == n_row["normalized_stderr"]
                same_body = (
                    c_row["parsed_json"] == n_row["parsed_json"]
                    if is_json
                    else (
                        c_row["trace_blocks"] == n_row["trace_blocks"]
                        and c_row["diagnostics"] == n_row["diagnostics"]
                        and c_row["emitted"] == n_row["emitted"]
                    )
                )
                controls.setdefault("matrix", {})[key] = {
                    "classic_exit": c_row["exit"],
                    "native_exit": n_row["exit"],
                    "sdk_agrees_exactly": same_exit and same_err and same_body,
                }
            else:
                h_row = step_rows["home"]
                if not compare_step(h_row, c_row, n_row, is_json, check_list_order):
                    failures.append({
                        "case": case_id,
                        "step": step_idx,
                        "home": {k: h_row[k] for k in ("exit", "trace_blocks", "diagnostics", "list_files", "trace_before_list", "emitted", "parsed_json")},
                        "classic": {k: c_row[k] for k in ("exit", "trace_blocks", "diagnostics", "list_files", "trace_before_list", "emitted", "parsed_json")},
                        "native": {k: n_row[k] for k in ("exit", "trace_blocks", "diagnostics", "list_files", "trace_before_list", "emitted", "parsed_json")},
                    })

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    report = {
        "mode": "matrix",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"trace-resolution matrix: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
    return report


def run_watch(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in watch_cases():
        case_id = case["id"]
        by_phase: dict[str, dict[str, dict]] = {}
        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g27-w-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                proc = subprocess.Popen(
                    [exe, *case["args"]],
                    cwd=work_dir,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                )
                try:
                    for phase in case["phases"]:
                        if phase["edits"]:
                            time.sleep(0.35)
                            apply_edits(work_dir, phase["edits"])
                        raw_out = wait_for_watch_cycle(proc, timeout=25.0)
                        norm_out = normalize_output(raw_out, work_dir)
                        has_errors = "Found 0 errors." not in norm_out
                        trace_blocks = dedupe_blocks(extract_trace_blocks(norm_out))
                        diagnostics = extract_diagnostics(norm_out)
                        row = {
                            "case": case_id,
                            "phase": phase["name"],
                            "engine": eng_name,
                            "args": case["args"],
                            "has_errors": has_errors,
                            "trace_blocks": trace_blocks,
                            "diagnostics": diagnostics,
                        }
                        observations.append(row)
                        by_phase.setdefault(phase["name"], {})[eng_name] = row
                finally:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=5)

        for phase in case["phases"]:
            pname = phase["name"]
            prows = by_phase[pname]
            c_row = prows["classic"]
            n_row = prows["native"]
            key = f"{case_id}#{pname}"
            if args.controls_only:
                controls.setdefault("watch", {})[key] = {
                    "classic_has_errors": c_row["has_errors"],
                    "native_has_errors": n_row["has_errors"],
                    "sdk_agrees_exactly": (
                        c_row["has_errors"] == n_row["has_errors"]
                        and c_row["trace_blocks"] == n_row["trace_blocks"]
                        and c_row["diagnostics"] == n_row["diagnostics"]
                    ),
                }
            else:
                h_row = prows["home"]
                if not compare_watch_phase(h_row, c_row, n_row):
                    failures.append({
                        "case": case_id,
                        "phase": pname,
                        "home": {k: h_row[k] for k in ("has_errors", "trace_blocks", "diagnostics")},
                        "classic": {k: c_row[k] for k in ("has_errors", "trace_blocks", "diagnostics")},
                        "native": {k: n_row[k] for k in ("has_errors", "trace_blocks", "diagnostics")},
                    })

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    report = {
        "mode": "watch",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"trace-resolution watch: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
    return report


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["matrix", "watch"], required=True)
    ap.add_argument("--output", required=True)
    ap.add_argument("--home", default=str(Path("zig-out/bin/home-tsc").resolve()))
    ap.add_argument("--classic", default="/opt/homebrew/lib/node_modules/typescript/bin/tsc")
    ap.add_argument("--native", default="/Users/glennmichaeltorregosa/.bun/install/cache/@typescript/typescript-darwin-arm64@7.0.2@@@1/lib/tsc")
    ap.add_argument("--controls-only", action="store_true")
    args = ap.parse_args()
    report = run_matrix(args) if args.mode == "matrix" else run_watch(args)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
