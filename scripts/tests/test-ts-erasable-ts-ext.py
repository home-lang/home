#!/usr/bin/env python3
"""Goal 54 differential matrix and watch runner for erasableSyntaxOnly (TS1294) and allowImportingTsExtensions (TS5096/TS5097) parity."""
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

CONTROL = Path(__file__).with_name("test-ts-erasable-ts-ext-controls.json")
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
        # 1. erasableSyntaxOnly rejects enum, const enum, runtime namespace, nested runtime namespace,
        # all parameter property modifiers, and angle-bracket assertions while allowing ambient & type-only forms
        {
            "id": "erasable/enum-namespace-paramprop-assertion",
            "name": "erasable-constructs",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g54-1", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"erasableSyntaxOnly": True, "noEmit": True}),
                    "include": ["src/**/*"],
                }),
                "src/ambient.d.ts": (
                    "declare enum DtsEnum { A = 1 }\n"
                    "declare const enum DtsConstEnum { B = 2 }\n"
                    "declare namespace DtsNs { export const z: number; }\n"
                ),
                "src/main.ts": (
                    "enum Color { Red, Blue }\n"
                    "const enum Dir { Up = 1 }\n"
                    "declare enum AmbEnum { X = 1 }\n"
                    "declare const enum AmbConstEnum { Y = 2 }\n"
                    "namespace RuntimeNs { export const x = 1; }\n"
                    "namespace TypeOnlyNs { export interface I { a: number; } export type T = string; }\n"
                    "namespace NestedNs { export namespace Inner { export const k = 2; } }\n"
                    "namespace NestedTypeOnly { export namespace Inner { export type U = number; } }\n"
                    "declare namespace AmbNs { export const y: number; }\n"
                    "class C {\n"
                    "  constructor(public a: number, private b: string, protected c: boolean, readonly d: number, e: number) {\n"
                    "    void e;\n"
                    "  }\n"
                    "}\n"
                    "const cast1 = <number>1;\n"
                    "const cast2 = 1 as number;\n"
                    "const sat = 1 satisfies number;\n"
                    "export { Color, Dir, RuntimeNs, NestedNs, C, cast1, cast2, sat };\n"
                ),
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 2. erasableSyntaxOnly under CommonJS flags import = require, import type = require,
        # import-equals aliases, export import aliases, and export = with TS1294 (and NO false TS1202)
        {
            "id": "erasable/commonjs-import-export-equals",
            "name": "erasable-cjs-eq",
            "native_parity": True,
            "files": {
                "tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "CommonJS",
                        "strict": True,
                        "erasableSyntaxOnly": True,
                        "noEmit": True,
                    },
                    "include": ["src/**/*"],
                }),
                "src/dep.ts": "export const depVal = 42;\n",
                "src/exp_eq.ts": "const v = 1;\nexport = v;\n",
                "src/main.ts": (
                    "import dep = require(\"./dep\");\n"
                    "import type depT = require(\"./dep\");\n"
                    "namespace TypeNs { export interface I { a: number; } }\n"
                    "import AliasI = TypeNs.I;\n"
                    "export import ExportAliasI = TypeNs.I;\n"
                    "export type Use = AliasI | ExportAliasI | typeof depT;\n"
                    "export { dep };\n"
                ),
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 3. erasableSyntaxOnly under ESM emits BOTH TS1202 and TS1294 on import = require
        {
            "id": "erasable/esm-import-require-ts1202-and-ts1294",
            "name": "erasable-esm-req",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g54-3", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"erasableSyntaxOnly": True, "noEmit": True}),
                    "include": ["src/**/*"],
                }),
                "src/dep.ts": "export const depVal = 1;\n",
                "src/main.ts": (
                    "import dep = require(\"./dep\");\n"
                    "import type depT = require(\"./dep\");\n"
                    "export type X = typeof depT;\n"
                    "export { dep };\n"
                ),
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 4. Clean erasable TS compiles & runs in Node; adding enum + --noEmitOnError blocks emit
        {
            "id": "erasable/clean-emit-and-no-emit-on-error",
            "name": "erasable-clean-block",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g54-4", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"erasableSyntaxOnly": True, "declaration": True}),
                    "include": ["src/**/*"],
                }),
                "src/types.ts": "export interface Item { id: number; tag: string; }\n",
                "src/main.ts": (
                    "import type { Item } from './types.js';\n"
                    "export class Box {\n"
                    "  value: number;\n"
                    "  constructor(value: number) { this.value = value; }\n"
                    "}\n"
                    "export const item = { id: 7, tag: 'ok' } satisfies Item;\n"
                    "export const num = item.id as number;\n"
                ),
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": "import { Box, item, num } from './dist/main.js'; console.log(JSON.stringify({ v: new Box(num).value, tag: item.tag }));",
                },
                {
                    "args": ["-p", "tsconfig.json", "--noEmitOnError"],
                    "clean_dist": True,
                    "edits": {
                        "src/main.ts": "export enum Bad { A = 1 }\nexport const x = Bad.A;\n",
                    },
                },
            ],
        },
        # 5. CLI --erasableSyntaxOnly + --showConfig override
        {
            "id": "erasable/cli-override-and-showconfig",
            "name": "erasable-cli",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g54-5", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co(),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export enum Flag { On = 1 }\nexport const value: number = Flag.On;\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json", "--erasableSyntaxOnly", "--showConfig"],
                    "show_config_keys": ["erasableSyntaxOnly"],
                },
                {
                    "args": ["-p", "tsconfig.json", "--erasableSyntaxOnly"],
                    "node_check": "import { value } from './dist/main.js'; console.log(JSON.stringify({ value }));",
                },
            ],
        },
        # 6. allowImportingTsExtensions: TS5097 on static import, value re-export, export *, export * as, dynamic import
        #    while allowing import type & export type; CLI --allowImportingTsExtensions clears all 5 TS5097s
        {
            "id": "ts_ext/ts5097-imports-reexports-and-cli",
            "name": "ts-ext-5097",
            "native_parity": False,
            "files": {
                "package.json": jdump({"name": "g54-6", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"jsx": "preserve", "noEmit": True}),
                    "include": ["src/**/*"],
                }),
                "src/dep.ts": "export const x = 1;\nexport type T = number;\n",
                "src/comp.tsx": "export const Comp = () => 1;\n",
                "src/main.ts": (
                    "import { x } from \"./dep.ts\";\n"
                    "import type { T } from \"./dep.ts\";\n"
                    "export type { T as TOut } from \"./dep.ts\";\n"
                    "export { Comp } from \"./comp.tsx\";\n"
                    "export * from \"./dep.ts\";\n"
                    "export * as ns from \"./dep.ts\";\n"
                    "export const load = () => import(\"./dep.ts\");\n"
                    "export const y: T = x;\n"
                ),
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {"args": ["-p", "tsconfig.json", "--allowImportingTsExtensions"]},
            ],
        },
        # 7. allowImportingTsExtensions TS5096 anchored in tsconfig.json, cleared by --emitDeclarationOnly --declaration
        {
            "id": "ts_ext/ts5096-config-anchor-and-emit-decl-only",
            "name": "ts-ext-5096",
            "native_parity": False,
            "files": {
                "package.json": jdump({"name": "g54-7", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"allowImportingTsExtensions": True}),
                    "include": ["src/**/*"],
                }),
                "src/dep.ts": "export const x: number = 9;\n",
                "src/main.ts": "import { x } from \"./dep.ts\";\nexport const y: number = x + 1;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {"args": ["-p", "tsconfig.json", "--declaration", "--emitDeclarationOnly"]},
            ],
        },
        # 8. allowImportingTsExtensions + rewriteRelativeImportExtensions emits runnable ESM JS
        {
            "id": "ts_ext/rewrite-relative-import-extensions-and-node",
            "name": "ts-ext-rewrite",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g54-8", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({
                        "allowImportingTsExtensions": True,
                        "rewriteRelativeImportExtensions": True,
                        "erasableSyntaxOnly": True,
                    }),
                    "include": ["src/**/*"],
                }),
                "src/dep.ts": "export const base: number = 20;\n",
                "src/reexport.ts": "export { base } from \"./dep.ts\";\n",
                "src/main.ts": (
                    "import { base } from \"./reexport.ts\";\n"
                    "export const total: number = base + 22;\n"
                ),
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": "import { total } from './dist/main.js'; console.log(JSON.stringify({ total }));",
                },
            ],
        },
        # 9. extends inherits both erasableSyntaxOnly and allowImportingTsExtensions
        {
            "id": "extends/inherited-erasable-and-ts-ext",
            "name": "extends-both",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g54-9", "type": "module"}),
                "tsconfig.base.json": jdump({
                    "compilerOptions": base_co({
                        "erasableSyntaxOnly": True,
                        "allowImportingTsExtensions": True,
                        "noEmit": True,
                    }),
                }),
                "tsconfig.json": jdump({
                    "extends": "./tsconfig.base.json",
                    "include": ["src/**/*"],
                }),
                "src/dep.ts": "export const v: number = 5;\n",
                "src/main.ts": (
                    "import { v } from \"./dep.ts\";\n"
                    "enum Bad { A = 1 }\n"
                    "export const out: number = v + Bad.A;\n"
                ),
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 10. incremental + noEmitOnError recovery from TS1294 to clean emit + Node check
        {
            "id": "incremental/tsbuildinfo-erasable-recovery",
            "name": "inc-erasable",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g54-10", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({
                        "incremental": True,
                        "tsBuildInfoFile": "dist/app.tsbuildinfo",
                        "erasableSyntaxOnly": True,
                        "noEmitOnError": True,
                    }),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export enum Mode { Fast = 1 }\nexport const m = Mode.Fast;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {
                    "args": ["-p", "tsconfig.json"],
                    "edits": {
                        "src/main.ts": "export const Mode = { Fast: 1 } as const;\nexport const m: number = Mode.Fast;\n",
                    },
                    "node_check": "import { m } from './dist/main.js'; console.log(JSON.stringify({ m }));",
                },
            ],
        },
        # 11. -b composite solution with erasableSyntaxOnly + allowImportingTsExtensions + rewriteRelativeImportExtensions
        {
            "id": "build/composite-solution-erasable-and-ts-ext",
            "name": "build-erasable",
            "native_parity": True,
            "files": {
                "package.json": jdump({"name": "g54-11", "type": "module"}),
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
                        "composite": True,
                        "declaration": True,
                        "erasableSyntaxOnly": True,
                        "allowImportingTsExtensions": True,
                        "rewriteRelativeImportExtensions": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                }),
                "lib/src/helper.ts": "export const step: number = 4;\n",
                "lib/src/lib.ts": "import { step } from './helper.ts';\nexport const base: number = step * 3;\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "composite": True,
                        "declaration": True,
                        "erasableSyntaxOnly": True,
                        "allowImportingTsExtensions": True,
                        "rewriteRelativeImportExtensions": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                    "references": [{"path": "../lib"}],
                }),
                "app/src/main.ts": "import { base } from '../../lib/dist/lib.js';\nexport const answer: number = base + 1;\n",
            },
            "steps": [
                {
                    "args": ["-b"],
                    "node_check": "import { answer } from './app/dist/main.js'; console.log(JSON.stringify({ answer }));",
                },
            ],
        },
    ]


def watch_cases() -> list[dict]:
    return [
        # 1. Watch recovery from TS1294 enum to erasable const object
        {
            "id": "watch/erasable-edit-recovery",
            "native_parity": True,
            "args": ["-p", "tsconfig.json", "--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w54-1", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"erasableSyntaxOnly": True, "noEmitOnError": True}),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export enum Mode { Fast = 1 }\nexport const m = Mode.Fast;\n",
            },
            "phases": [
                {"name": "initial_ts1294", "edits": None, "node_check": None},
                {
                    "name": "recover_erasable",
                    "edits": {
                        "src/main.ts": "export const Mode = { Fast: 1 } as const;\nexport const m: number = Mode.Fast;\n",
                    },
                    "node_check": "import { m } from './dist/main.js'; console.log(JSON.stringify({ m }));",
                },
            ],
        },
        # 2. Watch tsconfig.json toggle enabling allowImportingTsExtensions + rewriteRelativeImportExtensions
        {
            "id": "watch/ts-ext-config-toggle",
            "native_parity": True,
            "args": ["-p", "tsconfig.json", "--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w54-2", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"noEmitOnError": True}),
                    "include": ["src/**/*"],
                }),
                "src/dep.ts": "export const x: number = 15;\n",
                "src/main.ts": "export { x } from './dep.ts';\n",
            },
            "phases": [
                {"name": "initial_ts5097", "edits": None, "node_check": None},
                {
                    "name": "enable_allow_and_rewrite",
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({
                                "allowImportingTsExtensions": True,
                                "rewriteRelativeImportExtensions": True,
                                "noEmitOnError": True,
                            }),
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": "import { x } from './dist/main.js'; console.log(JSON.stringify({ x }));",
                },
            ],
        },
        # 3. -b --watch composite solution recovery from parameter property TS1294
        {
            "id": "watch/build-solution-erasable-recovery",
            "native_parity": True,
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w54-3", "type": "module"}),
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
                        "composite": True,
                        "declaration": True,
                        "erasableSyntaxOnly": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": "export class Counter { constructor(public count: number) {} }\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "composite": True,
                        "declaration": True,
                        "erasableSyntaxOnly": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                    "references": [{"path": "../lib"}],
                }),
                "app/src/main.ts": "import { Counter } from '../../lib/dist/lib.js';\nexport const total: number = new Counter(8).count + 1;\n",
            },
            "phases": [
                {"name": "initial_param_prop_ts1294", "edits": None, "node_check": None},
                {
                    "name": "recover_explicit_field",
                    "edits": {
                        "lib/src/lib.ts": "export class Counter {\n  count: number;\n  constructor(count: number) { this.count = count; }\n}\n",
                    },
                    "node_check": "import { total } from './app/dist/main.js'; console.log(JSON.stringify({ total }));",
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g54-{name}-{case['name']}-"))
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

        native_parity = bool(case.get("native_parity", False))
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
                if native_parity:
                    if h["diagnostics"] != n["diagnostics"]:
                        reasons.append(f"diagnostics mismatch vs native: home={h['diagnostics']} native={n['diagnostics']}")
                    if normalize_emitted(h["emitted"]) != normalize_emitted(n["emitted"]):
                        reasons.append(f"emitted mismatch vs native: home={h['emitted']} native={n['emitted']}")
                    if step.get("show_config_keys") and h["show_config_subset"] != n["show_config_subset"]:
                        reasons.append(f"showConfig mismatch vs native: home={h['show_config_subset']} native={n['show_config_subset']}")
                    if h["node_check"] is not None:
                        if h["node_check"] != n["node_check"]:
                            reasons.append(f"node_check mismatch vs native: home={h['node_check']} native={n['node_check']}")
                        if h["node_check"]["exit"] != 0:
                            reasons.append(f"node_check exited non-zero: {h['node_check']}")
                else:
                    if h["diagnostics"] != c["diagnostics"] and h["diagnostics"] != n["diagnostics"]:
                        reasons.append(f"diagnostics mismatch: home={h['diagnostics']} classic={c['diagnostics']} native={n['diagnostics']}")
                    if normalize_emitted(h["emitted"]) != normalize_emitted(c["emitted"]) and normalize_emitted(h["emitted"]) != normalize_emitted(n["emitted"]):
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
    print(f"erasable-ts-ext matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g54-watch-{name}-"))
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

        native_parity = bool(case.get("native_parity", False))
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
                if native_parity:
                    if h["diagnostics"] != n["diagnostics"]:
                        reasons.append(f"diagnostics mismatch vs native: home={h['diagnostics']} native={n['diagnostics']}")
                    if normalize_emitted(h["emitted"]) != normalize_emitted(n["emitted"]):
                        reasons.append(f"emitted mismatch vs native: home={h['emitted']} native={n['emitted']}")
                    if h["node_check"] is not None:
                        if h["node_check"] != n["node_check"]:
                            reasons.append(f"node_check mismatch vs native: home={h['node_check']} native={n['node_check']}")
                        if h["node_check"]["exit"] != 0:
                            reasons.append(f"node_check exited non-zero: {h['node_check']}")
                else:
                    if h["diagnostics"] != c["diagnostics"] and h["diagnostics"] != n["diagnostics"]:
                        reasons.append(f"diagnostics mismatch: home={h['diagnostics']} classic={c['diagnostics']} native={n['diagnostics']}")
                    if normalize_emitted(h["emitted"]) != normalize_emitted(c["emitted"]) and normalize_emitted(h["emitted"]) != normalize_emitted(n["emitted"]):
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
    print(f"erasable-ts-ext watch: {len(observations)} observations, {len(failures)} failures")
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
