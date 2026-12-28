#!/usr/bin/env python3
"""Goal 44 differential matrix and watch runner for project-reference redirection, TS6305, referenced .d.ts paths, and -p ${configDir}."""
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

CONTROL = Path(__file__).with_name("test-ts-project-ref-redirection-controls.json")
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
        if rel.endswith((".js", ".mjs", ".cjs", ".d.ts", ".d.mts", ".d.cts")) and (
            rel.startswith(("dist/", "types/")) or "/dist/" in rel or "/types/" in rel
        ):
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


def jdump(obj: dict) -> str:
    return json.dumps(obj, indent=2) + "\n"


def base_co(extra: dict | None = None) -> dict:
    co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "Bundler",
        "strict": True,
    }
    if extra:
        for k, v in extra.items():
            if v is None:
                co.pop(k, None)
            else:
                co[k] = v
    return co


def simple_ref_files(app_call: str = "add(40, 2)", lib_decl_dir: str | None = None) -> dict[str, str]:
    lib_co = base_co({
        "composite": True,
        "declaration": True,
        "rootDir": "src",
        "outDir": "dist",
    })
    if lib_decl_dir:
        lib_co["declarationDir"] = lib_decl_dir
    return {
        "package.json": jdump({"name": "ref-basic", "type": "module"}),
        "lib/tsconfig.json": jdump({
            "compilerOptions": lib_co,
            "include": ["src/**/*"],
        }),
        "lib/src/math.ts": "export function add(a: number, b: number): number { return a + b; }\n",
        "app/tsconfig.json": jdump({
            "compilerOptions": base_co({
                "composite": True,
                "declaration": True,
                "rootDir": "src",
                "outDir": "dist",
            }),
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }),
        "app/src/main.ts": (
            "import { add } from '../../lib/src/math';\n"
            f"export const n: number = {app_call};\n"
        ),
    }


def conflicting_paths_files(app_expr: str = "scale(20, { factor: 2 }) + 2", include_root_solution: bool = False) -> dict[str, str]:
    files = {
        "package.json": jdump({"name": "sol-paths", "type": "module"}),
        "configs/base.json": jdump({
            "compilerOptions": base_co({
                "composite": True,
                "declaration": True,
                "rootDir": "${configDir}/src",
                "outDir": "${configDir}/dist",
                "paths": {
                    "@pkg/*": ["${configDir}/src/*"],
                },
            }),
            "include": ["${configDir}/src/**/*"],
        }),
        "lib/tsconfig.json": jdump({
            "extends": "../configs/base.json",
        }),
        "lib/src/types.ts": "export interface Scale { factor: number; }\n",
        "lib/src/index.ts": (
            "import type { Scale } from '@pkg/types';\n"
            "export function scale(n: number, s: Scale): number { return n * s.factor; }\n"
        ),
        "app/tsconfig.json": jdump({
            "extends": "../configs/base.json",
            "references": [{"path": "../lib"}],
        }),
        # Intentionally conflicting @pkg/types in app to prove lib/dist/index.d.ts uses lib's paths!
        "app/src/types.ts": "export interface Scale { wrong: string; }\nexport interface Bonus { delta: number; }\n",
        "app/src/main.ts": (
            "import { scale } from '../../lib/dist/index.js';\n"
            "import type { Bonus } from '@pkg/types';\n"
            f"export const out: number = {app_expr};\n"
            "export function withBonus(b: Bonus): number { return out + b.delta; }\n"
        ),
    }
    if include_root_solution:
        files["tsconfig.json"] = jdump({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        })
    return files


def transitive_paths_solution_files() -> dict[str, str]:
    return {
        "package.json": jdump({"name": "sol-trans", "type": "module"}),
        "tsconfig.json": jdump({
            "files": [],
            "references": [{"path": "./core"}, {"path": "./mid"}, {"path": "./app"}],
        }),
        "core/tsconfig.json": jdump({
            "compilerOptions": base_co({
                "composite": True,
                "declaration": True,
                "rootDir": "src",
                "outDir": "dist",
            }),
            "include": ["src/**/*"],
        }),
        "core/src/unit.ts": "export interface Unit { k: number; }\n",
        "mid/tsconfig.json": jdump({
            "compilerOptions": base_co({
                "composite": True,
                "declaration": True,
                "rootDir": "src",
                "outDir": "dist",
                "paths": {
                    "@core/*": ["../core/src/*"],
                    "@mid/*": ["./src/*"],
                },
            }),
            "include": ["src/**/*"],
            "references": [{"path": "../core"}],
        }),
        "mid/src/types.ts": "export interface Mid { delta: number; }\n",
        "mid/src/index.ts": (
            "import type { Unit } from '@core/unit';\n"
            "import type { Mid } from '@mid/types';\n"
            "export function combine(u: Unit, m: Mid): number { return u.k * 2 + m.delta; }\n"
        ),
        "app/tsconfig.json": jdump({
            "compilerOptions": base_co({
                "composite": True,
                "declaration": True,
                "rootDir": "src",
                "outDir": "dist",
                "paths": {
                    "@mid/*": ["./src/*"],
                },
            }),
            "include": ["src/**/*"],
            "references": [{"path": "../mid"}],
        }),
        "app/src/types.ts": "export interface Mid { completelyWrong: boolean; }\n",
        "app/src/main.ts": (
            "import { combine } from '../../mid/dist/index.js';\n"
            "export const total: number = combine({ k: 20 }, { delta: 2 });\n"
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

    # 1. Ordinary tsc -p lib then tsc -p app redirects ../../lib/src/math -> lib/dist/math.d.ts
    add("ordinary", "p-built-ref-source-redirect", [
        {"args": ["-p", "lib"]},
        {"args": ["-p", "app"]},
    ], simple_ref_files())

    # 2. Ordinary tsc -p lib then tsc -p app catches TS2345 across redirected lib/dist/math.d.ts
    add("ordinary", "p-built-ref-type-error", [
        {"args": ["-p", "lib"]},
        {"args": ["-p", "app"]},
    ], simple_ref_files(app_call="add('bad', 2)"))

    # 3. Ordinary tsc -p app with unbuilt lib emits exact TS6305 (no bogus TS6059/TS6307)
    add("ordinary", "p-unbuilt-ref-ts6305", [
        {"args": ["-p", "app"]},
    ], simple_ref_files())

    # 4. Ordinary tsc -p app unbuilt (TS6305) -> tsc -p lib -> tsc -p app clean recovery
    add("ordinary", "p-unbuilt-then-built-recovery", [
        {"args": ["-p", "app"]},
        {"args": ["-p", "lib"]},
        {"args": ["-p", "app"]},
    ], simple_ref_files())

    # 5. Ordinary tsc -p <relDir> with ${configDir} + conflicting @pkg/* paths across lib & app + live Node check
    add("ordinary", "p-configdir-conflicting-paths-valid", [
        {"args": ["-p", "lib"]},
        {
            "args": ["-p", "app"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ out: m.out, bonus: m.withBonus({ delta: 3 }) }));"
            ),
        },
    ], conflicting_paths_files())

    # 6. Ordinary tsc -p lib then tsc -p app with conflicting @pkg/* paths catches TS2322
    add("ordinary", "p-configdir-conflicting-paths-type-error", [
        {"args": ["-p", "lib"]},
        {"args": ["-p", "app"]},
    ], conflicting_paths_files(app_expr="scale(20, { factor: 'wrong' })"))

    # 7. Ordinary tsc -p app with lib declarationDir: "types" -> TS6305 points to lib/types/math.d.ts -> recovery
    add("ordinary", "p-declarationdir-ts6305-and-recovery", [
        {"args": ["-p", "app"]},
        {"args": ["-p", "lib"]},
        {"args": ["-p", "app"]},
    ], simple_ref_files(lib_decl_dir="types"))

    # 8. Solution -b with shared ${configDir} conflicting @pkg/* paths + --force + live Node check
    add("build", "solution-conflicting-paths-valid", [
        {
            "args": ["-b"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ out: m.out, bonus: m.withBonus({ delta: 3 }) }));"
            ),
        },
        {
            "args": ["-b", "--force"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ out: m.out, bonus: m.withBonus({ delta: 3 }) }));"
            ),
        },
    ], conflicting_paths_files(include_root_solution=True))

    # 9. Solution -b with shared ${configDir} conflicting @pkg/* paths catches TS2322
    add("build", "solution-conflicting-paths-type-error", [
        {"args": ["-b"]},
    ], conflicting_paths_files(app_expr="scale(20, { factor: 'wrong' })", include_root_solution=True))

    # 10. Solution -b transitive 3-tier composite refs (core -> mid -> app) with mid paths -> core/src/* + live Node check
    add("build", "solution-transitive-ref-paths", [
        {
            "args": ["-b"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ total: m.total }));"
            ),
        },
    ], transitive_paths_solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/ordinary-p-app-missing-output-then-built",
            "args": ["-p", "app", "--watch", "--preserveWatchOutput"],
            "files": simple_ref_files(),
            "phases": [
                {"name": "initial_missing_ts6305", "edits": None, "node_check": None},
                {
                    "name": "publish_ref_dts",
                    "edits": {
                        "lib/dist/math.d.ts": "export declare function add(a: number, b: number): number;\n",
                    },
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/ordinary-p-app-ref-dts-paths-type-fix",
            "args": ["-p", "app", "--watch", "--preserveWatchOutput"],
            "files": {
                **conflicting_paths_files(),
                "lib/dist/types.d.ts": "export interface Scale { factor: string; }\n",
                "lib/dist/index.d.ts": (
                    "import type { Scale } from '@pkg/types';\n"
                    "export declare function scale(n: number, s: Scale): number;\n"
                ),
            },
            "phases": [
                {"name": "initial_ref_type_error", "edits": None, "node_check": None},
                {
                    "name": "fix_ref_types_dts",
                    "edits": {
                        "lib/dist/types.d.ts": "export interface Scale { factor: number; }\n",
                    },
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/build-solution-shared-configdir-paths",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": conflicting_paths_files(include_root_solution=True),
            "phases": [
                {
                    "name": "initial_clean_build",
                    "edits": None,
                    "node_check": (
                        "const m = await import('./app/dist/main.js');"
                        "console.log(JSON.stringify({ out: m.out, bonus: m.withBonus({ delta: 3 }) }));"
                    ),
                },
                {
                    "name": "break_lib_type",
                    "edits": {
                        "lib/src/types.ts": "export interface Scale { factor: string; }\n",
                    },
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g44-{name}-{case['name']}-"))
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
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "emitted": emitted,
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
    print(f"project-ref-redirection matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g44-watch-{name}-"))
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
    print(f"project-ref-redirection watch: {len(observations)} observations, {len(failures)} failures")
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
