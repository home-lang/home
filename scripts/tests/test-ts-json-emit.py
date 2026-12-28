#!/usr/bin/env python3
"""Goal 30 differential matrix and watch runner for resolveJsonModule .json emit parity."""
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

CONTROL = Path(__file__).with_name("test-ts-json-emit-controls.json")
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


def extract_diagnostics(norm_text: str) -> list[str]:
    return [ln for ln in norm_text.splitlines() if ": error TS" in ln or ln.startswith("error TS")]


def extract_tsfiles(norm_text: str) -> list[str]:
    return sorted(ln for ln in norm_text.splitlines() if ln.startswith("TSFILE: "))


def collect_outputs(work_dir: Path, include_src_js: bool = False) -> dict:
    emitted: list[str] = []
    json_files: dict[str, str] = {}
    dts_files: dict[str, str] = {}
    js_files: dict[str, str] = {}
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        in_dist = rel.startswith("dist/") or "/dist/" in rel
        in_src_out = include_src_js and rel.startswith("src/") and rel.endswith((".js", ".mjs", ".cjs", ".d.ts", ".map"))
        if not (in_dist or in_src_out):
            continue
        emitted.append(rel)
        text = p.read_bytes().decode("utf-8", errors="replace")
        if rel.endswith(".json"):
            json_files[rel] = text
        elif rel.endswith((".d.ts", ".d.mts", ".d.cts")):
            dts_files[rel] = text
        elif rel.endswith((".js", ".mjs", ".cjs")):
            js_files[rel] = text
    return {
        "emitted": emitted,
        "json_files": json_files,
        "dts_files": dts_files,
        "js_files": js_files,
    }


def run_node_check(work_dir: Path, script: str | None) -> dict | None:
    if not script:
        return None
    proc = _run_process_group(
        ["node", "--input-type=module", "-e", script],
        cwd=work_dir,
        capture_output=True,
        text=True,
        timeout=20,
    )
    return {
        "exit": proc.returncode,
        "stdout": proc.stdout.strip(),
        "stderr": proc.stderr.strip(),
    }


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
        "resolveJsonModule": True,
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        for k, v in extra.items():
            if v is None:
                co.pop(k, None)
            else:
                co[k] = v
    obj: dict = {"compilerOptions": co}
    if include is not None:
        obj["include"] = include
    return json.dumps(obj, indent=2) + "\n"


def solution_files() -> dict[str, str]:
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": cfg({"composite": True}, ["src/**/*", "src/**/*.json"]),
        "lib/src/config.json": '{"port": 8080}\n',
        "lib/src/index.ts": "import c from './config.json';\nexport const port: number = c.port;\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "resolveJsonModule": True,
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/main.ts": "import { port } from '../../lib/src/index';\nexport const url: string = 'http://localhost:' + String(port);\n",
    }


SAMPLE_MULTILINE_JSON = json.dumps({
    "name": "demo",
    "version": 2,
    "enabled": True,
    "empty": None,
    "items": [1, "two", {"nested": False}],
}, indent=2) + "\n"


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(
        group: str,
        name: str,
        steps: list[dict],
        files: dict[str, str],
        include_src_js: bool = False,
        compare_js_exact: bool = True,
    ) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
            "include_src_js": include_src_js,
            "compare_js_exact": compare_js_exact,
        })

    # 1. Multiline JSON to outDir + --listEmittedFiles
    add("basic", "outdir-multiline-json", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/data.json": SAMPLE_MULTILINE_JSON,
        "src/main.ts": "import data from './data.json';\nexport const name: string = data.name;\nexport const ver: number = data.version;\n",
    })

    # 2. Without outDir, .json is NOT overwritten and NOT emitted as .js
    add("basic", "no-outdir-skips-overwrite", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"outDir": None, "rootDir": None}, ["src/**/*"]),
        "src/data.json": '{"k": 1}\n',
        "src/main.ts": "import data from './data.json';\nexport const k: number = data.k;\n",
    }, include_src_js=True)

    # 3. Unimported .json in include directory is not emitted
    add("basic", "unimported-json-skipped", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/unused.json": '{"u": true}\n',
        "src/main.ts": "export const x: number = 1;\n",
    })

    # 4. declaration + sourceMap + declarationMap -> .json has no .d.ts and no .map
    add("emit", "declaration-and-sourcemaps", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"declaration": True, "sourceMap": True, "declarationMap": True}, ["src/**/*"]),
        "src/data.json": '{"k": 1, "label": "ok"}\n',
        "src/main.ts": "import data from './data.json';\nexport const k: number = data.k;\n",
    })

    # 5. emitDeclarationOnly skips .json completely
    add("emit", "emit-declaration-only", [{"args": ["--listEmittedFiles"]}], {
        "tsconfig.json": cfg({"declaration": True, "emitDeclarationOnly": True}, ["src/**/*"]),
        "src/data.json": '{"k": 1}\n',
        "src/main.ts": "import data from './data.json';\nexport const k: number = data.k;\n",
    })

    # 6. emitBOM + newLine: crlf applies to emitted .json
    add("emit", "bom-and-crlf", [{"args": []}], {
        "tsconfig.json": cfg({"emitBOM": True, "newLine": "crlf"}, ["src/**/*"]),
        "src/data.json": '{"k": 1, "arr": [1, 2]}\n',
        "src/main.ts": "import data from './data.json';\nexport const k: number = data.k;\n",
    })

    # 7. NodeNext CJS (.ts in type:commonjs) + ESM (.mts with { type: 'json' }) + live Node check
    add("runtime", "nodenext-cjs-and-esm-with-attr", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const cjs = req('./dist/main.js');"
            "const esm = await import('./dist/mod.mjs');"
            "console.log(JSON.stringify({ cjs: cjs.k, esm: esm.k }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, ["src/**/*"]),
        "src/data.json": '{"k": 7}\n',
        "src/main.ts": "import data from './data.json';\nexport const k: number = data.k;\n",
        "src/mod.mts": "import data from './data.json' with { type: 'json' };\nexport const k: number = data.k;\n",
    }, compare_js_exact=False)

    # 8. NodeNext type: module with { type: 'json' } + live Node check
    add("runtime", "nodenext-type-module-with-attr", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/main.js');"
            "console.log(JSON.stringify({ k: m.k }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, ["src/**/*"]),
        "src/data.json": '{"k": 11}\n',
        "src/main.ts": "import data from './data.json' with { type: 'json' };\nexport const k: number = data.k;\n",
    })

    # 9. NodeNext ESM missing import attribute still triggers TS1543
    add("runtime", "nodenext-esm-missing-attr-ts1543", [{"args": []}], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, ["src/**/*"]),
        "src/data.json": '{"k": 11}\n',
        "src/main.ts": "import data from './data.json';\nexport const k: number = data.k;\n",
    })

    # 10. Incremental cold -> edit .json -> warm
    add("incremental", "cold-edit-warm", [
        {"args": []},
        {"args": [], "edits": {"src/data.json": '{"k": 99}\n'}},
        {"args": []},
    ], {
        "tsconfig.json": cfg({"incremental": True}, ["src/**/*"]),
        "src/data.json": '{"k": 1}\n',
        "src/main.ts": "import data from './data.json';\nexport const k: number = data.k;\n",
    })

    # 11. Solution -b cold + warm with composite JSON project
    add("build", "solution-composite-json", [
        {"args": ["-b", "--listEmittedFiles"]},
        {"args": ["-b", "--listEmittedFiles"]},
    ], solution_files())

    # 12. Solution -b then -b --clean removes dist/config.json but preserves src/config.json
    add("build", "solution-clean-json", [
        {"args": ["-b"]},
        {"args": ["-b", "--clean"]},
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/ordinary-json-edit",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
                "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, ["src/**/*"]),
                "src/data.json": '{"k": 1}\n',
                "src/main.ts": "import data from './data.json';\nexport const k: number = data.k;\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": (
                        "import { createRequire } from 'node:module';"
                        "const req = createRequire(import.meta.url);"
                        "console.log(JSON.stringify({ k: req('./dist/main.js').k }));"
                    ),
                },
                {
                    "name": "edit_json",
                    "edits": {"src/data.json": '{"k": 42}\n'},
                    "node_check": (
                        "import { createRequire } from 'node:module';"
                        "const req = createRequire(import.meta.url);"
                        "console.log(JSON.stringify({ k: req('./dist/main.js').k }));"
                    ),
                },
            ],
        },
        {
            "id": "watch/nodenext-esm-json-attr",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, ["src/**/*"]),
                "src/data.json": '{"k": 5}\n',
                "src/main.ts": "import data from './data.json' with { type: 'json' };\nexport const k: number = data.k;\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/main.js'); console.log(JSON.stringify({ k: m.k }));",
                },
                {
                    "name": "edit_json",
                    "edits": {"src/data.json": '{"k": 88}\n'},
                    "node_check": "const m = await import('./dist/main.js'); console.log(JSON.stringify({ k: m.k }));",
                },
            ],
        },
        {
            "id": "watch/solution-build-json",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "edits": None, "node_check": None},
                {"name": "edit_json", "edits": {"lib/src/config.json": '{"port": 9090}\n'}, "node_check": None},
            ],
        },
    ]


def drain_fd(fd: int, duration: float) -> str:
    end = time.monotonic() + duration
    chunks: list[bytes] = []
    while time.monotonic() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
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
                buf += drain_fd(fd, 0.35)
                return buf
    return buf


def compare_outputs(home: dict, classic: dict, native: dict, compare_js_exact: bool = True) -> list[str]:
    reasons: list[str] = []
    if home["emitted"] != classic["emitted"] and home["emitted"] != native["emitted"]:
        reasons.append(f"emitted mismatch: home={home['emitted']} classic={classic['emitted']} native={native['emitted']}")
    if home["json_files"] != classic["json_files"] and home["json_files"] != native["json_files"]:
        reasons.append(f"json_files mismatch: home={home['json_files']} classic={classic['json_files']} native={native['json_files']}")
    if home["dts_files"] != classic["dts_files"] and home["dts_files"] != native["dts_files"]:
        reasons.append(f"dts_files mismatch: home={home['dts_files']} classic={classic['dts_files']} native={native['dts_files']}")
    if compare_js_exact and home["js_files"] != classic["js_files"] and home["js_files"] != native["js_files"]:
        reasons.append(f"js_files mismatch: home={home['js_files']} classic={classic['js_files']} native={native['js_files']}")
    if home.get("tsfiles") is not None:
        if home["tsfiles"] != classic["tsfiles"] and home["tsfiles"] != native["tsfiles"]:
            reasons.append(f"tsfiles mismatch: home={home['tsfiles']} classic={classic['tsfiles']} native={native['tsfiles']}")
    if home.get("node_check") is not None:
        if home["node_check"] != classic["node_check"] and home["node_check"] != native["node_check"]:
            reasons.append(f"node_check mismatch: home={home['node_check']} classic={classic['node_check']} native={native['node_check']}")
        if home["node_check"]["exit"] != 0:
            reasons.append(f"node_check exited non-zero: {home['node_check']}")
    return reasons


def load_controls() -> dict:
    if CONTROL.exists():
        return json.loads(CONTROL.read_text(encoding="utf-8"))
    return {"matrix": {}, "watch": {}}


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
            with tempfile.TemporaryDirectory(prefix=f"g30-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                for step_idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        time.sleep(0.05)
                        apply_edits(work_dir, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=work_dir,
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    norm_out = normalize_output(proc.stdout + proc.stderr, work_dir)
                    outputs = collect_outputs(work_dir, include_src_js=case["include_src_js"])
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    row = {
                        "case": case_id,
                        "step": step_idx,
                        "engine": eng_name,
                        "args": step["args"],
                        "exit": proc.returncode,
                        "diagnostics": extract_diagnostics(norm_out),
                        "tsfiles": extract_tsfiles(norm_out),
                        **outputs,
                        "node_check": node_res,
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
                    "classic_emitted": c_row["emitted"],
                    "native_emitted": n_row["emitted"],
                    "classic_json_files": c_row["json_files"],
                    "native_json_files": n_row["json_files"],
                    "classic_node_check": c_row["node_check"],
                    "native_node_check": n_row["node_check"],
                    "sdk_agrees_exactly": (
                        c_row["exit"] == n_row["exit"]
                        and c_row["emitted"] == n_row["emitted"]
                        and c_row["json_files"] == n_row["json_files"]
                        and c_row["dts_files"] == n_row["dts_files"]
                        and c_row["tsfiles"] == n_row["tsfiles"]
                        and c_row["node_check"] == n_row["node_check"]
                    ),
                }
            else:
                h_row = step_rows["home"]
                reasons: list[str] = []
                if h_row["exit"] not in (c_row["exit"], n_row["exit"]):
                    reasons.append(f"exit home={h_row['exit']} classic={c_row['exit']} native={n_row['exit']}")
                if h_row["diagnostics"] != c_row["diagnostics"] and h_row["diagnostics"] != n_row["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h_row['diagnostics']} classic={c_row['diagnostics']} native={n_row['diagnostics']}")
                reasons.extend(compare_outputs(h_row, c_row, n_row, compare_js_exact=case["compare_js_exact"]))
                if reasons:
                    failures.append({
                        "case": case_id,
                        "step": step_idx,
                        "reasons": reasons,
                        "home": h_row,
                        "classic": c_row,
                        "native": n_row,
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
    print(f"json-emit matrix: {len(observations)} observations, {len(failures)} failures")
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
            with tempfile.TemporaryDirectory(prefix=f"g30-w-{eng_name}-") as td:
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
                        outputs = collect_outputs(work_dir)
                        node_res = run_node_check(work_dir, phase.get("node_check"))
                        row = {
                            "case": case_id,
                            "phase": phase["name"],
                            "engine": eng_name,
                            "args": case["args"],
                            "has_errors": has_errors,
                            "diagnostics": extract_diagnostics(norm_out),
                            "tsfiles": None,
                            **outputs,
                            "node_check": node_res,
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
                    "classic_emitted": c_row["emitted"],
                    "native_emitted": n_row["emitted"],
                    "classic_json_files": c_row["json_files"],
                    "native_json_files": n_row["json_files"],
                    "classic_node_check": c_row["node_check"],
                    "native_node_check": n_row["node_check"],
                    "sdk_agrees_exactly": (
                        c_row["has_errors"] == n_row["has_errors"]
                        and c_row["emitted"] == n_row["emitted"]
                        and c_row["json_files"] == n_row["json_files"]
                        and c_row["node_check"] == n_row["node_check"]
                    ),
                }
            else:
                h_row = prows["home"]
                reasons: list[str] = []
                if h_row["has_errors"] != c_row["has_errors"] and h_row["has_errors"] != n_row["has_errors"]:
                    reasons.append(f"has_errors mismatch: home={h_row['has_errors']} classic={c_row['has_errors']} native={n_row['has_errors']}")
                reasons.extend(compare_outputs(h_row, c_row, n_row, compare_js_exact=False))
                if reasons:
                    failures.append({
                        "case": case_id,
                        "phase": pname,
                        "reasons": reasons,
                        "home": h_row,
                        "classic": c_row,
                        "native": n_row,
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
    print(f"json-emit watch: {len(observations)} observations, {len(failures)} failures")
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
