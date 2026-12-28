#!/usr/bin/env python3
"""Goal 43 differential matrix and watch runner for extends paths inheritance and ${configDir} parity."""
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

CONTROL = Path(__file__).with_name("test-ts-extends-paths-configdir-controls.json")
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


def normalize_json_value(val, work_dir: Path):
    if isinstance(val, str):
        return normalize_output(val, work_dir)
    if isinstance(val, list):
        return [normalize_json_value(x, work_dir) for x in val]
    if isinstance(val, dict):
        return {k: normalize_json_value(v, work_dir) for k, v in val.items()}
    return val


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


def solution_files() -> dict[str, str]:
    return {
        "package.json": jdump({"name": "sol", "type": "module"}),
        "tsconfig.json": jdump({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }),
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
            "const DEFAULT_SCALE: Scale = { factor: 2 };\n"
            "export function scale(n: number): number { return n * DEFAULT_SCALE.factor; }\n"
        ),
        "app/tsconfig.json": jdump({
            "extends": "../configs/base.json",
            "references": [{"path": "../lib"}],
        }),
        "app/src/bonus.ts": "export interface Bonus { delta: number; }\n",
        "app/src/main.ts": (
            "import { scale } from '../../lib/dist/index.js';\n"
            "import type { Bonus } from '@pkg/bonus';\n"
            "export function run(b: Bonus): number { return scale(20) + b.delta; }\n"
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

    # 1. Inherited paths from nested configs/base.json with fallback list + declaration emit
    add("paths", "extends-nested-fallback", [{
        "args": [],
    }], {
        "configs/base.json": jdump({
            "compilerOptions": base_co({
                "paths": {
                    "@lib/*": ["../fallback/*", "../real/*"],
                },
            }),
        }),
        "tsconfig.json": jdump({
            "extends": "./configs/base.json",
            "compilerOptions": {
                "declaration": True,
                "outDir": "dist",
            },
            "include": ["src/**/*"],
        }),
        "real/util.ts": "export function add(a: number, b: number): number { return a + b; }\n",
        "src/app.ts": "import { add } from '@lib/util';\nexport const total = add(40, 2);\n",
    })

    # 2. Inherited paths --showConfig does NOT synthesize removed baseUrl
    add("paths", "extends-showconfig-no-baseurl", [{
        "args": ["--showConfig"],
        "show_config_keys": ["baseUrl", "paths"],
    }], {
        "configs/base.json": jdump({
            "compilerOptions": base_co({
                "paths": {
                    "@lib/*": ["../real/*"],
                },
            }),
        }),
        "tsconfig.json": jdump({
            "extends": "./configs/base.json",
            "include": ["src/**/*"],
        }),
        "real/util.ts": "export const x = 1;\n",
        "src/app.ts": "import { x } from '@lib/util';\nexport const y: number = x;\n",
    })

    # 3. Child paths completely replaces base paths and resolves relative to child
    add("paths", "child-replaces-base", [{
        "args": ["--noEmit"],
    }], {
        "configs/base.json": jdump({
            "compilerOptions": base_co({
                "paths": {
                    "@base/*": ["../base-lib/*"],
                },
            }),
        }),
        "tsconfig.json": jdump({
            "extends": "./configs/base.json",
            "compilerOptions": {
                "paths": {
                    "@child/*": ["./child-lib/*"],
                },
            },
            "include": ["src/**/*"],
        }),
        "base-lib/x.ts": "export const x = 1;\n",
        "child-lib/y.ts": "export const y = 2;\n",
        "src/app.ts": "import { x } from '@base/x';\nimport { y } from '@child/y';\nexport const z = x + y;\n",
    })

    # 4. Multi-hop extends (3-level) preserves paths base directory of defining ancestor
    add("paths", "multi-hop-extends", [{
        "args": [],
    }], {
        "shared/grand.json": jdump({
            "compilerOptions": base_co({
                "paths": {
                    "@grand/*": ["../grand-lib/*"],
                },
            }),
        }),
        "configs/base.json": jdump({
            "extends": "../shared/grand.json",
        }),
        "tsconfig.json": jdump({
            "extends": "./configs/base.json",
            "compilerOptions": {
                "declaration": True,
                "outDir": "dist",
            },
            "include": ["src/**/*"],
        }),
        "grand-lib/val.ts": "export const answer: number = 42;\n",
        "src/app.ts": "import { answer } from '@grand/val';\nexport const out = answer;\n",
    })

    # 5. Direct root tsconfig using ${configDir}: --showConfig + compile + live Node check
    add("configdir", "direct-root-compile-and-showconfig", [
        {
            "args": ["--showConfig"],
            "show_config_keys": ["rootDir", "outDir", "paths"],
            "show_config_top_keys": ["include"],
        },
        {
            "args": [],
            "node_check": (
                "const m = await import('./dist/main.js');"
                "console.log(JSON.stringify({ total: m.total }));"
            ),
        },
    ], {
        "package.json": jdump({"name": "p5", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({
                "declaration": True,
                "rootDir": "${configDir}/src",
                "outDir": "${configDir}/dist",
                "paths": {
                    "@app/*": ["${configDir}/src/*"],
                },
            }),
            "include": ["${configDir}/src/**/*"],
        }),
        "src/types.ts": "export interface Pair { a: number; b: number; }\n",
        "src/util.ts": "import type { Pair } from '@app/types';\nexport function sum(p: Pair): number { return p.a + p.b; }\n",
        "src/main.ts": "import { sum } from './util.js';\nexport const total = sum({ a: 40, b: 2 });\n",
    })

    # 6. Extended base with ${configDir} across all supported path options (--showConfig parity)
    add("configdir", "extends-all-options-showconfig", [{
        "args": ["--showConfig"],
        "show_config_keys": [
            "baseUrl",
            "rootDir",
            "outDir",
            "declarationDir",
            "tsBuildInfoFile",
            "typeRoots",
            "rootDirs",
            "paths",
        ],
        "show_config_top_keys": ["include", "exclude"],
    }], {
        "configs/base.json": jdump({
            "compilerOptions": base_co({
                "declaration": True,
                "rootDir": "${configDir}/src",
                "outDir": "${configDir}/dist",
                "declarationDir": "${configDir}/types",
                "tsBuildInfoFile": "${configDir}/.cache/build.tsbuildinfo",
                "typeRoots": ["${configDir}/custom-types"],
                "rootDirs": ["${configDir}/src", "${configDir}/generated"],
                "paths": {
                    "@app/*": ["${configDir}/src/*"],
                },
            }),
            "include": ["${configDir}/src/**/*"],
            "exclude": ["${configDir}/src/ignored.ts"],
        }),
        "tsconfig.json": jdump({
            "extends": "./configs/base.json",
        }),
        "src/app.ts": "export const x: number = 1;\n",
    })

    # 7. Extended base with ${configDir}: compiles, emits declarationDir, honors exclude, live Node check
    add("configdir", "extends-compile-and-exclude", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/main.js');"
            "console.log(JSON.stringify({ total: m.total }));"
        ),
    }], {
        "package.json": jdump({"name": "p7", "type": "module"}),
        "configs/base.json": jdump({
            "compilerOptions": base_co({
                "declaration": True,
                "rootDir": "${configDir}/src",
                "outDir": "${configDir}/dist",
                "declarationDir": "${configDir}/types",
                "paths": {
                    "@app/*": ["${configDir}/src/*"],
                },
            }),
            "include": ["${configDir}/src/**/*"],
            "exclude": ["${configDir}/src/ignored.ts"],
        }),
        "tsconfig.json": jdump({
            "extends": "./configs/base.json",
        }),
        "src/types.ts": "export interface Box { value: number; }\n",
        "src/util.ts": "import type { Box } from '@app/types';\nexport function unbox(b: Box): number { return b.value + 2; }\n",
        "src/main.ts": "import { unbox } from './util.js';\nexport const total = unbox({ value: 40 });\n",
        "src/ignored.ts": "export const broken: number = 'must-be-excluded';\n",
    })

    # 8. Three-level extends chain preserves ${configDir} to final root config
    add("configdir", "three-level-extends", [
        {
            "args": ["--showConfig"],
            "show_config_keys": ["rootDir", "outDir", "paths"],
            "show_config_top_keys": ["include"],
        },
        {
            "args": [],
            "node_check": (
                "const m = await import('./dist/main.js');"
                "console.log(JSON.stringify({ out: m.out }));"
            ),
        },
    ], {
        "package.json": jdump({"name": "p8", "type": "module"}),
        "shared/grand.json": jdump({
            "compilerOptions": base_co({
                "declaration": True,
                "rootDir": "${configDir}/src",
                "outDir": "${configDir}/dist",
                "paths": {
                    "@app/*": ["${configDir}/src/*"],
                },
            }),
            "include": ["${configDir}/src/**/*"],
        }),
        "configs/base.json": jdump({
            "extends": "../shared/grand.json",
        }),
        "tsconfig.json": jdump({
            "extends": "./configs/base.json",
        }),
        "src/types.ts": "export type Num = number;\n",
        "src/main.ts": "import type { Num } from '@app/types';\nexport const out: Num = 42;\n",
    })

    # 9. ${configDir} in typeRoots + top-level files
    add("configdir", "typeroots-and-files", [{
        "args": [],
        "node_check": (
            "globalThis.CFG_GLOBAL = 41;"
            "const m = await import('./dist/app.js');"
            "console.log(JSON.stringify({ n: m.n }));"
        ),
    }], {
        "package.json": jdump({"name": "p9", "type": "module"}),
        "configs/base.json": jdump({
            "compilerOptions": base_co({
                "rootDir": "${configDir}/src",
                "outDir": "${configDir}/dist",
                "typeRoots": ["${configDir}/custom-types"],
                "types": ["myglobal"],
            }),
            "files": ["${configDir}/src/app.ts"],
        }),
        "tsconfig.json": jdump({
            "extends": "./configs/base.json",
        }),
        "custom-types/myglobal/index.d.ts": "declare const CFG_GLOBAL: number;\n",
        "src/app.ts": "export const n: number = CFG_GLOBAL + 1;\n",
        "src/unlisted.ts": "export const bad: number = 'not-in-files';\n",
    })

    # 10. Incremental build with ${configDir} tsBuildInfoFile + warm source edit
    add("incremental", "configdir-buildinfo-and-edit", [
        {
            "args": [],
            "check_exists": [".cache/build.tsbuildinfo"],
            "node_check": (
                "const m = await import('./dist/main.js');"
                "console.log(JSON.stringify({ v: m.v }));"
            ),
        },
        {
            "args": [],
            "edits": {
                "src/util.ts": "import type { Num } from '@app/types';\nexport function getVal(): Num { return 42; }\n",
            },
            "check_exists": [".cache/build.tsbuildinfo"],
            "node_check": (
                "const m = await import('./dist/main.js');"
                "console.log(JSON.stringify({ v: m.v }));"
            ),
        },
    ], {
        "package.json": jdump({"name": "p10", "type": "module"}),
        "configs/base.json": jdump({
            "compilerOptions": base_co({
                "incremental": True,
                "tsBuildInfoFile": "${configDir}/.cache/build.tsbuildinfo",
                "rootDir": "${configDir}/src",
                "outDir": "${configDir}/dist",
                "paths": {
                    "@app/*": ["${configDir}/src/*"],
                },
            }),
            "include": ["${configDir}/src/**/*"],
        }),
        "tsconfig.json": jdump({
            "extends": "./configs/base.json",
        }),
        "src/types.ts": "export type Num = number;\n",
        "src/util.ts": "import type { Num } from '@app/types';\nexport function getVal(): Num { return 41; }\n",
        "src/main.ts": "import { getVal } from './util.js';\nexport const v = getVal();\n",
    })

    # 11. Solution -b composite where lib & app share one ../configs/base.json with ${configDir}
    add("build", "solution-shared-configdir-base", [
        {
            "args": ["-b"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ out: m.run({ delta: 2 }) }));"
            ),
        },
        {
            "args": ["-b", "--force"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ out: m.run({ delta: 2 }) }));"
            ),
        },
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/edit-inherited-paths-target",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "configs/base.json": jdump({
                    "compilerOptions": base_co({
                        "noEmit": True,
                        "paths": {
                            "@lib/*": ["../real/*"],
                        },
                    }),
                }),
                "tsconfig.json": jdump({
                    "extends": "./configs/base.json",
                    "include": ["src/**/*"],
                }),
                "real/util.ts": "export const val: string = 'bad';\n",
                "src/app.ts": "import { val } from '@lib/util';\nexport const n: number = val;\n",
            },
            "phases": [
                {"name": "initial_type_error", "edits": None, "node_check": None},
                {
                    "name": "fix_inherited_target",
                    "edits": {"real/util.ts": "export const val: number = 42;\n"},
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/edit-base-config-paths",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "configs/base.json": jdump({
                    "compilerOptions": base_co({
                        "noEmit": True,
                        "paths": {
                            "@lib/*": ["../missing/*"],
                        },
                    }),
                }),
                "tsconfig.json": jdump({
                    "extends": "./configs/base.json",
                    "include": ["src/**/*"],
                }),
                "real/util.ts": "export const val: number = 42;\n",
                "src/app.ts": "import { val } from '@lib/util';\nexport const n: number = val;\n",
            },
            "phases": [
                {"name": "initial_missing_module", "edits": None, "node_check": None},
                {
                    "name": "fix_base_paths",
                    "edits": {
                        "configs/base.json": jdump({
                            "compilerOptions": base_co({
                                "noEmit": True,
                                "paths": {
                                    "@lib/*": ["../real/*"],
                                },
                            }),
                        }),
                    },
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/edit-configdir-source",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w3", "type": "module"}),
                "configs/base.json": jdump({
                    "compilerOptions": base_co({
                        "rootDir": "${configDir}/src",
                        "outDir": "${configDir}/dist",
                        "paths": {
                            "@app/*": ["${configDir}/src/*"],
                        },
                    }),
                    "include": ["${configDir}/src/**/*"],
                }),
                "tsconfig.json": jdump({
                    "extends": "./configs/base.json",
                }),
                "src/types.ts": "export type Num = number;\n",
                "src/util.ts": "import type { Num } from '@app/types';\nexport const val: Num = 41;\n",
                "src/main.ts": "import { val } from './util.js';\nexport const n: number = val;\n",
            },
            "phases": [
                {
                    "name": "initial_emit",
                    "edits": None,
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ n: m.n }));"
                    ),
                },
                {
                    "name": "update_source",
                    "edits": {"src/util.ts": "import type { Num } from '@app/types';\nexport const val: Num = 42;\n"},
                    "node_check": (
                        "const m = await import('./dist/main.js');"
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g43-{name}-{case['name']}-"))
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
                    if (step.get("show_config_keys") or step.get("show_config_top_keys")) and proc.returncode == 0:
                        parsed = json.loads(proc.stdout)
                        co_parsed = parsed.get("compilerOptions", {})
                        subset: dict = {}
                        for k in step.get("show_config_keys", []):
                            subset[k] = normalize_json_value(co_parsed.get(k), work_dir)
                        for k in step.get("show_config_top_keys", []):
                            subset[f"@{k}"] = normalize_json_value(parsed.get(k), work_dir)
                        show_cfg_subset = subset
                    exists_map = None
                    if step.get("check_exists"):
                        exists_map = {rel: (work_dir / rel).exists() for rel in step["check_exists"]}
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "emitted": emitted,
                        "show_config_subset": show_cfg_subset,
                        "exists_map": exists_map,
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
                    "classic_exists_map": c["exists_map"],
                    "native_exists_map": n["exists_map"],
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
                if step.get("show_config_keys") or step.get("show_config_top_keys"):
                    if h["show_config_subset"] != c["show_config_subset"] and h["show_config_subset"] != n["show_config_subset"]:
                        reasons.append(
                            f"showConfig mismatch: home={h['show_config_subset']} classic={c['show_config_subset']} native={n['show_config_subset']}"
                        )
                if step.get("check_exists"):
                    if h["exists_map"] != c["exists_map"] and h["exists_map"] != n["exists_map"]:
                        reasons.append(
                            f"exists_map mismatch: home={h['exists_map']} classic={c['exists_map']} native={n['exists_map']}"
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
    print(f"extends-paths-configdir matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g43-watch-{name}-"))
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
    print(f"extends-paths-configdir watch: {len(observations)} observations, {len(failures)} failures")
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
