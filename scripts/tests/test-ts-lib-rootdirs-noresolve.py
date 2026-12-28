#!/usr/bin/env python3
"""Goal 53 differential matrix and watch runner for lib, noLib, skipLibCheck, skipDefaultLibCheck, rootDirs, and noResolve parity."""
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

CONTROL = Path(__file__).with_name("test-ts-lib-rootdirs-noresolve-controls.json")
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


MINLIB_DTS = (
    "interface Array<T> { length: number; }\n"
    "interface Boolean {}\n"
    "interface CallableFunction extends Function {}\n"
    "interface Function {}\n"
    "interface IArguments {}\n"
    "interface NewableFunction extends Function {}\n"
    "interface Number {}\n"
    "interface Object {}\n"
    "interface RegExp {}\n"
    "interface String { length: number; }\n"
)


def matrix_cases() -> list[dict]:
    return [
        # 1. rootDirs virtual merged nested subdirs with declaration emit
        {
            "id": "rootdirs/virtual-merged-subdirs",
            "name": "rootdirs-nested",
            "files": {
                "package.json": jdump({"name": "c1", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "declaration": True,
                        "rootDirs": ["src", "generated"],
                        "rootDir": ".",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*", "generated/**/*"],
                }),
                "src/views/page.ts": "import { label } from './strings';\nexport const title: string = label;\n",
                "generated/views/strings.ts": "export const label: string = 'home';\n",
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 2. rootDirs inherited via extends + ${configDir} with .d.ts across virtual roots
        {
            "id": "rootdirs/extends-configdir-and-dts-import",
            "name": "rootdirs-extends",
            "files": {
                "package.json": jdump({"name": "c2", "type": "module"}),
                "base/tsconfig.base.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "declaration": True,
                        "rootDirs": ["${configDir}/src", "${configDir}/gen"],
                        "rootDir": "${configDir}",
                        "outDir": "${configDir}/dist",
                    },
                }),
                "tsconfig.json": jdump({
                    "extends": "./base/tsconfig.base.json",
                    "include": ["src/**/*", "gen/**/*"],
                }),
                "gen/api.d.ts": (
                    "export interface ApiItem { id: number; name: string; }\n"
                    "export declare function makeItem(id: number): ApiItem;\n"
                ),
                "src/use.ts": (
                    "import { makeItem, type ApiItem } from './api';\n"
                    "export function run(id: number): ApiItem { return makeItem(id); }\n"
                ),
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 3. skipLibCheck false reports .d.ts TS2717; skipLibCheck true suppresses .d.ts while checking .ts
        {
            "id": "skiplib/false-reports-and-true-suppresses-dts",
            "name": "skiplib-toggle",
            "files": {
                "package.json": jdump({"name": "c3", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"skipLibCheck": False}),
                    "include": ["src/**/*"],
                }),
                "src/bad.d.ts": (
                    "export interface A { x: number; }\n"
                    "export interface A { x: string; }\n"
                ),
                "src/main.ts": (
                    "import type { A } from './bad';\n"
                    "export const a: A = { x: 1 };\n"
                ),
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ x: m.a.x }));"
                    ),
                },
                {
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({"skipLibCheck": True}),
                            "include": ["src/**/*"],
                        }),
                        "src/main.ts": (
                            "import type { A } from './bad';\n"
                            "export const a: A = { x: 1 };\n"
                            "export const err: number = 'bad';\n"
                        ),
                    },
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ x: m.a.x, err: m.err }));"
                    ),
                },
            ],
        },
        # 4. skipDefaultLibCheck + /// <reference no-default-lib="true"/> does not emit false TS2726
        {
            "id": "skiplib/skip-default-lib-check-and-no-default-lib",
            "name": "skiplib-default-lib",
            "files": {
                "package.json": jdump({"name": "c4", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"skipDefaultLibCheck": True}),
                    "include": ["src/**/*"],
                }),
                "src/fakelib.d.ts": (
                    "/// <reference no-default-lib=\"true\"/>\n"
                    "interface Dup { x: number; }\n"
                    "interface Dup { x: string; }\n"
                ),
                "src/main.ts": "export const x: number = 7;\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ x: m.x }));"
                    ),
                },
            ],
        },
        # 5. noResolve ignores imports and /// <reference path> without false TS6053
        {
            "id": "noresolve/ignores-import-and-ref-path",
            "name": "noresolve-ignore",
            "files": {
                "package.json": jdump({"name": "c5", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"noResolve": True}),
                    "files": ["src/main.ts"],
                }),
                "src/dep.ts": "export const x = 1;\n",
                "src/ref.d.ts": "declare const REF_VAL: number;\n",
                "src/main.ts": (
                    "/// <reference path=\"./ref.d.ts\" />\n"
                    "import { x } from './dep';\n"
                    "export const y = x + REF_VAL;\n"
                ),
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 6. noResolve allows explicitly listed files[] to compile and run cleanly
        {
            "id": "noresolve/explicit-files-compile-cleanly",
            "name": "noresolve-explicit",
            "files": {
                "package.json": jdump({"name": "c6", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"noResolve": True}),
                    "files": ["src/dep.ts", "src/main.ts"],
                }),
                "src/dep.ts": "export const x: number = 10;\n",
                "src/main.ts": "import { x } from './dep.js';\nexport const y: number = x + 1;\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ y: m.y }));"
                    ),
                },
            ],
        },
        # 7. noLib reports TS2318 missing global types, then succeeds with custom minimal lib.d.ts
        {
            "id": "nolib/ts2318-and-custom-minlib",
            "name": "nolib-minlib",
            "files": {
                "package.json": jdump({"name": "c7", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"noLib": True}),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export const xs: number[] = [1, 2];\nexport const n: number = xs.length;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {
                    "edits": {"src/minlib.d.ts": MINLIB_DTS},
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ n: m.n }));"
                    ),
                },
            ],
        },
        # 8. lib ES2020 emits TS2550 for Array.prototype.at & Object.hasOwn; CLI --lib es2022 unlocks them
        {
            "id": "lib/es2020-ts2550-and-cli-es2022-override",
            "name": "lib-es2020-es2022",
            "files": {
                "package.json": jdump({"name": "c8", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"target": "ES2020", "lib": ["ES2020"]}),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": (
                    "export const x = [1, 2, 3].at(-1);\n"
                    "export const y = Object.hasOwn({ a: 1 }, 'a');\n"
                ),
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ x: m.x, y: m.y }));"
                    ),
                },
                {
                    "args": ["-p", "tsconfig.json", "--lib", "es2022"],
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ x: m.x, y: m.y }));"
                    ),
                },
            ],
        },
        # 9. CLI overrides (--skipLibCheck, --noResolve, --lib) + --showConfig
        {
            "id": "cli/overrides-and-showconfig",
            "name": "cli-overrides",
            "files": {
                "package.json": jdump({"name": "c9", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"target": "ES2020", "skipLibCheck": False, "noResolve": False}),
                    "include": ["src/**/*"],
                }),
                "src/bad.d.ts": (
                    "export interface A { x: number; }\n"
                    "export interface A { x: string; }\n"
                ),
                "src/main.ts": "import type { A } from './bad';\nexport const a: A = { x: 9 };\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json", "--skipLibCheck"],
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ x: m.a.x }));"
                    ),
                },
                {
                    "args": ["-p", "tsconfig.json", "--skipLibCheck", "--noResolve", "--lib", "es2020,dom", "--showConfig"],
                    "show_config_keys": ["skipLibCheck", "noResolve", "lib"],
                },
            ],
        },
        # 10. Incremental rebuild: lib ES2020 TS2550 -> upgrade lib to ES2022 -> clean rebuild
        {
            "id": "incremental/update-lib-and-rebuild",
            "name": "incremental-lib",
            "files": {
                "package.json": jdump({"name": "c10", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"target": "ES2020", "lib": ["ES2020"], "incremental": True}),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": "export const last = [10, 20, 30].at(-1);\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({"target": "ES2020", "lib": ["ES2022"], "incremental": True}),
                            "include": ["src/**/*"],
                        }),
                    },
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ last: m.last }));"
                    ),
                },
            ],
        },
        # 11. Composite `-b` solution with skipLibCheck in lib and lib: ["ES2022"] in app
        {
            "id": "build/composite-solution-lib-and-skiplib",
            "name": "build-composite",
            "files": {
                "package.json": jdump({"name": "c11", "type": "module"}),
                "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True, "skipLibCheck": True}),
                    "include": ["src/**/*"],
                }),
                "lib/src/bad.d.ts": (
                    "export interface Dup { k: number; }\n"
                    "export interface Dup { k: string; }\n"
                ),
                "lib/src/lib.ts": "export const nums: number[] = [4, 8, 15];\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True, "target": "ES2020", "lib": ["ES2022"]}),
                    "references": [{"path": "../lib"}],
                    "include": ["src/**/*"],
                }),
                "app/src/main.ts": (
                    "import { nums } from '../../lib/dist/lib.js';\n"
                    "export const tail = nums.at(-1);\n"
                    "export const has = Object.hasOwn({ tail }, 'tail');\n"
                ),
            },
            "steps": [
                {
                    "args": ["-b", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./app/dist/main.js');"
                        "console.log(JSON.stringify({ tail: m.tail, has: m.has }));"
                    ),
                },
            ],
        },
    ]


def watch_cases() -> list[dict]:
    return [
        # 1. Watch: lib ES2020 TS2550 -> config edit to ES2022 -> clean
        {
            "id": "watch/lib-es2020-to-es2022-config-edit",
            "args": ["-p", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w1", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"target": "ES2020", "lib": ["ES2020"]}),
                    "include": ["src/**/*"],
                }),
                "src/main.ts": (
                    "export const last = [1, 2, 3].at(-1);\n"
                    "export const own = Object.hasOwn({ a: 1 }, 'a');\n"
                ),
            },
            "phases": [
                {"name": "initial_es2020_ts2550", "edits": None, "node_check": None},
                {
                    "name": "config_upgrade_es2022",
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({"target": "ES2020", "lib": ["ES2022"]}),
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ last: m.last, own: m.own }));"
                    ),
                },
            ],
        },
        # 2. Watch: noResolve true (TS2307+TS2304, no TS6053) -> config edit noResolve false -> clean
        {
            "id": "watch/noresolve-config-recovery",
            "args": ["-p", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w2", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"noResolve": True}),
                    "files": ["src/main.ts"],
                }),
                "src/dep.ts": "export const x: number = 5;\n",
                "src/ref.d.ts": "declare const REF_VAL: number;\n",
                "src/main.ts": (
                    "/// <reference path=\"./ref.d.ts\" />\n"
                    "import { x } from './dep.js';\n"
                    "export const out = x + (typeof REF_VAL === 'number' ? REF_VAL : 1);\n"
                ),
            },
            "phases": [
                {"name": "initial_noresolve_errors", "edits": None, "node_check": None},
                {
                    "name": "disable_noresolve_clean",
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({"noResolve": False}),
                            "files": ["src/main.ts"],
                        }),
                    },
                    "node_check": (
                        "const m = await import('./dist/main.js');"
                        "console.log(JSON.stringify({ out: m.out }));"
                    ),
                },
            ],
        },
        # 3. Watch: composite `-b -w` app lib ES2020 TS2550 -> upgrade app lib to ES2022 -> clean
        {
            "id": "watch/build-solution-lib-upgrade",
            "args": ["-b", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w3", "type": "module"}),
                "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True, "skipLibCheck": True}),
                    "include": ["src/**/*"],
                }),
                "lib/src/bad.d.ts": (
                    "export interface Dup { k: number; }\n"
                    "export interface Dup { k: string; }\n"
                ),
                "lib/src/lib.ts": "export const nums: number[] = [7, 14];\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True, "target": "ES2020", "lib": ["ES2020"]}),
                    "references": [{"path": "../lib"}],
                    "include": ["src/**/*"],
                }),
                "app/src/main.ts": (
                    "import { nums } from '../../lib/dist/lib.js';\n"
                    "export const tail = nums.at(-1);\n"
                ),
            },
            "phases": [
                {"name": "initial_app_ts2550", "edits": None, "node_check": None},
                {
                    "name": "upgrade_app_lib_es2022",
                    "edits": {
                        "app/tsconfig.json": jdump({
                            "compilerOptions": base_co({"composite": True, "declaration": True, "target": "ES2020", "lib": ["ES2022"]}),
                            "references": [{"path": "../lib"}],
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": (
                        "const m = await import('./app/dist/main.js');"
                        "console.log(JSON.stringify({ tail: m.tail }));"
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g53-{name}-{case['name']}-"))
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
    print(f"lib-rootdirs-noresolve matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g53-watch-{name}-"))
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
    print(f"lib-rootdirs-noresolve watch: {len(observations)} observations, {len(failures)} failures")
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
