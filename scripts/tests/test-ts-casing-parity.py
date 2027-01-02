#!/usr/bin/env python3
"""Goal 41 differential matrix and watch runner for forceConsistentCasingInFileNames parity."""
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

CONTROL = Path(__file__).with_name("test-ts-casing-parity-controls.json")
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


def extract_project_list_files(norm_stdout: str) -> list[str]:
    return [ln.strip() for ln in norm_stdout.splitlines() if ln.strip().startswith("<ROOT>/")]


def collect_emitted_contents(work_dir: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.endswith((".js", ".mjs", ".cjs", ".d.ts", ".d.mts", ".d.cts")):
            out[rel] = p.read_text(encoding="utf-8").replace("\r\n", "\n")
    return out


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
    # On a case-sensitive disk Node cannot find a wrongly cased module. Every
    # compiler gives it the same one, so the folder each ran in must not differ.
    return {
        "exit": proc.returncode,
        "stdout": normalize_output(proc.stdout, work_dir).strip(),
        "stderr": normalize_output(proc.stderr, work_dir).strip(),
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


def cfg(extra: dict | None = None, include: list[str] | None = None, files: list[str] | None = None) -> str:
    co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "Bundler",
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
    if files is not None:
        obj["files"] = files
    return json.dumps(obj, indent=2) + "\n"


def solution_files() -> dict[str, str]:
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": cfg({
            "composite": True,
            "declaration": True,
            "forceConsistentCasingInFileNames": False,
        }, include=["src/**/*"]),
        "lib/src/foo.ts": "export const base: number = 40;\n",
        "lib/src/index.ts": "import { base } from './Foo.js';\nexport function calc(n: number): number { return base + n; }\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/main.ts": (
            "import { calc } from '../../lib/dist/index.js';\n"
            "export const answer: number = calc(2);\n"
        ),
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

    # 1. Default omitted: include app.ts before foo.ts -> TS1261 on app.ts(1,19)
    add("default", "include-app-before-foo", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({}, include=["src/**/*"]),
        "src/foo.ts": "export const x: number = 1;\n",
        "src/app.ts": "import { x } from \"./Foo\";\nexport const y: number = x + 1;\n",
    })

    # 2. Default omitted: include foo.ts before zapp.ts -> TS1149 on zapp.ts(1,19)
    add("default", "include-foo-before-zapp", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({}, include=["src/**/*"]),
        "src/foo.ts": "export const x: number = 1;\n",
        "src/zapp.ts": "import { x } from \"./Foo\";\nexport const y: number = x + 1;\n",
    })

    # 3. Two imports differing in casing (not root inputs) -> TS1149 on b.ts(1,19)
    add("default", "two-imports-differing-casing", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({"forceConsistentCasingInFileNames": True}, files=["src/app.ts"]),
        "src/foo.ts": "export const x: number = 1;\n",
        "src/a.ts": "import { x } from \"./foo\";\nexport const a: number = x;\n",
        "src/b.ts": "import { x } from \"./Foo\";\nexport const b: number = x;\n",
        "src/app.ts": "import { a } from \"./a\";\nimport { b } from \"./b\";\nexport const sum: number = a + b;\n",
    })

    # 4. Single import with wrong disk casing (only reference in program) -> clean emit + live Node check
    add("default", "single-import-wrong-disk-casing", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/app.js');"
            "console.log(JSON.stringify({ y: m.y }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"forceConsistentCasingInFileNames": True}, files=["src/app.ts"]),
        "src/foo.ts": "export const x: number = 41;\n",
        "src/app.ts": "import { x } from \"./Foo.js\";\nexport const y: number = x + 1;\n",
    })

    # 5. Directory segment casing mismatch -> TS1261
    add("default", "directory-casing-mismatch", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({"forceConsistentCasingInFileNames": True}, include=["src/**/*"]),
        "src/sub/foo.ts": "export const x: number = 1;\n",
        "src/app.ts": "import { x } from \"./Sub/foo\";\nexport const y: number = x + 1;\n",
    })

    # 6. Triple-slash reference path casing mismatch (TS1261 and TS1149)
    add("default", "triple-slash-ref-casing", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({"forceConsistentCasingInFileNames": True}, include=["src/**/*"]),
        "src/app.ts": "/// <reference path=\"./Foo.ts\" />\nexport const a: number = GLOBAL_X;\n",
        "src/foo.ts": "declare const GLOBAL_X: number;\n",
        "src/zapp.ts": "/// <reference path=\"./FOO.ts\" />\nexport const b: number = GLOBAL_X;\n",
    })

    # 7. Type-only import, re-export, and dynamic import casing mismatches -> 3 TS1149s
    add("default", "type-reexport-and-dynamic-import", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({}, include=["src/**/*"]),
        "src/foo.ts": "export interface Foo { a: number; }\nexport const v: number = 1;\n",
        "src/zdyn.ts": "export const load = () => import(\"./FoO\");\n",
        "src/zreexport.ts": "export { v } from \"./FOO\";\n",
        "src/ztype.ts": "import type { Foo } from \"./Foo\";\nexport type Bar = Foo;\n",
    })

    # 8. Three-way casing + noEmitOnError gate (step 0 emits with TS1261+TS1149; step 1 blocks emit)
    add("default", "three-way-casing-and-no-emit-on-error", [
        {"args": []},
        {"args": ["--noEmitOnError"], "clean_dist": True},
    ], {
        "tsconfig.json": cfg({}, include=["src/**/*"]),
        "src/a.ts": "import { x } from \"./Foo\";\nexport const a: number = x;\n",
        "src/foo.ts": "export const x: number = 1;\n",
        "src/z.ts": "import { x } from \"./FOO\";\nexport const z: number = x;\n",
    })

    # 9. forceConsistentCasingInFileNames: false emits cleanly + live Node check
    add("disabled", "emit-and-type-check", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/app.js');"
            "console.log(JSON.stringify({ y: m.y }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"forceConsistentCasingInFileNames": False}, include=["src/**/*"]),
        "src/foo.ts": "export const x: number = 41;\n",
        "src/app.ts": "import { x } from \"./Foo.js\";\nexport const y: number = x + 1;\n",
    })

    # 10. forceConsistentCasingInFileNames: false with --listFiles + cross-file TS2322 type check
    add("disabled", "list-files-and-type-error", [
        {
            "args": ["--listFiles", "--noEmit"],
            "check_list_files": True,
        },
        {
            "args": ["--noEmit"],
            "edits": {
                "src/app.ts": "import { x } from \"./Foo\";\nexport const bad: string = x;\n",
            },
        },
    ], {
        "tsconfig.json": cfg({"forceConsistentCasingInFileNames": False}, include=["src/**/*"]),
        "src/foo.ts": "export const x: number = 41;\n",
        "src/app.ts": "import { x } from \"./Foo\";\nexport const y: number = x + 1;\n",
    })

    # 11. CLI --forceConsistentCasingInFileNames false overrides tsconfig true + --showConfig
    add("disabled", "cli-override-and-showconfig", [
        {
            "args": ["--forceConsistentCasingInFileNames", "false", "--showConfig"],
            "show_config_keys": ["forceConsistentCasingInFileNames"],
        },
        {
            "args": ["--forceConsistentCasingInFileNames", "false", "--noEmit"],
        },
    ], {
        "tsconfig.json": cfg({"forceConsistentCasingInFileNames": True}, include=["src/**/*"]),
        "src/foo.ts": "export const x: number = 1;\n",
        "src/app.ts": "import { x } from \"./Foo\";\nexport const y: number = x + 1;\n",
    })

    # 12. Incremental cold (TS1149) -> warm edit fixes import casing -> clean recovery
    add("incremental", "fix-casing-recovery", [
        {"args": []},
        {
            "args": [],
            "edits": {
                "src/zapp.ts": "import { x } from \"./foo.js\";\nexport const y: number = x + 1;\n",
            },
            "node_check": (
                "const m = await import('./dist/zapp.js');"
                "console.log(JSON.stringify({ y: m.y }));"
            ),
        },
    ], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"incremental": True}, include=["src/**/*"]),
        "src/foo.ts": "export const x: number = 41;\n",
        "src/zapp.ts": "import { x } from \"./Foo.js\";\nexport const y: number = x + 1;\n",
    })

    # 13. Solution -b composite with forceConsistentCasingInFileNames: false in lib + live Node check
    add("build", "solution-casing-disabled", [
        {
            "args": ["-b"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ answer: m.answer }));"
            ),
        },
        {
            "args": ["-b", "--force"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ answer: m.answer }));"
            ),
        },
    ], {
        "package.json": json.dumps({"name": "sol", "type": "module"}) + "\n",
        **solution_files(),
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/fix-import-casing-ts1149",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "w1", "type": "module"}) + "\n",
                "tsconfig.json": cfg({}, include=["src/**/*"]),
                "src/foo.ts": "export const x: number = 41;\n",
                "src/zapp.ts": "import { x } from \"./Foo.js\";\nexport const y: number = x + 1;\n",
            },
            "phases": [
                {"name": "initial_ts1149", "edits": None, "node_check": None},
                {
                    "name": "fixed_casing",
                    "edits": {"src/zapp.ts": "import { x } from \"./foo.js\";\nexport const y: number = x + 1;\n"},
                    "node_check": (
                        "const m = await import('./dist/zapp.js');"
                        "console.log(JSON.stringify({ y: m.y }));"
                    ),
                },
            ],
        },
        {
            "id": "watch/toggle-flag-in-tsconfig",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "w2", "type": "module"}) + "\n",
                "tsconfig.json": cfg({"forceConsistentCasingInFileNames": True}, include=["src/**/*"]),
                "src/foo.ts": "export const x: number = 41;\n",
                "src/zapp.ts": "import { x } from \"./Foo.js\";\nexport const y: number = x + 1;\n",
            },
            "phases": [
                {"name": "initial_strict", "edits": None, "node_check": None},
                {
                    "name": "toggle_false",
                    "edits": {
                        "tsconfig.json": cfg({"forceConsistentCasingInFileNames": False}, include=["src/**/*"]),
                    },
                    "node_check": (
                        "const m = await import('./dist/zapp.js');"
                        "console.log(JSON.stringify({ y: m.y }));"
                    ),
                },
            ],
        },
        {
            "id": "watch/fix-ts1261-app-before-foo",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": cfg({"noEmit": True}, include=["src/**/*"]),
                "src/foo.ts": "export const x: number = 41;\n",
                "src/app.ts": "import { x } from \"./Foo\";\nexport const y: number = x + 1;\n",
            },
            "phases": [
                {"name": "initial_ts1261", "edits": None, "node_check": None},
                {
                    "name": "fixed_ts1261",
                    "edits": {"src/app.ts": "import { x } from \"./foo\";\nexport const y: number = x + 1;\n"},
                    "node_check": None,
                },
            ],
        },
    ]


def wait_for_settled_watch_cycle(proc: subprocess.Popen, timeout: float = 25.0, quiet_s: float = 0.65) -> str:
    assert proc.stdout is not None
    fd = proc.stdout.fileno()
    buf = ""
    deadline = time.monotonic() + timeout
    last_activity: float | None = None
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buf += chunk.decode("utf-8", errors="replace")
            if "Watching for file changes." in buf:
                last_activity = time.monotonic()
        else:
            if last_activity is not None and (time.monotonic() - last_activity) >= quiet_s:
                return buf
    return buf


def final_cycle_diagnostics(norm_text: str) -> list[str]:
    marker = "File change detected."
    if marker in norm_text:
        tail = norm_text.rsplit(marker, 1)[-1]
    else:
        tail = norm_text
    return extract_diagnostics(tail)


def load_controls() -> dict:
    if CONTROL.exists():
        return json.loads(CONTROL.read_text(encoding="utf-8"))
    return {"matrix": {}, "watch": {}}


def run_matrix(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", str(Path(args.classic).resolve())), ("native", str(Path(args.native).resolve()))]
    if not args.controls_only:
        engines.append(("home", str(Path(args.home).resolve())))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in matrix_cases():
        per_engine_steps: dict[str, list[dict]] = {name: [] for name, _ in engines}
        for name, exe in engines:
            work_dir = Path(tempfile.mkdtemp(prefix=f"g41-{name}-{case['name']}-"))
            try:
                write_fixture(work_dir, case["files"])
                for idx, step in enumerate(case["steps"]):
                    if step.get("clean_dist") and (work_dir / "dist").exists():
                        shutil.rmtree(work_dir / "dist")
                    if step.get("edits"):
                        apply_edits(work_dir, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=work_dir,
                        capture_output=True,
                        text=True,
                        timeout=60,
                    )
                    norm_out = normalize_output(proc.stdout, work_dir)
                    norm_err = normalize_output(proc.stderr, work_dir)
                    combined = norm_out + "\n" + norm_err
                    diags = extract_diagnostics(combined)
                    emitted = collect_emitted_contents(work_dir)
                    show_cfg_subset = None
                    if step.get("show_config_keys") and proc.returncode == 0:
                        parsed = json.loads(proc.stdout).get("compilerOptions", {})
                        show_cfg_subset = {k: parsed.get(k) for k in step["show_config_keys"]}
                    list_files_entries = extract_project_list_files(norm_out) if step.get("check_list_files") else None
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "emitted": emitted,
                        "show_config_subset": show_cfg_subset,
                        "list_files": list_files_entries,
                        "node_check": node_res,
                    }
                    per_engine_steps[name].append(obs)
                    observations.append(obs)
            finally:
                shutil.rmtree(work_dir)

        for idx, step in enumerate(case["steps"]):
            c = per_engine_steps["classic"][idx]
            n = per_engine_steps["native"][idx]
            key = f"{case['id']}#{idx}"
            if args.controls_only:
                controls.setdefault("matrix", {})[key] = {
                    "classic_exit": c["exit"],
                    "native_exit": n["exit"],
                    "classic_diags": c["diagnostics"],
                    "native_diags": n["diagnostics"],
                    "classic_emitted": c["emitted"],
                    "native_emitted": n["emitted"],
                    "classic_show_config_subset": c["show_config_subset"],
                    "native_show_config_subset": n["show_config_subset"],
                    "classic_list_files": c["list_files"],
                    "native_list_files": n["list_files"],
                    "classic_node_check": c["node_check"],
                    "native_node_check": n["node_check"],
                }
            else:
                h = per_engine_steps["home"][idx]
                reasons: list[str] = []
                if h["exit"] != c["exit"] and h["exit"] != n["exit"]:
                    reasons.append(f"exit mismatch: home={h['exit']} classic={c['exit']} native={n['exit']}")
                if h["diagnostics"] != c["diagnostics"] and h["diagnostics"] != n["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h['diagnostics']} classic={c['diagnostics']} native={n['diagnostics']}")
                if h["emitted"] != c["emitted"] and h["emitted"] != n["emitted"]:
                    reasons.append(f"emitted mismatch: home={h['emitted']} classic={c['emitted']} native={n['emitted']}")
                if step.get("show_config_keys"):
                    if h["show_config_subset"] != c["show_config_subset"] and h["show_config_subset"] != n["show_config_subset"]:
                        reasons.append(
                            f"showConfig mismatch: home={h['show_config_subset']} classic={c['show_config_subset']} native={n['show_config_subset']}"
                        )
                if step.get("check_list_files"):
                    if h["list_files"] != c["list_files"] and h["list_files"] != n["list_files"]:
                        reasons.append(
                            f"listFiles mismatch: home={h['list_files']} classic={c['list_files']} native={n['list_files']}"
                        )
                if h["node_check"] is not None:
                    if h["node_check"] != c["node_check"] and h["node_check"] != n["node_check"]:
                        reasons.append(f"node_check mismatch: home={h['node_check']} classic={c['node_check']} native={n['node_check']}")
                    # On a case-sensitive disk TypeScript's own output cannot load either.
                    if h["node_check"]["exit"] != 0 and 0 in (c["node_check"]["exit"], n["node_check"]["exit"]):
                        reasons.append(f"node_check exited non-zero: {h['node_check']}")
                if reasons:
                    failures.append({"case": key, "reasons": reasons})

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "matrix",
        "controls_only": args.controls_only,
        "compilers": compilers,
        "passed": len(failures) == 0,
        "observations": observations,
        "failures": failures,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"casing-parity matrix: {len(observations)} observations, {len(failures)} failures")
    if failures:
        for f in failures:
            print("FAIL:", f["case"], f["reasons"])
        raise SystemExit(1)
    return report


def run_watch(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", str(Path(args.classic).resolve())), ("native", str(Path(args.native).resolve()))]
    if not args.controls_only:
        engines.append(("home", str(Path(args.home).resolve())))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in watch_cases():
        per_engine_phases: dict[str, list[dict]] = {name: [] for name, _ in engines}
        for name, exe in engines:
            work_dir = Path(tempfile.mkdtemp(prefix=f"g41-watch-{name}-"))
            proc: subprocess.Popen | None = None
            try:
                write_fixture(work_dir, case["files"])
                proc = subprocess.Popen(
                    [exe, *case["args"]],
                    cwd=work_dir,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                )
                for phase in case["phases"]:
                    if phase["edits"] is not None:
                        time.sleep(0.35)
                        apply_edits(work_dir, phase["edits"])
                    raw = wait_for_settled_watch_cycle(proc, timeout=25.0, quiet_s=0.65)
                    norm = normalize_output(raw, work_dir)
                    diags = final_cycle_diagnostics(norm)
                    emitted = collect_emitted_contents(work_dir)
                    node_res = run_node_check(work_dir, phase.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "phase": phase["name"],
                        "engine": name,
                        "watched_ready": "Watching for file changes." in norm,
                        "diagnostics": diags,
                        "emitted": emitted,
                        "node_check": node_res,
                    }
                    per_engine_phases[name].append(obs)
                    observations.append(obs)
            finally:
                if proc is not None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=5)
                shutil.rmtree(work_dir)

        for idx, phase in enumerate(case["phases"]):
            c = per_engine_phases["classic"][idx]
            n = per_engine_phases["native"][idx]
            key = f"{case['id']}#{phase['name']}"
            if args.controls_only:
                controls.setdefault("watch", {})[key] = {
                    "classic_ready": c["watched_ready"],
                    "native_ready": n["watched_ready"],
                    "classic_diags": c["diagnostics"],
                    "native_diags": n["diagnostics"],
                    "classic_emitted": c["emitted"],
                    "native_emitted": n["emitted"],
                    "classic_node_check": c["node_check"],
                    "native_node_check": n["node_check"],
                }
            else:
                h = per_engine_phases["home"][idx]
                reasons: list[str] = []
                if not h["watched_ready"]:
                    reasons.append("watch did not reach ready state")
                if h["diagnostics"] != c["diagnostics"] and h["diagnostics"] != n["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h['diagnostics']} classic={c['diagnostics']} native={n['diagnostics']}")
                if h["emitted"] != c["emitted"] and h["emitted"] != n["emitted"]:
                    reasons.append(f"emitted mismatch: home={h['emitted']} classic={c['emitted']} native={n['emitted']}")
                if h["node_check"] is not None:
                    if h["node_check"] != c["node_check"] and h["node_check"] != n["node_check"]:
                        reasons.append(f"node_check mismatch: home={h['node_check']} classic={c['node_check']} native={n['node_check']}")
                    # On a case-sensitive disk TypeScript's own output cannot load either.
                    if h["node_check"]["exit"] != 0 and 0 in (c["node_check"]["exit"], n["node_check"]["exit"]):
                        reasons.append(f"node_check exited non-zero: {h['node_check']}")
                if reasons:
                    failures.append({"case": key, "reasons": reasons})

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "watch",
        "controls_only": args.controls_only,
        "compilers": compilers,
        "passed": len(failures) == 0,
        "observations": observations,
        "failures": failures,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"casing-parity watch: {len(observations)} observations, {len(failures)} failures")
    if failures:
        for f in failures:
            print("FAIL:", f["case"], f["reasons"])
        raise SystemExit(1)
    return report


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--mode", choices=["matrix", "watch"], required=True)
    p.add_argument("--home", default="zig-out/bin/home-tsc")
    p.add_argument("--classic", required=True)
    p.add_argument("--native", required=True)
    p.add_argument("--output", required=True)
    p.add_argument("--controls-only", action="store_true")
    args = p.parse_args()
    if args.mode == "matrix":
        run_matrix(args)
    else:
        run_watch(args)


if __name__ == "__main__":
    main()
