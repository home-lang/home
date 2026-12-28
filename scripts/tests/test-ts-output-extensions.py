#!/usr/bin/env python3
"""Goal 26 differential matrix and watch runner for .mts/.cts/.tsx output extension parity."""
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

CONTROL = Path(__file__).with_name("test-ts-output-extensions-controls.json")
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


def collect_emitted(work_dir: Path, include_maps: bool = True) -> dict[str, str]:
    emitted: dict[str, str] = {}
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.endswith(".tsbuildinfo"):
            continue
        if not include_maps and rel.endswith(".map"):
            continue
        if rel.startswith("dist/") or "/dist/" in rel:
            emitted[rel] = p.read_text(encoding="utf-8")
    return emitted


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


def solution_mts_files(with_maps: bool = False) -> dict[str, str]:
    lib_co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "Bundler",
        "strict": True,
        "composite": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if with_maps:
        lib_co["sourceMap"] = True
        lib_co["declarationMap"] = True
    app_co = dict(lib_co)
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": lib_co, "include": ["src/**/*"]}, indent=2) + "\n",
        "lib/src/u.mts": "export function getU(): number {\n    return 1;\n}\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": app_co,
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/main.mts": "import { getU } from '../../lib/src/u.mjs';\nexport const out: number = getU() + 1;\n",
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(
        group: str,
        name: str,
        steps: list[dict],
        files: dict[str, str],
        filter_explain: bool = False,
        compare_stdout_set: bool = False,
        include_maps: bool = True,
    ) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
            "filter_explain": filter_explain,
            "compare_stdout_set": compare_stdout_set,
            "include_maps": include_maps,
        })

    # 1. .mts -> .mjs, .mjs.map, .d.mts, .d.mts.map + --listEmittedFiles
    add("mts", "mjs-dmts-and-maps", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"declaration": True, "sourceMap": True, "declarationMap": True}, ["src/**/*"]),
        "src/m.mts": "export const m: number = 1;\n",
        "src/t.ts": "export const t: number = 2;\n",
    })

    # 2. .mts + .cts + .ts end-to-end with module: Preserve & rewriteRelativeImportExtensions
    add("cts", "cjs-dcts-preserve-module", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({
            "module": "Preserve",
            "moduleResolution": "Bundler",
            "declaration": True,
            "rewriteRelativeImportExtensions": True,
        }, ["src/**/*"]),
        "src/m.mts": "export const m: number = 1;\n",
        "src/c.cts": "const c = 2;\nexport = c;\n",
        "src/index.ts": (
            "import { m } from './m.mts';\n"
            "import c = require('./c.cts');\n"
            "export const total: number = m + c;\n"
        ),
    })

    # 3. .cts with sourceMap -> c.cjs (sourceMappingURL=c.cjs.map) + c.cjs.map (file: c.cjs) + c.d.cts
    add("cts", "cjs-source-map", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({
            "module": "Preserve",
            "moduleResolution": "Bundler",
            "declaration": True,
            "sourceMap": True,
        }, ["src/**/*"]),
        "src/c.cts": "const c = 2;\nexport = c;\n",
    }, include_maps=False)

    # 4. .tsx with jsx: preserve -> .jsx + .d.ts + rewriteRelativeImportExtensions
    add("tsx", "jsx-preserve-emits-jsx-and-dts", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({
            "jsx": "preserve",
            "declaration": True,
            "noCheck": True,
            "rewriteRelativeImportExtensions": True,
        }, ["src/**/*"]),
        "src/comp.tsx": "export function Comp() { return <div />; }\n",
        "src/app.ts": "import { Comp } from './comp.tsx';\nexport const label: string = typeof Comp;\n",
    })

    # 5. .tsx with jsx: preserve + sourceMap -> comp.jsx + comp.jsx.map (file: comp.jsx)
    add("tsx", "jsx-preserve-sourcemap", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"jsx": "preserve", "sourceMap": True, "noCheck": True}, ["src/**/*"]),
        "src/comp.tsx": "export const x: number = 1;\n",
    })

    # 6. .tsx with jsx: react-native -> .js (NOT .jsx!)
    add("tsx", "jsx-react-native-emits-js", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"jsx": "react-native", "declaration": True, "noCheck": True}, ["src/**/*"]),
        "src/comp.tsx": "export function Comp() { return <div />; }\n",
    })

    # 7. .tsx with jsx: react-jsx -> .js
    add("tsx", "jsx-react-jsx-emits-js", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"jsx": "react-jsx", "declaration": True, "noCheck": True}, ["src/**/*"]),
        "src/comp.tsx": "export const c: number = 1;\n",
    })

    # 8. allowJs: .mjs -> .mjs, .cjs -> .cjs, .jsx (jsx: preserve) -> .jsx
    add("allowjs", "mjs-cjs-jsx-preserve", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"allowJs": True, "jsx": "preserve", "noCheck": True}, ["src/**/*"]),
        "src/a.mjs": "export const a = 1;\n",
        "src/b.cjs": "module.exports = 2;\n",
        "src/c.jsx": "export const C = () => <div />;\n",
    })

    # 9. allowJs: .jsx with jsx: react-jsx -> .js
    add("allowjs", "jsx-react-emits-js", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"allowJs": True, "jsx": "react-jsx", "noCheck": True}, ["src/**/*"]),
        "src/c.jsx": "export const x = 1;\n",
    })

    # 10. CLI --jsx preserve overrides tsconfig jsx: react-jsx -> .jsx
    add("cli", "jsx-preserve-override", [{"args": ["--jsx", "preserve", "--noCheck", "--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"jsx": "react-jsx", "declaration": True}, ["src/**/*"]),
        "src/comp.tsx": "export function Comp() { return <div />; }\n",
    })

    # 11. --incremental cold + warm up-to-date with .mts (.mjs/.mjs.map/.d.mts/.d.mts.map)
    add("incremental", "mts-cold-warm", [
        {"args": ["--incremental", "--listEmittedFiles"]},
        {"args": ["--incremental", "--listEmittedFiles"]},
    ], {
        "tsconfig.json": cfg({"declaration": True, "sourceMap": True, "declarationMap": True}, ["src/**/*"]),
        "src/m.mts": "export const m: number = 1;\n",
    })

    # 12. Solution -b cold + warm + --clean with .mts + maps
    add("build", "solution-mts-build-warm-clean", [
        {"args": ["-b", "--listEmittedFiles"]},
        {"args": ["-b", "--listEmittedFiles"]},
        {"args": ["-b", "--clean"]},
    ], solution_mts_files(with_maps=True))

    # 13. Solution -b --explainFiles shows lib/dist/u.d.mts project reference redirect
    add("build", "solution-mts-explain-files", [
        {"args": ["-b", "--explainFiles"]},
    ], solution_mts_files(with_maps=False), filter_explain=True)

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/mts-cts-tsx-preserve",
            "args": ["--watch", "--preserveWatchOutput", "--listEmittedFiles"],
            "files": {
                "tsconfig.json": cfg({
                    "module": "Preserve",
                    "moduleResolution": "Bundler",
                    "jsx": "preserve",
                    "declaration": True,
                    "noCheck": True,
                    "rewriteRelativeImportExtensions": True,
                }, ["src/**/*"]),
                "src/m.mts": "export const m: number = 1;\n",
                "src/c.cts": "const c = 2;\nexport = c;\n",
                "src/comp.tsx": "export function Comp() { return <div />; }\n",
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-mts", "edits": {"src/m.mts": "export const m: number = 10;\n"}},
                {"name": "edit-tsx", "edits": {"src/comp.tsx": "export function Comp() { return <span />; }\n"}},
            ],
        },
        {
            "id": "watch/solution-mts-build",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_mts_files(with_maps=False),
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-app", "edits": {"app/src/main.mts": "import { getU } from '../../lib/src/u.mjs';\nexport const out: number = getU() + 2;\n"}},
                {"name": "edit-lib-body", "edits": {"lib/src/u.mts": "export function getU(): number {\n    return 2;\n}\n"}},
            ],
        },
    ]


def compare_step(h_row: dict, c_row: dict, n_row: dict) -> bool:
    for ref in (c_row, n_row):
        if h_row["exit"] != ref["exit"]:
            continue
        if h_row["normalized_stderr"] != ref["normalized_stderr"]:
            continue
        if h_row["project_stdout"] == ref["project_stdout"] and h_row["emitted"] == ref["emitted"]:
            return True
    return False


def compare_watch_phase(h_row: dict, c_row: dict, n_row: dict) -> bool:
    for ref in (c_row, n_row):
        if h_row["has_errors"] == ref["has_errors"] and h_row["emitted"] == ref["emitted"]:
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
        by_step: dict[int, dict[str, dict]] = {}
        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g26-{case['name']}-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                for step_idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        apply_edits(work_dir, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=work_dir,
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    norm_out = normalize_output(proc.stdout, work_dir)
                    norm_err = normalize_output(proc.stderr, work_dir)
                    proj_out = filter_explain_output(norm_out) if case["filter_explain"] else norm_out
                    emitted = collect_emitted(work_dir, include_maps=case["include_maps"])
                    row = {
                        "case": case_id,
                        "group": case["group"],
                        "step": step_idx,
                        "engine": eng_name,
                        "args": step["args"],
                        "exit": proc.returncode,
                        "normalized_stdout": norm_out,
                        "project_stdout": proj_out,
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
                controls.setdefault("matrix", {})[key] = {
                    "classic_exit": c_row["exit"],
                    "native_exit": n_row["exit"],
                    "sdk_agrees_exactly": (
                        c_row["exit"] == n_row["exit"]
                        and c_row["normalized_stderr"] == n_row["normalized_stderr"]
                        and c_row["project_stdout"] == n_row["project_stdout"]
                        and c_row["emitted"] == n_row["emitted"]
                    ),
                }
            else:
                h_row = step_rows["home"]
                if not compare_step(h_row, c_row, n_row):
                    failures.append({
                        "case": case_id,
                        "step": step_idx,
                        "home": {
                            "exit": h_row["exit"],
                            "stdout": h_row["project_stdout"],
                            "stderr": h_row["normalized_stderr"],
                            "emitted": h_row["emitted"],
                        },
                        "classic": {
                            "exit": c_row["exit"],
                            "stdout": c_row["project_stdout"],
                            "stderr": c_row["normalized_stderr"],
                            "emitted": c_row["emitted"],
                        },
                        "native": {
                            "exit": n_row["exit"],
                            "stdout": n_row["project_stdout"],
                            "stderr": n_row["normalized_stderr"],
                            "emitted": n_row["emitted"],
                        },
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
    print(f"output-ext matrix: {len(observations)} observations, {len(failures)} failures")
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
            with tempfile.TemporaryDirectory(prefix=f"g26-w-{eng_name}-") as td:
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
                        emitted = collect_emitted(work_dir)
                        row = {
                            "case": case_id,
                            "phase": phase["name"],
                            "engine": eng_name,
                            "args": case["args"],
                            "normalized_stdout": norm_out,
                            "has_errors": has_errors,
                            "emitted": emitted,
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
                        and c_row["emitted"] == n_row["emitted"]
                    ),
                }
            else:
                h_row = prows["home"]
                if not compare_watch_phase(h_row, c_row, n_row):
                    failures.append({
                        "case": case_id,
                        "phase": pname,
                        "home": {"has_errors": h_row["has_errors"], "emitted": h_row["emitted"], "stdout": h_row["normalized_stdout"]},
                        "classic": {"has_errors": c_row["has_errors"], "emitted": c_row["emitted"]},
                        "native": {"has_errors": n_row["has_errors"], "emitted": n_row["emitted"]},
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
    print(f"output-ext watch: {len(observations)} observations, {len(failures)} failures")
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
