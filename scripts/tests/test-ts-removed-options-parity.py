#!/usr/bin/env python3
"""Goal 55 differential matrix and watch runner for TS 6/7 removed & deprecated compiler options parity."""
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

CONTROL = Path(__file__).with_name("test-ts-removed-options-parity-controls.json")
WATCH_TS_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\s*-\s*", re.MULTILINE)
BUILD_TS_RE = re.compile(r"^\[\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\]\s*", re.MULTILINE)
ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")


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
    s = ANSI_RE.sub("", text).replace("\r\n", "\n")
    wd = str(work_dir.resolve())
    real_wd = os.path.realpath(wd)
    for prefix in sorted({wd, real_wd}, key=len, reverse=True):
        s = s.replace(prefix + "/", "<ROOT>/").replace(prefix, "<ROOT>")
    s = WATCH_TS_RE.sub("", s)
    s = BUILD_TS_RE.sub("", s)
    return s.replace("\x1bc", "")


def extract_diagnostics(norm_text: str) -> list[str]:
    lines = norm_text.splitlines()
    out: list[str] = []
    i = 0
    while i < len(lines):
        ln = lines[i]
        if ": error TS" in ln or " - error TS" in ln or ln.startswith("error TS"):
            entry = ln
            # Include chained indented suggestion lines (e.g. `  Use '"paths": ...' instead.`)
            while i + 1 < len(lines) and lines[i + 1].startswith("  ") and not lines[i + 1].lstrip().startswith("~"):
                i += 1
                entry += "\n" + lines[i]
            out.append(entry)
        i += 1
    return out


def extract_pretty_summary(norm_text: str) -> str | None:
    for ln in reversed(norm_text.splitlines()):
        if ln.startswith("Found ") and " error" in ln:
            return ln.strip()
    return None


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


def normalize_emitted(emitted: dict[str, str]) -> dict[str, str]:
    return {
        k: re.sub(r";\s+", ";", re.sub(r"\{\s+\}", "{}", re.sub(r"\s+", " ", v))).strip()
        for k, v in emitted.items()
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


def jdump(obj: dict) -> str:
    return json.dumps(obj, indent=2) + "\n"


def base_co(extra: dict | None = None) -> dict:
    co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "bundler",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        co.update(extra)
    return co


def matrix_cases() -> list[dict]:
    return [
        # 1. All TS 6/7 removed & legacy-unknown options in one tsconfig.json:
        #    exact source-line order + baseUrl TS5102 chained suggestion (no standalone TS5106)
        {
            "id": "config/ts7-removed-options-sorted-and-chained",
            "name": "cfg-removed-all",
            "native_parity": True,
            "files": {
                "tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES5",
                        "module": "CommonJS",
                        "moduleResolution": "classic",
                        "baseUrl": ".",
                        "alwaysStrict": False,
                        "downlevelIteration": True,
                        "esModuleInterop": False,
                        "allowSyntheticDefaultImports": False,
                        "keyofStringsOnly": True,
                        "suppressExcessPropertyErrors": True,
                        "suppressImplicitAnyIndexErrors": True,
                        "importsNotUsedAsValues": "error",
                        "preserveValueImports": True,
                        "outFile": "dist/bundle.js",
                        "noEmit": True,
                    },
                    "include": ["src/**/*"],
                }),
                "src/a.ts": "export const x: number = 1;\n",
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 2. target: "es3" reports TS6046 and moduleResolution: "node" reports TS5108 (node10) in source order
        {
            "id": "config/target-es3-ts6046",
            "name": "cfg-es3",
            "native_parity": True,
            "files": {
                "tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "es3",
                        "module": "CommonJS",
                        "moduleResolution": "node",
                        "noEmit": True,
                    },
                    "include": ["src/**/*"],
                }),
                "src/a.ts": "export const x: number = 1;\n",
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 3. Removed module kinds (amd, umd, system) with moduleResolution: bundler -> TS5108 + TS5095
        {
            "id": "config/module-amd-umd-system-ts5108",
            "name": "cfg-mod-removed",
            "native_parity": True,
            "files": {
                "tsconfig.json": jdump({
                    "compilerOptions": {
                        "module": "amd",
                        "moduleResolution": "bundler",
                        "noEmit": True,
                    },
                    "include": ["src/**/*"],
                }),
                "src/a.ts": "export const x: number = 1;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {
                    "args": ["-p", "tsconfig.json"],
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": {
                                "module": "umd",
                                "moduleResolution": "bundler",
                                "noEmit": True,
                            },
                            "include": ["src/**/*"],
                        }),
                    },
                },
                {
                    "args": ["-p", "tsconfig.json"],
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": {
                                "module": "system",
                                "moduleResolution": "bundler",
                                "noEmit": True,
                            },
                            "include": ["src/**/*"],
                        }),
                    },
                },
            ],
        },
        # 4. baseUrl under --pretty true chains TS5106 under TS5102 and reports Found 1 error
        {
            "id": "config/baseurl-pretty-chained-suggestion",
            "name": "cfg-baseurl-pretty",
            "native_parity": True,
            "files": {
                "tsconfig.json": jdump({
                    "compilerOptions": {
                        "baseUrl": ".",
                        "noEmit": True,
                    },
                    "include": ["src/**/*"],
                }),
                "src/a.ts": "export const x: number = 1;\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json", "--pretty", "true"],
                    "check_pretty_summary": True,
                },
            ],
        },
        # 5. ignoreDeprecations: "7.0" accepted cleanly; "6.0" does not silence TS5108 target=ES5
        {
            "id": "config/ignore-deprecations-60-70",
            "name": "cfg-ignoredep",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g55-5", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"ignoreDeprecations": "7.0"}),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export const value: number = 70;\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": "import { value } from './dist/main.js'; console.log(JSON.stringify({ value }));",
                },
                {
                    "args": ["-p", "tsconfig.json"],
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({
                                "ignoreDeprecations": "6.0",
                                "target": "ES5",
                                "noEmit": True,
                            }),
                            "include": ["src/**/*"],
                        }),
                    },
                },
            ],
        },
        # 6. CLI positional runs without tsconfig.json catch TS5102 & TS5108 cleanly
        {
            "id": "cli/positional-removed-options-ts5102-ts5108",
            "name": "cli-pos-removed",
            "native_parity": True,
            "unordered_diags": True,
            "files": {
                "src/a.ts": "export const x: number = 1;\n",
            },
            "steps": [
                {
                    "args": [
                        "--target", "ES5",
                        "--downlevelIteration",
                        "--baseUrl", ".",
                        "--outFile", "dist/bundle.js",
                        "--noEmit",
                        "src/a.ts",
                    ],
                },
                {
                    "args": [
                        "--esModuleInterop", "false",
                        "--allowSyntheticDefaultImports", "false",
                        "--alwaysStrict", "false",
                        "--moduleResolution", "classic",
                        "--noEmit",
                        "src/a.ts",
                    ],
                },
            ],
        },
        # 7. CLI positional --target ES3 reports unlocated TS6046
        {
            "id": "cli/positional-target-es3-ts6046",
            "name": "cli-pos-es3",
            "native_parity": True,
            "files": {
                "src/a.ts": "export const x: number = 1;\n",
            },
            "steps": [
                {"args": ["--target", "ES3", "--noEmit", "src/a.ts"]},
            ],
        },
        # 8. CLI --downlevelIteration + --noEmitOnError blocks emit; removing flag emits cleanly
        {
            "id": "cli/override-removed-option-and-no-emit-on-error",
            "name": "cli-override-block",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g55-8", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co(),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export const ok: number = 88;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json", "--downlevelIteration", "--noEmitOnError"]},
                {
                    "args": ["-p", "tsconfig.json", "--noEmitOnError"],
                    "node_check": "import { ok } from './dist/main.js'; console.log(JSON.stringify({ ok }));",
                },
            ],
        },
        # 9. extends inherits removed options (target=ES5 & downlevelIteration)
        {
            "id": "extends/inherited-removed-options",
            "name": "extends-removed",
            "native_parity": True,
            "unordered_diags": True,
            "files": {
                "tsconfig.base.json": jdump({
                    "compilerOptions": {
                        "target": "ES5",
                        "downlevelIteration": True,
                        "noEmit": True,
                    },
                }),
                "tsconfig.json": jdump({
                    "extends": "./tsconfig.base.json",
                    "include": ["src/**/*"],
                }),
                "src/a.ts": "export const x: number = 1;\n",
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 10. incremental + noEmitOnError recovery after removing downlevelIteration
        {
            "id": "incremental/removed-option-recovery",
            "name": "inc-removed",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g55-10", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({
                        "incremental": True,
                        "tsBuildInfoFile": "dist/app.tsbuildinfo",
                        "downlevelIteration": True,
                        "noEmitOnError": True,
                    }),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export const answer: number = 100;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {
                    "args": ["-p", "tsconfig.json"],
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({
                                "incremental": True,
                                "tsBuildInfoFile": "dist/app.tsbuildinfo",
                                "noEmitOnError": True,
                            }),
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": "import { answer } from './dist/main.js'; console.log(JSON.stringify({ answer }));",
                },
            ],
        },
        # 11. -b composite solution reports TS5108 on lib target=ES5 and recovers when upgraded to ES2022
        {
            "id": "build/composite-solution-removed-option-recovery",
            "name": "build-removed",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g55-11", "type": "module"}),
                "tsconfig.json": jdump({
                    "files": [],
                    "references": [{"path": "./lib"}, {"path": "./app"}],
                }),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES5",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "composite": True,
                        "declaration": True,
                        "noEmitOnError": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": "export const base: number = 21;\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "composite": True,
                        "declaration": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                    "references": [{"path": "../lib"}],
                }),
                "app/src/main.ts": "import { base } from '../../lib/dist/lib.js';\nexport const doubled: number = base * 2;\n",
            },
            "steps": [
                {"args": ["-b"]},
                {
                    "args": ["-b"],
                    "edits": {
                        "lib/tsconfig.json": jdump({
                            "compilerOptions": {
                                "target": "ES2022",
                                "module": "ESNext",
                                "moduleResolution": "bundler",
                                "strict": True,
                                "composite": True,
                                "declaration": True,
                                "noEmitOnError": True,
                                "rootDir": "src",
                                "outDir": "dist",
                            },
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": "import { doubled } from './app/dist/main.js'; console.log(JSON.stringify({ doubled }));",
                },
            ],
        },
    ]


def watch_cases() -> list[dict]:
    return [
        # 1. Watch migration from baseUrl (TS5102 + chained suggestion) to paths
        {
            "id": "watch/baseurl-to-paths-migration",
            "native_parity": True,
            "args": ["-p", "tsconfig.json", "--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w55-1", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"baseUrl": ".", "noEmitOnError": True}),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export const migrated: number = 1;\n",
            },
            "phases": [
                {"name": "initial_baseurl_ts5102", "edits": None, "node_check": None},
                {
                    "name": "migrate_to_paths",
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({"paths": {"*": ["./*"]}, "noEmitOnError": True}),
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": "import { migrated } from './dist/main.js'; console.log(JSON.stringify({ migrated }));",
                },
            ],
        },
        # 2. Watch upgrade from target=ES5 + downlevelIteration (sorted TS5108, TS5102) to ES2022
        {
            "id": "watch/removed-target-es5-upgrade",
            "native_parity": True,
            "args": ["-p", "tsconfig.json", "--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w55-2", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({
                        "target": "ES5",
                        "downlevelIteration": True,
                        "noEmitOnError": True,
                    }),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export const upgraded: number = 2;\n",
            },
            "phases": [
                {"name": "initial_es5_downlevel", "edits": None, "node_check": None},
                {
                    "name": "upgrade_es2022_clean",
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({"noEmitOnError": True}),
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": "import { upgraded } from './dist/main.js'; console.log(JSON.stringify({ upgraded }));",
                },
            ],
        },
        # 3. -b --watch composite solution recovery from esModuleInterop=false (TS5108)
        {
            "id": "watch/build-solution-removed-option-fix",
            "native_parity": True,
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w55-3", "type": "module"}),
                "tsconfig.json": jdump({
                    "files": [],
                    "references": [{"path": "./lib"}, {"path": "./app"}],
                }),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "esModuleInterop": False,
                        "composite": True,
                        "declaration": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": "export const factor: number = 9;\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "composite": True,
                        "declaration": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                    "references": [{"path": "../lib"}],
                }),
                "app/src/main.ts": "import { factor } from '../../lib/dist/lib.js';\nexport const res: number = factor + 1;\n",
            },
            "phases": [
                {"name": "initial_esmi_false_ts5108", "edits": None, "node_check": None},
                {
                    "name": "remove_esmi_false_clean",
                    "edits": {
                        "lib/tsconfig.json": jdump({
                            "compilerOptions": {
                                "target": "ES2022",
                                "module": "ESNext",
                                "moduleResolution": "bundler",
                                "strict": True,
                                "composite": True,
                                "declaration": True,
                                "noEmitOnError": True,
                                "rootDir": "src",
                                "outDir": "dist",
                            },
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": "import { res } from './app/dist/main.js'; console.log(JSON.stringify({ res }));",
                },
            ],
        },
    ]


def wait_for_settled_watch_cycle(proc: subprocess.Popen, timeout: float = 25.0, quiet_s: float = 0.65) -> str:
    assert proc.stdout is not None
    fd = proc.stdout.fileno()
    os.set_blocking(fd, False)
    deadline = time.monotonic() + timeout
    buf = ""
    last_activity: float | None = None
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.08)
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g55-{name}-{case['name']}-"))
            try:
                write_fixture(work_dir, case["files"])
                for idx, step in enumerate(case["steps"]):
                    if step.get("clean_dist"):
                        shutil.rmtree(work_dir / "dist", ignore_errors=True)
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
                    pretty_summary = extract_pretty_summary(combined) if step.get("check_pretty_summary") else None
                    emitted = collect_emitted_contents(work_dir)
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "pretty_summary": pretty_summary,
                        "emitted": emitted,
                        "node_check": node_res,
                    }
                    per_engine_steps[name].append(obs)
                    observations.append(obs)
            finally:
                shutil.rmtree(work_dir)

        unordered = bool(case.get("unordered_diags", False))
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
                    "classic_pretty_summary": c["pretty_summary"],
                    "native_pretty_summary": n["pretty_summary"],
                    "classic_emitted": c["emitted"],
                    "native_emitted": n["emitted"],
                    "classic_node_check": c["node_check"],
                    "native_node_check": n["node_check"],
                }
            else:
                h = per_engine_steps["home"][idx]
                reasons: list[str] = []
                if (h["exit"] == 0) != (n["exit"] == 0):
                    reasons.append(f"exit polarity mismatch vs native: home={h['exit']} native={n['exit']}")
                h_diags = sorted(h["diagnostics"]) if unordered else h["diagnostics"]
                n_diags = sorted(n["diagnostics"]) if unordered else n["diagnostics"]
                if h_diags != n_diags:
                    reasons.append(f"diagnostics mismatch vs native: home={h['diagnostics']} native={n['diagnostics']}")
                if step.get("check_pretty_summary") and h["pretty_summary"] != n["pretty_summary"]:
                    reasons.append(f"pretty summary mismatch vs native: home={h['pretty_summary']} native={n['pretty_summary']}")
                if normalize_emitted(h["emitted"]) != normalize_emitted(n["emitted"]):
                    reasons.append(f"emitted mismatch vs native: home={h['emitted']} native={n['emitted']}")
                if h["node_check"] is not None:
                    if h["node_check"] != n["node_check"]:
                        reasons.append(f"node_check mismatch vs native: home={h['node_check']} native={n['node_check']}")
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
    print(f"removed-options-parity matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g55-watch-{name}-"))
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
                if h["diagnostics"] != n["diagnostics"]:
                    reasons.append(f"diagnostics mismatch vs native: home={h['diagnostics']} native={n['diagnostics']}")
                if normalize_emitted(h["emitted"]) != normalize_emitted(n["emitted"]):
                    reasons.append(f"emitted mismatch vs native: home={h['emitted']} native={n['emitted']}")
                if h["node_check"] is not None:
                    if h["node_check"] != n["node_check"]:
                        reasons.append(f"node_check mismatch vs native: home={h['node_check']} native={n['node_check']}")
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
    print(f"removed-options-parity watch: {len(observations)} observations, {len(failures)} failures")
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
