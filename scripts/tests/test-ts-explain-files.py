#!/usr/bin/env python3
"""Goal 24 differential matrix and watch runner for --explainFiles parity."""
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

CONTROL = Path(__file__).with_name("test-ts-explain-files-controls.json")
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


def filter_explain_output(norm_text: str) -> str:
    """Keep all project explainFiles/TSFILE/diagnostic lines, stripping external SDK lib.*.d.ts blocks."""
    out: list[str] = []
    skip_block = False
    for ln in norm_text.splitlines():
        if not ln.startswith(" "):
            if (ln.startswith("/") or ln.startswith("../../")) and ("lib." in ln or ln.endswith("/lib.d.ts")):
                skip_block = True
                continue
            skip_block = False
            out.append(ln)
        else:
            if not skip_block:
                out.append(ln)
    return "\n".join(out) + ("\n" if out else "")


def extract_watch_explain_lines(norm_text: str) -> list[str]:
    """Extract ordered TSFILE and explainFiles lines from the active watch cycle."""
    blocks: list[list[str]] = []
    cur: list[str] = []
    skip_lib = False
    for ln in norm_text.splitlines():
        if "Watching for file changes." in ln:
            if cur:
                blocks.append(cur)
                cur = []
            skip_lib = False
            continue
        if (
            not ln
            or "Starting compilation in watch mode" in ln
            or "File change detected" in ln
            or "Found " in ln
        ):
            skip_lib = False
            continue
        if not ln.startswith(" "):
            if (ln.startswith("/") or ln.startswith("../../")) and ("lib." in ln or ln.endswith("/lib.d.ts")):
                skip_lib = True
                continue
            skip_lib = False
            cur.append(ln)
        else:
            if not skip_lib:
                cur.append(ln)
    if cur:
        blocks.append(cur)
    if not blocks:
        return []
    for b in blocks:
        if any(x.startswith("TSFILE: ") for x in b):
            return b
    return blocks[0]


def collect_emitted_names(work_dir: Path) -> list[str]:
    names: list[str] = []
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.startswith("dist/") or "/dist/" in rel or rel.endswith(".tsbuildinfo"):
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


def cfg(extra: dict | None = None, include: list[str] | None = None, files: list[str] | None = None) -> str:
    co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        co.update(extra)
    obj: dict = {"compilerOptions": co}
    if files is not None:
        obj["files"] = files
    elif include is not None:
        obj["include"] = include
    return json.dumps(obj, indent=2) + "\n"


def solution_files() -> dict[str, str]:
    lib_co = {
        "target": "ES2022",
        "module": "ESNext",
        "strict": True,
        "composite": True,
        "rootDir": "src",
        "outDir": "dist",
        "explainFiles": True,
    }
    app_co = dict(lib_co)
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": lib_co, "include": ["src/**/*"]}, indent=2) + "\n",
        "lib/src/a.ts": "export function getA(): number {\n    return 1;\n}\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": app_co,
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/b.ts": "import { getA } from '../../lib/src/a';\nexport const b: number = getA() + 1;\n",
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(group: str, name: str, steps: list[dict], files: dict[str, str], is_json: bool = False) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
            "is_json": is_json,
        })

    # 1. Include pattern + single-quoted import (Matched BEFORE Imported)
    add("reasons", "include-and-single-quote-import", [{"args": ["--explainFiles", "--noEmit"]}], {
        "tsconfig.json": cfg(include=["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 2. Double-quoted import preserves double quotes in Imported via
    add("reasons", "double-quote-import", [{"args": ["--explainFiles", "--noEmit"]}], {
        "tsconfig.json": cfg(include=["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": 'import { a } from "./a";\nexport const b: number = a + 1;\n',
    })

    # 3. Explicit files list + transitive import
    add("reasons", "files-list-and-import", [{"args": ["--explainFiles", "--noEmit"]}], {
        "tsconfig.json": cfg(files=["src/entry.ts"]),
        "src/dep.ts": "export const d: number = 1;\n",
        "src/entry.ts": "import { d } from './dep';\nexport const e: number = d + 1;\n",
    })

    # 4. Default include pattern '**/*'
    add("reasons", "default-include-pattern", [{"args": ["--explainFiles", "--noEmit"]}], {
        "tsconfig.json": cfg(),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 5. Positional CLI root file + transitive import
    add("reasons", "cli-root-file", [{"args": ["--explainFiles", "--noEmit", "src/main.ts"]}], {
        "src/util.ts": "export const u: number = 1;\n",
        "src/main.ts": "import { u } from './util';\nexport const m: number = u + 1;\n",
    })

    # 6. Triple-slash reference path
    add("reasons", "reference-path", [{"args": ["--explainFiles", "--noEmit"]}], {
        "tsconfig.json": cfg(files=["src/main.ts"]),
        "src/helper.ts": "const h: number = 1;\n",
        "src/main.ts": '/// <reference path="./helper.ts" />\nconst m: number = 2;\n',
    })

    # 7. NodeNext ESM/CJS/MTS with package.json type: module (deterministic sorted order)
    add("node-format", "nodenext-esm-and-cjs", [{"args": ["--explainFiles", "--noEmit"]}], {
        "package.json": json.dumps({"name": "pkg", "type": "module"}, indent=2) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, include=["src/**/*"]),
        "src/esm.ts": "export const e: number = 1;\n",
        "src/cjs.cts": "export const c: number = 2;\n",
        "src/mjs.mts": "export const m: number = 3;\n",
    })

    # 8. NodeNext with package.json lacking type field -> CommonJS reason
    add("node-format", "nodenext-cjs-no-type", [{"args": ["--explainFiles", "--noEmit"]}], {
        "package.json": json.dumps({"name": "pkg"}, indent=2) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, include=["src/**/*"]),
        "src/index.ts": "export const x: number = 1;\n",
    })

    # 9. tsconfig.json explainFiles: true without CLI flag
    add("config", "tsconfig-explain-files-true", [{"args": ["--noEmit"]}], {
        "tsconfig.json": cfg({"explainFiles": True}, include=["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 10. CLI --explainFiles false overrides tsconfig.json explainFiles: true
    add("config", "cli-disable-explain-files", [{"args": ["--explainFiles", "false", "--noEmit"]}], {
        "tsconfig.json": cfg({"explainFiles": True}, include=["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 11. --showConfig includes explainFiles: true
    add("config", "show-config-explain-files", [{"args": ["--showConfig"]}], {
        "tsconfig.json": cfg({"explainFiles": True}, include=["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    }, is_json=True)

    # 12. Combined --explainFiles --listEmittedFiles --listFiles (TSFILE before explain, explain supersedes listFiles)
    add("ordering", "combined-emitted-list-explain", [{"args": ["--explainFiles", "--listEmittedFiles", "--listFiles"]}], {
        "tsconfig.json": cfg({"declaration": True}, include=["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 13. --explainFiles --listFilesOnly stops before emit and prints explainFiles
    add("ordering", "explain-with-list-files-only", [{"args": ["--explainFiles", "--listFilesOnly"]}], {
        "tsconfig.json": cfg(include=["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 14. Solution -b with explainFiles: true (cold build + warm up-to-date)
    add("build", "solution-explain-files", [
        {"args": ["-b"]},
        {"args": ["-b"]},
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/explain-files-and-emitted",
            "args": ["--watch", "--preserveWatchOutput", "--explainFiles", "--listEmittedFiles"],
            "files": {
                "tsconfig.json": cfg({"declaration": True}, include=["src/**/*"]),
                "src/a.ts": "export const a: number = 1;\n",
                "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-b", "edits": {"src/b.ts": "import { a } from './a';\nexport const b: number = a + 2;\n"}},
                {"name": "edit-a", "edits": {"src/a.ts": "export const a: number = 10;\n"}},
            ],
        },
        {
            "id": "watch/solution-explain-files",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-app", "edits": {"app/src/b.ts": "import { getA } from '../../lib/src/a';\nexport const b: number = getA() + 2;\n"}},
                {"name": "edit-lib-body", "edits": {"lib/src/a.ts": "export function getA(): number {\n    return 2;\n}\n"}},
            ],
        },
    ]


def compare_step(h_row: dict, c_row: dict, n_row: dict, is_json: bool) -> bool:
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
            if h_row["project_stdout"] == ref["project_stdout"]:
                return True
    return False


def compare_watch_phase(h_row: dict, c_row: dict, n_row: dict) -> bool:
    for ref in (c_row, n_row):
        if h_row["explain_lines"] == ref["explain_lines"] and h_row["emitted"] == ref["emitted"]:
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

    with tempfile.TemporaryDirectory(prefix="home-explain-files-") as tmp_root_str:
        work_root = Path(tmp_root_str)
        for case in matrix_cases():
            eng_steps: dict[str, list[dict]] = {}
            for eng, exe in engines:
                wd = work_root / f"{case['id'].replace('/', '__')}__{eng}"
                write_fixture(wd, case["files"])
                step_rows: list[dict] = []
                for s_idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        time.sleep(0.05)
                        apply_edits(wd, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=wd,
                        capture_output=True,
                        text=True,
                        timeout=60,
                    )
                    norm_out = normalize_output(proc.stdout, wd)
                    parsed_json = None
                    if case["is_json"] and proc.returncode == 0:
                        try:
                            parsed_json = json.loads(norm_out)
                        except Exception:
                            parsed_json = None
                    row = {
                        "case": case["id"],
                        "group": case["group"],
                        "step": s_idx,
                        "engine": eng,
                        "args": step["args"],
                        "exit": proc.returncode,
                        "normalized_stdout": norm_out,
                        "project_stdout": filter_explain_output(norm_out),
                        "parsed_json": parsed_json,
                        "normalized_stderr": normalize_output(proc.stderr, wd),
                        "emitted": collect_emitted_names(wd),
                    }
                    observations.append(row)
                    step_rows.append(row)
                eng_steps[eng] = step_rows

            if args.controls_only:
                controls.setdefault("matrix", {})[case["id"]] = {
                    "classic": eng_steps["classic"],
                    "native": eng_steps["native"],
                }
            else:
                for s_idx in range(len(case["steps"])):
                    c_row = eng_steps["classic"][s_idx]
                    n_row = eng_steps["native"][s_idx]
                    h_row = eng_steps["home"][s_idx]
                    if not compare_step(h_row, c_row, n_row, case["is_json"]):
                        failures.append({
                            "case": case["id"],
                            "step": s_idx,
                            "engine": "home",
                            "reason": "home_mismatch",
                            "classic": c_row,
                            "native": n_row,
                            "home": h_row,
                        })

    if args.controls_only:
        controls["compilers"] = compilers
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "controls-only-matrix" if args.controls_only else "matrix",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"matrix: observations={len(observations)} failures={len(failures)} passed={report['passed']}")
    if failures:
        print(json.dumps(failures[:3], indent=2))
        raise SystemExit(1)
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

    with tempfile.TemporaryDirectory(prefix="home-explain-files-watch-") as tmp_root_str:
        work_root = Path(tmp_root_str)
        for case in watch_cases():
            eng_phases: dict[str, list[dict]] = {}
            for eng, exe in engines:
                wd = work_root / f"{case['id'].replace('/', '__')}__{eng}"
                write_fixture(wd, case["files"])
                time.sleep(0.15)
                proc = subprocess.Popen(
                    [exe, *case["args"]],
                    cwd=wd,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                )
                rows: list[dict] = []
                try:
                    for p_idx, phase in enumerate(case["phases"]):
                        if p_idx == 0:
                            raw_out = wait_for_watch_cycle(proc)
                        else:
                            time.sleep(0.45)
                            drain_fd(proc.stdout.fileno(), 0.15)
                            apply_edits(wd, phase["edits"])
                            raw_out = wait_for_watch_cycle(proc)
                        norm_out = normalize_output(raw_out, wd)
                        row = {
                            "case": case["id"],
                            "phase": phase["name"],
                            "engine": eng,
                            "args": case["args"],
                            "normalized_stdout": norm_out,
                            "explain_lines": extract_watch_explain_lines(norm_out),
                            "emitted": collect_emitted_names(wd),
                        }
                        observations.append(row)
                        rows.append(row)
                finally:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except Exception:
                        proc.kill()
                eng_phases[eng] = rows

            if args.controls_only:
                controls.setdefault("watch", {})[case["id"]] = {
                    "classic": eng_phases["classic"],
                    "native": eng_phases["native"],
                }
            else:
                for p_idx, phase in enumerate(case["phases"]):
                    c_row = eng_phases["classic"][p_idx]
                    n_row = eng_phases["native"][p_idx]
                    h_row = eng_phases["home"][p_idx]
                    if not compare_watch_phase(h_row, c_row, n_row):
                        failures.append({
                            "case": case["id"],
                            "phase": phase["name"],
                            "engine": "home",
                            "reason": "home_mismatch",
                            "classic": c_row,
                            "native": n_row,
                            "home": h_row,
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
        print(json.dumps(failures[:3], indent=2))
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
