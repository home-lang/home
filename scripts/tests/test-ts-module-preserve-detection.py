#!/usr/bin/env python3
"""Goal 40 differential matrix and watch runner for module:preserve and moduleDetection parity."""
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

CONTROL = Path(__file__).with_name("test-ts-module-preserve-detection-controls.json")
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
        "lib/tsconfig.json": cfg({
            "module": "preserve",
            "moduleResolution": None,
            "composite": True,
            "declaration": True,
        }, ["src/**/*"]),
        "lib/src/types.ts": "export interface Box { n: number; }\n",
        "lib/src/index.ts": "import type { Box } from './types';\nexport function makeBox(n: number): Box { return { n }; }\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "moduleDetection": "force",
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/script.ts": "const localOnly: number = 9;\n",
        "app/src/main.ts": (
            "import { makeBox } from '../../lib/dist/index.js';\n"
            "export const val: number = makeBox(42).n;\n"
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

    # 1. module: preserve hybrid ESM + import = require + export = + empty type-only file
    add("preserve", "hybrid-esm-and-cjs", [{
        "args": [],
    }], {
        "tsconfig.json": cfg({"module": "preserve", "moduleResolution": None}, ["src/**/*"]),
        "src/cjs.ts": "const val = { n: 42 };\nexport = val;\n",
        "src/esm.ts": "export const greeting: string = 'hi';\n",
        "src/types.ts": "export interface Foo { a: number; }\n",
        "src/index.ts": (
            "import { greeting } from './esm';\n"
            "import cjs = require('./cjs');\n"
            "import type { Foo } from './types';\n"
            "export const msg: string = greeting + cjs.n;\n"
            "export const dyn = () => import('./esm');\n"
            "export type { Foo };\n"
        ),
    })

    # 2. module: preserve export = value + declaration + live Node.js createRequire check
    add("preserve", "export-equals-value-and-dts", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const add = req('./dist/a.js');"
            "console.log(JSON.stringify({ sum: add(20, 22) }));"
        ),
    }], {
        "tsconfig.json": cfg({"module": "preserve", "moduleResolution": None, "declaration": True}, ["src/**/*"]),
        "src/a.ts": "function add(x: number, y: number): number { return x + y; }\nexport = add;\n",
    })

    # 3. module: preserve elides type-only export = T while keeping merged interface+const export = M
    add("preserve", "export-equals-type-only-vs-merged", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const merged = req('./dist/merged.js');"
            "console.log(JSON.stringify({ x: merged.x }));"
        ),
    }], {
        "tsconfig.json": cfg({"module": "preserve", "moduleResolution": None}, ["src/**/*"]),
        "src/typeonly.ts": "interface T { x: number; }\nexport = T;\n",
        "src/merged.ts": "interface M { x: number; }\nconst M = { x: 7 };\nexport = M;\n",
        "src/consumer.ts": "import T = require('./typeonly');\nexport type Alias = T;\n",
    })

    # 4. module: preserve + moduleDetection: force omits both "use strict" and export {}
    add("preserve", "module-detection-force", [{
        "args": [],
    }], {
        "tsconfig.json": cfg({"module": "preserve", "moduleResolution": None, "moduleDetection": "force"}, ["src/**/*"]),
        "src/a.ts": "const x: number = 1;\n",
    })

    # 5. moduleDetection: force with ESNext emits export {} and isolates module scopes
    add("detection", "force-esnext", [{
        "args": [],
        "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ keys: Object.keys(m) }));",
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"moduleDetection": "force"}, ["src/**/*"]),
        "src/a.ts": "const x: number = 1;\n",
        "src/b.ts": "const x: string = 'ok';\n",
    })

    # 6. moduleDetection: force with CommonJS emits __esModule marker
    add("detection", "force-commonjs", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const m = req('./dist/a.js');"
            "console.log(JSON.stringify({ esm: m.__esModule === true }));"
        ),
    }], {
        "tsconfig.json": cfg({"module": "CommonJS", "moduleResolution": None, "moduleDetection": "force"}, ["src/**/*"]),
        "src/a.ts": "const x: number = 1;\n",
    })

    # 7. moduleDetection: legacy with ESNext emits classic strict script (no export {})
    add("detection", "legacy-esnext", [{
        "args": [],
    }], {
        "tsconfig.json": cfg({"moduleDetection": "legacy"}, ["src/**/*"]),
        "src/a.ts": "const x: number = 1;\n",
    })

    # 8. CLI --moduleDetection FORCE overrides tsconfig legacy + --showConfig normalizes case
    add("detection", "cli-override-and-showconfig", [
        {
            "args": ["--moduleDetection", "FORCE", "--showConfig"],
            "show_config_keys": ["moduleDetection"],
        },
        {
            "args": ["--moduleDetection", "force"],
        },
    ], {
        "tsconfig.json": cfg({"moduleDetection": "legacy"}, ["src/**/*"]),
        "src/a.ts": "const x: number = 1;\n",
    })

    # 9. Invalid moduleDetection in tsconfig -> TS6046
    add("validation", "invalid-module-detection-cfg", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": json.dumps({"compilerOptions": {"moduleDetection": "bogus"}}) + "\n",
        "src/a.ts": "export const x = 1;\n",
    })

    # 10. Invalid --moduleDetection on CLI (long & case-insensitive single-dash) -> TS6046
    add("validation", "invalid-module-detection-cli", [
        {"args": ["--moduleDetection", "bogus", "--noEmit"]},
        {"args": ["-MODULEDETECTION", "bogus", "--noEmit"]},
    ], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const x = 1;\n",
    })

    # 11. Incremental cold (legacy) -> warm (force) invalidates and emits export {}
    add("incremental", "module-detection-change", [
        {"args": []},
        {
            "args": [],
            "edits": {
                "tsconfig.json": cfg({"incremental": True, "moduleDetection": "force"}, ["src/**/*"]),
            },
        },
    ], {
        "tsconfig.json": cfg({"incremental": True, "moduleDetection": "legacy"}, ["src/**/*"]),
        "src/a.ts": "const x: number = 1;\n",
    })

    # 12. Solution -b composite combining module:preserve and moduleDetection:force
    add("build", "solution-preserve-and-force", [
        {
            "args": ["-b"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ n: m.val }));"
            ),
        },
        {
            "args": ["-b", "--force"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ n: m.val }));"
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
            "id": "watch/toggle-module-detection-esnext",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": cfg({"moduleDetection": "legacy"}, ["src/**/*"]),
                "src/a.ts": "const x: number = 1;\n",
            },
            "phases": [
                {"name": "initial_legacy", "edits": None, "node_check": None},
                {
                    "name": "switch_force",
                    "edits": {"tsconfig.json": cfg({"moduleDetection": "force"}, ["src/**/*"])},
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/toggle-module-detection-cjs",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": cfg({"module": "CommonJS", "moduleResolution": None, "moduleDetection": "legacy"}, ["src/**/*"]),
                "src/a.ts": "const x: number = 1;\n",
            },
            "phases": [
                {"name": "initial_legacy", "edits": None, "node_check": None},
                {
                    "name": "switch_force",
                    "edits": {"tsconfig.json": cfg({"module": "CommonJS", "moduleResolution": None, "moduleDetection": "force"}, ["src/**/*"])},
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/preserve-edit-export-equals",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": cfg({"module": "preserve", "moduleResolution": None}, ["src/**/*"]),
                "src/a.ts": "function op(x: number, y: number): number { return x + y; }\nexport = op;\n",
            },
            "phases": [
                {
                    "name": "initial_add",
                    "edits": None,
                    "node_check": (
                        "import { createRequire } from 'node:module';"
                        "const req = createRequire(import.meta.url);"
                        "console.log(JSON.stringify({ v: req('./dist/a.js')(6, 7) }));"
                    ),
                },
                {
                    "name": "edit_mul",
                    "edits": {"src/a.ts": "function op(x: number, y: number): number { return x * y; }\nexport = op;\n"},
                    "node_check": (
                        "import { createRequire } from 'node:module';"
                        "const req = createRequire(import.meta.url);"
                        "console.log(JSON.stringify({ v: req('./dist/a.js')(6, 7) }));"
                    ),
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g40-{name}-{case['name']}-"))
            try:
                write_fixture(work_dir, case["files"])
                for idx, step in enumerate(case["steps"]):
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
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "emitted": emitted,
                        "show_config_subset": show_cfg_subset,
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
                if h["node_check"] is not None:
                    if h["node_check"] != c["node_check"] and h["node_check"] != n["node_check"]:
                        reasons.append(f"node_check mismatch: home={h['node_check']} classic={c['node_check']} native={n['node_check']}")
                    if h["node_check"]["exit"] != 0:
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
    print(f"module-preserve-detection matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g40-watch-{name}-"))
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
                    if h["node_check"]["exit"] != 0:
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
    print(f"module-preserve-detection watch: {len(observations)} observations, {len(failures)} failures")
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
