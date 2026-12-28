#!/usr/bin/env python3
"""Goal 23 differential matrix and watch runner for --listFiles, --listFilesOnly, and --listEmittedFiles."""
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

CONTROL = Path(__file__).with_name("test-ts-list-files-controls.json")
WATCH_TS_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\s*-\s*", re.MULTILINE)
BUILD_TS_RE = re.compile(r"^\[\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\]\s*", re.MULTILINE)
EXTERNAL_LIB_LINE_RE = re.compile(r"^/.*lib(?:\.[a-z0-9.]+)?\.d\.ts$")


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


def filter_project_output(norm_text: str) -> str:
    """Keep all diagnostics, TSFILE lines, and <ROOT> file list lines, stripping external SDK lib.*.d.ts paths."""
    kept: list[str] = []
    for ln in norm_text.splitlines():
        if EXTERNAL_LIB_LINE_RE.match(ln):
            continue
        kept.append(ln)
    return "\n".join(kept) + ("\n" if kept else "")


def extract_watch_listing_lines(norm_text: str) -> list[str]:
    """Extract ordered TSFILE: and <ROOT>/... listing lines from a watch cycle, deduplicating macOS FSEvents double-fires."""
    blocks: list[list[str]] = []
    cur: list[str] = []
    for ln in norm_text.splitlines():
        if EXTERNAL_LIB_LINE_RE.match(ln):
            continue
        if ln.startswith("TSFILE: <ROOT>/") or ln.startswith("<ROOT>/"):
            cur.append(ln)
        elif "Watching for file changes." in ln:
            if cur:
                blocks.append(cur)
                cur = []
    if cur:
        blocks.append(cur)
    if not blocks:
        return []
    # Prefer the first block that emitted TSFILE lines (ignores immediate no-op FSEvents echo on native).
    for b in blocks:
        if any(x.startswith("TSFILE: ") for x in b):
            return b
    return blocks[-1]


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


def cfg(extra: dict | None = None, no_lib: bool = False) -> str:
    co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if no_lib:
        co["noLib"] = True
    if extra:
        co.update(extra)
    return json.dumps({"compilerOptions": co, "include": ["src/**/*"]}, indent=2) + "\n"


def solution_files() -> dict[str, str]:
    lib_co = {
        "target": "ES2022",
        "module": "ESNext",
        "strict": True,
        "composite": True,
        "rootDir": "src",
        "outDir": "dist",
        "listEmittedFiles": True,
        "listFiles": True,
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

    def add(group: str, name: str, steps: list[dict], files: dict[str, str]) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
        })

    # 1. --listFiles with noLib: true (exact full stdout including TS2318 + sorted paths)
    add("list-files", "basic-nolib", [{"args": ["--listFiles"]}], {
        "tsconfig.json": cfg(no_lib=True),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 2. Reverse-alphabetical dependency: src/a.ts imports src/z.ts -> topological TSFILE + listFiles order
    add("list-files", "topological-reverse-alpha", [{"args": ["--listFiles", "--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"declaration": True}),
        "src/z.ts": "export const z: number = 1;\n",
        "src/a.ts": "import { z } from './z';\nexport const a: number = z + 1;\n",
    })

    # 3. --listFilesOnly clean project (no emit, exit 0)
    add("list-files", "list-files-only-clean", [{"args": ["--listFilesOnly"]}], {
        "tsconfig.json": cfg(),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 4. --listFilesOnly suppresses semantic type errors (exit 0, no emit)
    add("list-files", "list-files-only-type-error", [{"args": ["--listFilesOnly"]}], {
        "tsconfig.json": cfg(),
        "src/a.ts": "export const a: number = 'oops';\n",
    })

    # 5. CLI --listFiles false --listEmittedFiles false overrides tsconfig true
    add("list-files", "cli-disable-config", [{"args": ["--listFiles", "false", "--listEmittedFiles", "false"]}], {
        "tsconfig.json": cfg({"listFiles": True, "listEmittedFiles": True}),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 6. --listEmittedFiles with sourceMap + declaration + declarationMap
    add("list-emitted", "full-with-maps", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"sourceMap": True, "declaration": True, "declarationMap": True}),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 7. --listEmittedFiles with inlineSourceMap + declaration
    add("list-emitted", "inline-source-map", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"inlineSourceMap": True, "declaration": True}),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 8. --listEmittedFiles with emitDeclarationOnly + declarationMap
    add("list-emitted", "emit-declaration-only", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"emitDeclarationOnly": True, "declaration": True, "declarationMap": True}),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 9. --listEmittedFiles --noEmit -> zero TSFILE lines, zero emitted files
    add("list-emitted", "no-emit", [{"args": ["--listEmittedFiles", "--noEmit"]}], {
        "tsconfig.json": cfg(),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 10. --listEmittedFiles --noEmitOnError with type error -> exit 1, zero TSFILE lines
    add("list-emitted", "no-emit-on-error", [{"args": ["--listEmittedFiles", "--noEmitOnError", "--pretty", "false"]}], {
        "tsconfig.json": cfg(),
        "src/a.ts": "export const a: number = 'oops';\n",
    })

    # 11. Incremental lifecycle: cold -> warm no-op -> single-file edit (3 steps)
    add("list-emitted", "incremental-lifecycle", [
        {"args": ["--listEmittedFiles"]},
        {"args": ["--listEmittedFiles"]},
        {"args": ["--listEmittedFiles"], "edits": {"src/b.ts": "import { a } from './a';\nexport const b: number = a + 2;\n"}},
    ], {
        "tsconfig.json": cfg({"incremental": True, "declaration": True}),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    })

    # 12. -b --listEmittedFiles --listFiles on composite project
    add("build", "cli-list-emitted-and-list-files", [{"args": ["-b", "--listEmittedFiles", "--listFiles"]}], {
        "tsconfig.json": cfg({"composite": True}),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 13. -b --listFilesOnly rejected with TS5094
    add("build", "cli-list-files-only-rejected", [{"args": ["-b", "--listFilesOnly"]}], {
        "tsconfig.json": cfg({"composite": True}),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 14. Solution -b with config listEmittedFiles + listFiles: cold build then warm no-op (2 steps)
    add("build", "solution-config-list-opts", [
        {"args": ["-b"]},
        {"args": ["-b"]},
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/list-files-and-emitted",
            "args": ["--watch", "--preserveWatchOutput", "--listFiles", "--listEmittedFiles"],
            "files": {
                "tsconfig.json": cfg({"declaration": True}),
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
            "id": "watch/solution-list-emitted",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-app", "edits": {"app/src/b.ts": "import { getA } from '../../lib/src/a';\nexport const b: number = getA() + 2;\n"}},
                {"name": "edit-lib-body", "edits": {"lib/src/a.ts": "export function getA(): number {\n    return 2;\n}\n"}},
            ],
        },
    ]


def compare_step(h_row: dict, c_row: dict, n_row: dict) -> bool:
    for ref in (c_row, n_row):
        if h_row["exit"] != ref["exit"]:
            continue
        if h_row["normalized_stderr"] != ref["normalized_stderr"]:
            continue
        if h_row["project_stdout"] != ref["project_stdout"]:
            continue
        if h_row["emitted"] != ref["emitted"]:
            continue
        return True
    return False


def compare_watch_phase(h_row: dict, c_row: dict, n_row: dict) -> bool:
    for ref in (c_row, n_row):
        if h_row["listing_lines"] == ref["listing_lines"] and h_row["emitted"] == ref["emitted"]:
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

    with tempfile.TemporaryDirectory(prefix="home-list-files-") as tmp_root_str:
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
                    row = {
                        "case": case["id"],
                        "group": case["group"],
                        "step": s_idx,
                        "engine": eng,
                        "args": step["args"],
                        "exit": proc.returncode,
                        "normalized_stdout": norm_out,
                        "project_stdout": filter_project_output(norm_out),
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
                    if not compare_step(h_row, c_row, n_row):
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

    with tempfile.TemporaryDirectory(prefix="home-list-files-watch-") as tmp_root_str:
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
                            "listing_lines": extract_watch_listing_lines(norm_out),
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
