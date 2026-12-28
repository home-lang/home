#!/usr/bin/env python3
"""Goal 47 differential matrix and watch runner for verbatimModuleSyntax & isolatedModules diagnostics and JS type-only elision parity."""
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

CONTROL = Path(__file__).with_name("test-ts-verbatim-isolated-modules-controls.json")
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
        "declaration": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        co.update(extra)
    return co


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(cat: str, name: str, steps: list[dict], files: dict[str, str]) -> None:
        cases.append({"id": f"{cat}/{name}", "name": name, "files": files, "steps": steps})

    # 1. verbatimModuleSyntax: named type import (TS1484) + direct type re-export (TS1205)
    add("verbatim", "named-and-reexport-errors", [{"args": []}], {
        "package.json": jdump({"name": "v1", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"verbatimModuleSyntax": True}), "include": ["src/**/*"]}),
        "src/types.ts": "export interface Foo { a: number }\nexport const val = 1;\n",
        "src/a.ts": (
            "import { Foo, val } from './types.js';\n"
            "export { Foo } from './types.js';\n"
            "export const x: Foo = { a: val };\n"
        ),
    })

    # 2. verbatimModuleSyntax: inline `type` specifiers clean + runtime Node check
    add("verbatim", "inline-type-specifiers-clean", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ x: m.x, val: m.val }));"
        ),
    }], {
        "package.json": jdump({"name": "v2", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"verbatimModuleSyntax": True}), "include": ["src/**/*"]}),
        "src/types.ts": "export interface Foo { a: number }\nexport const val = 7;\n",
        "src/a.ts": (
            "import { type Foo, val } from './types.js';\n"
            "export { type Foo, val } from './types.js';\n"
            "export const x: Foo = { a: val };\n"
        ),
    })

    # 3. verbatimModuleSyntax: default type import TS1484 + `import type Def` fix + Node check
    add("verbatim", "default-type-import-and-fix", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/good.js');"
            "console.log(JSON.stringify({ d: m.d }));"
        ),
    }], {
        "package.json": jdump({"name": "v3", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"verbatimModuleSyntax": True}), "include": ["src/**/*"]}),
        "src/def.ts": "export default interface Def { k: string }\n",
        "src/bad.ts": "import Def from './def.js';\nexport const d: Def = { k: 'a' };\n",
        "src/good.ts": "import type Def from './def.js';\nexport const d: Def = { k: 'ok' };\n",
    })

    # 4. verbatimModuleSyntax: class through `export type` barrel -> TS1485 + TS1448
    add("verbatim", "barrel-class-export-type", [{"args": []}], {
        "package.json": jdump({"name": "v4", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"verbatimModuleSyntax": True}), "include": ["src/**/*"]}),
        "src/cls.ts": "export class Box { v = 1; }\n",
        "src/barrel.ts": "export type { Box } from './cls.js';\n",
        "src/use.ts": "import { Box } from './barrel.js';\nexport type B = Box;\n",
        "src/re.ts": "export { Box } from './barrel.js';\n",
    })

    # 5. verbatimModuleSyntax: preserves unused value import + local interface re-export TS1205
    add("verbatim", "preserves-unused-value-and-local-type-reexport", [{"args": []}], {
        "package.json": jdump({"name": "v5", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"verbatimModuleSyntax": True}), "include": ["src/**/*"]}),
        "src/side.ts": "export const side = 1;\n",
        "src/keep.ts": "import { side } from './side.js';\nexport const n = 1;\n",
        "src/local.ts": "interface Local { x: number }\nexport { Local };\n",
    })

    # 6. isolatedModules: direct + local re-export TS1205 + JS elision + Node check
    add("isolated", "direct-and-local-reexport-elision", [{
        "args": [],
        "node_check": (
            "const r = await import('./dist/re.js');"
            "const d = await import('./dist/direct.js');"
            "console.log(JSON.stringify({ v: r.v, dKeys: Object.keys(d) }));"
        ),
    }], {
        "package.json": jdump({"name": "i1", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"isolatedModules": True}), "include": ["src/**/*"]}),
        "src/types.ts": "export interface I { x: number }\nexport const v = 42;\n",
        "src/re.ts": "import { I, v } from './types.js';\nexport { I, v };\n",
        "src/direct.ts": "export { I } from './types.js';\n",
    })

    # 7. isolatedModules: `export const enum` allowed + preserved IIFE + ambient const enum TS2748 (no false TS1205)
    add("isolated", "const-enum-and-ambient-const-enum", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/local.js');"
            "console.log(JSON.stringify({ a: m.E.A, x: m.x }));"
        ),
    }], {
        "package.json": jdump({"name": "i2", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"isolatedModules": True}), "include": ["src/**/*"]}),
        "src/local.ts": "export const enum E { A = 1 }\nexport const x = E.A;\n",
        "src/ambient.d.ts": "export declare const enum D { B = 2 }\n",
        "src/consumer.ts": "import { D } from './ambient.js';\nexport const b = D.B;\n",
    })

    # 8. isolatedModules: barrel `export type` re-export TS1205 + local interface elision
    add("isolated", "barrel-type-reexport-and-local-interface", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/local.js');"
            "console.log(JSON.stringify({ v: m.v }));"
        ),
    }], {
        "package.json": jdump({"name": "i3", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"isolatedModules": True}), "include": ["src/**/*"]}),
        "src/t.ts": "export interface T { a: number }\n",
        "src/barrel.ts": "export type { T } from './t.js';\n",
        "src/re.ts": "export { T } from './barrel.js';\n",
        "src/local.ts": "interface Local { x: number }\nconst v = 9;\nexport { Local, v };\n",
    })

    # 9. default mode: local & remote type-only export elision + Node runtime check
    add("default", "local-and-remote-type-elision", [{
        "args": [],
        "node_check": (
            "const a = await import('./dist/a.js');"
            "const b = await import('./dist/b.js');"
            "console.log(JSON.stringify({ v: a.v, val: b.val }));"
        ),
    }], {
        "package.json": jdump({"name": "d1", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/types.ts": "export interface I { a: number }\nexport const val = 5;\n",
        "src/a.ts": "interface Local { x: number }\nconst v = 3;\nexport { Local, v };\n",
        "src/b.ts": "export { I, val } from './types.js';\n",
    })

    # 10. CLI overrides + --showConfig (2 steps)
    add("cli", "verbatim-and-isolated-overrides-and-showconfig", [
        {
            "args": ["--verbatimModuleSyntax", "false"],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ x: m.x }));"
            ),
        },
        {
            "args": ["--verbatimModuleSyntax", "false", "--isolatedModules", "true", "--showConfig"],
            "show_config_keys": ["verbatimModuleSyntax", "isolatedModules", "declaration"],
        },
    ], {
        "package.json": jdump({"name": "c1", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"verbatimModuleSyntax": True}), "include": ["src/**/*"]}),
        "src/types.ts": "export interface Foo { a: number }\n",
        "src/a.ts": "import { Foo } from './types.js';\nexport const x: Foo = { a: 1 };\n",
    })

    # 11. Incremental rebuild fixing TS1205 under verbatimModuleSyntax (2 steps)
    add("incremental", "toggle-type-reexport-and-rebuild", [
        {"args": []},
        {
            "args": [],
            "edits": {
                "src/a.ts": (
                    "import { type Foo, val } from './types.js';\n"
                    "export { type Foo } from './types.js';\n"
                    "export const x: Foo = { a: val };\n"
                ),
            },
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ x: m.x }));"
            ),
        },
    ], {
        "package.json": jdump({"name": "inc1", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({
                "verbatimModuleSyntax": True,
                "incremental": True,
                "tsBuildInfoFile": "dist/project.tsbuildinfo",
            }),
            "include": ["src/**/*"],
        }),
        "src/types.ts": "export interface Foo { a: number }\nexport const val = 11;\n",
        "src/a.ts": (
            "import { type Foo, val } from './types.js';\n"
            "export { Foo } from './types.js';\n"
            "export const x: Foo = { a: val };\n"
        ),
    })

    # 12. Composite -b solution with verbatimModuleSyntax (2 steps)
    add("build", "composite-solution-verbatim-lib-and-app", [
        {
            "args": ["-b", "tsconfig.json"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ user: m.user }));"
            ),
        },
        {
            "args": ["-b", "tsconfig.json"],
            "edits": {
                "app/src/main.ts": (
                    "import { User, makeUser } from '../../lib/dist/lib.js';\n"
                    "export const user: User = makeUser(2);\n"
                ),
            },
        },
    ], {
        "package.json": jdump({"name": "sol1", "type": "module"}),
        "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
        "lib/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "verbatimModuleSyntax": True}),
            "include": ["src/**/*"],
        }),
        "lib/src/lib.ts": (
            "export interface User { id: number }\n"
            "export function makeUser(id: number): User { return { id }; }\n"
        ),
        "app/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "verbatimModuleSyntax": True}),
            "references": [{"path": "../lib"}],
            "include": ["src/**/*"],
        }),
        "app/src/main.ts": (
            "import { type User, makeUser } from '../../lib/dist/lib.js';\n"
            "export const user: User = makeUser(1);\n"
        ),
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        # 1. Watch: verbatimModuleSyntax TS1484 -> inline `type` fix + Node check
        {
            "id": "watch/verbatim-import-fix-and-break",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w1", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co({"verbatimModuleSyntax": True}), "include": ["src/**/*"]}),
                "src/types.ts": "export interface Foo { a: number }\nexport const val = 3;\n",
                "src/a.ts": "import { Foo, val } from './types.js';\nexport const x: Foo = { a: val };\n",
            },
            "phases": [
                {"name": "initial_ts1484", "edits": None, "node_check": None},
                {
                    "name": "fix_inline_type",
                    "edits": {
                        "src/a.ts": "import { type Foo, val } from './types.js';\nexport const x: Foo = { a: val };\n",
                    },
                    "node_check": (
                        "const m = await import('./dist/a.js');"
                        "console.log(JSON.stringify({ x: m.x }));"
                    ),
                },
            ],
        },
        # 2. Watch: isolatedModules TS1205 + elision -> `export { type I, v }` recovery + Node check
        {
            "id": "watch/isolated-reexport-elision-recovery",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w2", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co({"isolatedModules": True}), "include": ["src/**/*"]}),
                "src/types.ts": "export interface I { x: number }\nexport const v = 5;\n",
                "src/re.ts": "import { I, v } from './types.js';\nexport { I, v };\n",
            },
            "phases": [
                {"name": "initial_ts1205", "edits": None, "node_check": None},
                {
                    "name": "fix_export_type",
                    "edits": {
                        "src/re.ts": "import { type I, v } from './types.js';\nexport { type I, v };\n",
                    },
                    "node_check": (
                        "const m = await import('./dist/re.js');"
                        "console.log(JSON.stringify({ v: m.v }));"
                    ),
                },
            ],
        },
        # 3. Watch: composite `-b -w` solution with verbatimModuleSyntax edit triggering TS1205
        {
            "id": "watch/build-solution-verbatim-edit",
            "args": ["-b", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w3", "type": "module"}),
                "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "verbatimModuleSyntax": True}),
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": (
                    "export interface User { id: number }\n"
                    "export function makeUser(id: number): User { return { id }; }\n"
                ),
                "app/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "verbatimModuleSyntax": True}),
                    "references": [{"path": "../lib"}],
                    "include": ["src/**/*"],
                }),
                "app/src/main.ts": (
                    "import { type User, makeUser } from '../../lib/dist/lib.js';\n"
                    "export const user: User = makeUser(10);\n"
                ),
            },
            "phases": [
                {"name": "initial_clean_build", "edits": None, "node_check": None},
                {
                    "name": "break_app_reexport",
                    "edits": {
                        "app/src/main.ts": (
                            "import { type User, makeUser } from '../../lib/dist/lib.js';\n"
                            "export { User } from '../../lib/dist/lib.js';\n"
                            "export const user: User = makeUser(10);\n"
                        ),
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g47-{name}-{case['name']}-"))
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
    print(f"verbatim-isolated-modules matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g47-watch-{name}-"))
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
    print(f"verbatim-isolated-modules watch: {len(observations)} observations, {len(failures)} failures")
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
