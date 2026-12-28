#!/usr/bin/env python3
"""Goal 42 differential matrix and watch runner for typeRoots and types parity."""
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

CONTROL = Path(__file__).with_name("test-ts-typeroots-types-controls.json")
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
    return sorted(ln.strip() for ln in norm_stdout.splitlines() if ln.strip().startswith("<ROOT>/"))


def collect_emitted_contents(work_dir: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.endswith((".js", ".mjs", ".cjs", ".d.ts", ".d.mts", ".d.cts")) and (
            rel.startswith("dist/") or "/dist/" in rel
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


def cfg(extra: dict | None = None, include: list[str] | None = None, extends: str | None = None) -> str:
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
    obj: dict = {}
    if extends is not None:
        obj["extends"] = extends
    obj["compilerOptions"] = co
    if include is not None:
        obj["include"] = include
    return json.dumps(obj, indent=2) + "\n"


def solution_files() -> dict[str, str]:
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/lib-types/libglobal/index.d.ts": "declare const LIB_OFFSET: number;\n",
        "shared-types/appglobal/index.d.ts": "declare const APP_BONUS: number;\n",
        "lib/tsconfig.json": cfg({
            "composite": True,
            "declaration": True,
            "typeRoots": ["./lib-types"],
            "types": ["libglobal"],
        }, include=["src/**/*"]),
        "lib/src/index.ts": "export function readOffset(fallback: number): number { return typeof LIB_OFFSET === 'number' ? LIB_OFFSET : fallback; }\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
                "typeRoots": ["../shared-types"],
                "types": ["appglobal"],
            },
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/main.ts": (
            "import { readOffset } from '../../lib/dist/index.js';\n"
            "export const total: number = readOffset(40) + (typeof APP_BONUS === 'number' ? APP_BONUS : 2);\n"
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

    # 1. Relative typeRoots + types resolves cleanly + live Node.js check
    add("typeroots", "relative-with-types", [{
        "args": [],
        "node_check": (
            "globalThis.MY_GLOBAL = 41;"
            "const m = await import('./dist/app.js');"
            "console.log(JSON.stringify({ n: m.n }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p1", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": ["myglobal"]}, include=["src/**/*"]),
        "custom-types/myglobal/index.d.ts": "declare const MY_GLOBAL: number;\n",
        "src/app.ts": "export const n: number = MY_GLOBAL + 1;\n",
    })

    # 2. Priority ordering across multiple typeRoots (first root wins)
    add("typeroots", "priority-ordering", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({"typeRoots": ["./types-a", "./types-b"], "types": ["shared"]}, include=["src/**/*"]),
        "types-a/shared/index.d.ts": "declare const SHARED_VAL: number;\n",
        "types-b/shared/index.d.ts": "declare const SHARED_VAL: string;\n",
        "src/app.ts": "export const n: number = SHARED_VAL + 1;\n",
    })

    # 3. Explicit typeRoots excludes default node_modules/@types -> single TS2688 across multi-file program
    add("typeroots", "excludes-default-at-types", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": ["hidden"]}, include=["src/**/*"]),
        "node_modules/@types/hidden/index.d.ts": "declare const HIDDEN_GLOBAL: number;\n",
        "custom-types/visible/index.d.ts": "declare const VISIBLE_GLOBAL: number;\n",
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "export const b: number = 2;\n",
    })

    # 4. Explicit typeRoots combining custom-types and node_modules/@types
    add("typeroots", "custom-and-at-types", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg(
            {"typeRoots": ["./custom-types", "./node_modules/@types"], "types": ["visible", "pkgtypes"]},
            include=["src/**/*"],
        ),
        "node_modules/@types/pkgtypes/index.d.ts": "declare const PKG_VAL: string;\n",
        "custom-types/visible/index.d.ts": "declare const VIS_VAL: number;\n",
        "src/app.ts": "export const a: number = VIS_VAL;\nexport const b: string = PKG_VAL;\n",
    })

    # 5. Relative typeRoots rebased through extends from nested configs/base.json
    add("typeroots", "extends-rebase", [{
        "args": ["--noEmit"],
    }], {
        "configs/base.json": json.dumps({
            "compilerOptions": {
                "typeRoots": ["../custom-types"],
                "types": ["myglobal"],
            },
        }, indent=2) + "\n",
        "tsconfig.json": cfg({}, include=["src/**/*"], extends="./configs/base.json"),
        "custom-types/myglobal/index.d.ts": "declare const MY_GLOBAL: number;\n",
        "src/app.ts": "export const n: number = MY_GLOBAL + 1;\n",
    })

    # 6. package.json "types" entry inside custom typeRoot
    add("typeroots", "package-json-types-entry", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": ["custompkg"]}, include=["src/**/*"]),
        "custom-types/custompkg/package.json": json.dumps({"name": "custompkg", "types": "entry.d.ts"}) + "\n",
        "custom-types/custompkg/entry.d.ts": "declare const FROM_ENTRY: number;\n",
        "src/app.ts": "export const n: number = FROM_ENTRY + 1;\n",
    })

    # 7. Triple-slash reference types resolves custom typeRoots + falls back to node_modules/@types + reports TS2688 when missing
    add("typeroots", "triple-slash-and-fallback", [
        {"args": ["--noEmit"]},
        {
            "args": ["--noEmit"],
            "edits": {
                "src/app.ts": "/// <reference types=\"missingpkg\" />\nexport const x: number = 1;\n",
            },
        },
    ], {
        "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": []}, include=["src/**/*"]),
        "custom-types/myglobal/index.d.ts": "declare const MY_GLOBAL: number;\n",
        "node_modules/@types/hidden/index.d.ts": "declare const HIDDEN_GLOBAL: number;\n",
        "src/app.ts": (
            "/// <reference types=\"myglobal\" />\n"
            "/// <reference types=\"hidden\" />\n"
            "export const sum: number = MY_GLOBAL + HIDDEN_GLOBAL;\n"
        ),
    })

    # 8. --listFiles includes loaded custom typeRoot declaration file
    add("typeroots", "list-files", [{
        "args": ["--listFiles", "--noEmit"],
        "check_list_files": True,
    }], {
        "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": ["myglobal"]}, include=["src/**/*"]),
        "custom-types/myglobal/index.d.ts": "declare const MY_GLOBAL: number;\n",
        "src/app.ts": "export const n: number = MY_GLOBAL + 1;\n",
    })

    # 9. CLI --typeRoots and --types override + --showConfig + live Node check
    add("cli", "typeroots-and-types-override", [
        {
            "args": ["--typeRoots", "./types-a,./types-b", "--types", "a,b", "--showConfig"],
            "show_config_keys": ["typeRoots", "types"],
        },
        {
            "args": ["--typeRoots", "./types-a,./types-b", "--types", "a,b"],
            "node_check": (
                "globalThis.A_VAL = 40; globalThis.B_VAL = 2;"
                "const m = await import('./dist/app.js');"
                "console.log(JSON.stringify({ sum: m.sum }));"
            ),
        },
    ], {
        "package.json": json.dumps({"name": "p9", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, include=["src/**/*"]),
        "types-a/a/index.d.ts": "declare const A_VAL: number;\n",
        "types-b/b/index.d.ts": "declare const B_VAL: number;\n",
        "src/app.ts": "export const sum: number = A_VAL + B_VAL;\n",
    })

    # 10. CLI --types "" overrides tsconfig types with empty list (matches Native TSgo 7.0.2)
    add("cli", "types-empty-suppresses-globals", [{
        "args": ["--types", ""],
    }], {
        "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": ["myglobal"]}, include=["src/**/*"]),
        "custom-types/myglobal/index.d.ts": "declare const MY_GLOBAL: number;\n",
        "src/app.ts": "export const n: number = MY_GLOBAL + 1;\n",
    })

    # 11. Config types: [] suppresses implicit @types loading
    add("typeroots", "types-empty-array-config", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": []}, include=["src/**/*"]),
        "custom-types/myglobal/index.d.ts": "declare const MY_GLOBAL: number;\n",
        "src/app.ts": "export const n: number = MY_GLOBAL + 1;\n",
    })

    # 12. Incremental cold (missing TS2688) -> warm config edit adds node_modules/@types -> clean recovery
    add("incremental", "typeroots-config-change", [
        {"args": []},
        {
            "args": [],
            "edits": {
                "tsconfig.json": cfg(
                    {"incremental": True, "typeRoots": ["./custom-types", "./node_modules/@types"], "types": ["hidden"]},
                    include=["src/**/*"],
                ),
            },
            "node_check": (
                "globalThis.HIDDEN_GLOBAL = 41;"
                "const m = await import('./dist/app.js');"
                "console.log(JSON.stringify({ n: m.n }));"
            ),
        },
    ], {
        "package.json": json.dumps({"name": "p12", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"incremental": True, "typeRoots": ["./custom-types"], "types": ["hidden"]}, include=["src/**/*"]),
        "node_modules/@types/hidden/index.d.ts": "declare const HIDDEN_GLOBAL: number;\n",
        "custom-types/visible/index.d.ts": "declare const VISIBLE_GLOBAL: number;\n",
        "src/app.ts": "export const n: number = HIDDEN_GLOBAL + 1;\n",
    })

    # 13. Solution -b composite with per-project relative typeRoots + live Node check
    add("build", "solution-custom-typeroots", [
        {
            "args": ["-b"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ total: m.total }));"
            ),
        },
        {
            "args": ["-b", "--force"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ total: m.total }));"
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
            "id": "watch/edit-custom-type-declaration",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": ["myglobal"], "noEmit": True}, include=["src/**/*"]),
                "custom-types/myglobal/index.d.ts": "declare const MY_GLOBAL: string;\n",
                "src/app.ts": "export const n: number = MY_GLOBAL;\n",
            },
            "phases": [
                {"name": "initial_type_error", "edits": None, "node_check": None},
                {
                    "name": "fix_type_decl",
                    "edits": {"custom-types/myglobal/index.d.ts": "declare const MY_GLOBAL: number;\n"},
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/toggle-typeroots-in-tsconfig",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "w2", "type": "module"}) + "\n",
                "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": ["hidden"]}, include=["src/**/*"]),
                "node_modules/@types/hidden/index.d.ts": "declare const HIDDEN_GLOBAL: number;\n",
                "custom-types/visible/index.d.ts": "declare const VISIBLE_GLOBAL: number;\n",
                "src/app.ts": "export const n: number = HIDDEN_GLOBAL + 1;\n",
            },
            "phases": [
                {"name": "initial_missing_ts2688", "edits": None, "node_check": None},
                {
                    "name": "add_at_types_root",
                    "edits": {
                        "tsconfig.json": cfg(
                            {"typeRoots": ["./custom-types", "./node_modules/@types"], "types": ["hidden"]},
                            include=["src/**/*"],
                        ),
                    },
                    "node_check": (
                        "globalThis.HIDDEN_GLOBAL = 41;"
                        "const m = await import('./dist/app.js');"
                        "console.log(JSON.stringify({ n: m.n }));"
                    ),
                },
            ],
        },
        {
            "id": "watch/toggle-types-in-tsconfig",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "w3", "type": "module"}) + "\n",
                "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": []}, include=["src/**/*"]),
                "custom-types/myglobal/index.d.ts": "declare const MY_GLOBAL: number;\n",
                "src/app.ts": "export const n: number = MY_GLOBAL + 1;\n",
            },
            "phases": [
                {"name": "initial_empty_types", "edits": None, "node_check": None},
                {
                    "name": "enable_myglobal",
                    "edits": {
                        "tsconfig.json": cfg({"typeRoots": ["./custom-types"], "types": ["myglobal"]}, include=["src/**/*"]),
                    },
                    "node_check": (
                        "globalThis.MY_GLOBAL = 41;"
                        "const m = await import('./dist/app.js');"
                        "console.log(JSON.stringify({ n: m.n }));"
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g42-{name}-{case['name']}-"))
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
    print(f"typeroots-types matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g42-watch-{name}-"))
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
    print(f"typeroots-types watch: {len(observations)} observations, {len(failures)} failures")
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
