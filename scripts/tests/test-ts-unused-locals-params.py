#!/usr/bin/env python3
"""Goal 48 differential matrix and watch runner for noUnusedLocals and noUnusedParameters parity."""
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

CONTROL = Path(__file__).with_name("test-ts-unused-locals-params-controls.json")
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
        k: re.sub(r"\{\s+\}", "{}", re.sub(r"\s+", " ", v)).strip()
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
        "moduleResolution": "Bundler",
        "strict": True,
        "noUnusedLocals": True,
        "noUnusedParameters": True,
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

    # 1. Module-scope & block-scoped unused locals (vars, _vars, fn, class, type, interface, enum)
    add("locals", "module-vars-fn-class-type-iface-enum", [{"args": []}], {
        "package.json": jdump({"name": "u1", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"noUnusedParameters": False}), "include": ["src/**/*"]}),
        "src/a.ts": (
            "const topConst = 1;\n"
            "let topLet = 2;\n"
            "const _topUnderscore = 3;\n"
            "function unusedFn() { return 1; }\n"
            "class UnusedClass {}\n"
            "type UnusedType = string;\n"
            "interface UnusedIface { a: number }\n"
            "enum UnusedEnum { A = 1 }\n"
            "export function main(): number {\n"
            "    const innerUnused = 10;\n"
            "    const _innerUnder = 20;\n"
            "    return 42;\n"
            "}\n"
        ),
    })

    # 2. Used via closure, template literal, type assertion, generic call, extends/implements, export
    add("locals", "used-via-closure-template-type-and-export", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ msg: m.run(), tag: m.reExported }));"
        ),
    }], {
        "package.json": jdump({"name": "u2", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "interface Shape { label: string }\n"
            "type Label = string;\n"
            "class Base { kind = 'base'; }\n"
            "class Impl extends Base implements Shape { label: Label = 'ok'; }\n"
            "function identity<T>(x: T): T { return x; }\n"
            "const prefix = 'hi';\n"
            "const reExported = 'yes';\n"
            "export { reExported };\n"
            "export function run(): string {\n"
            "    const inst = identity<Impl>(new Impl());\n"
            "    const make = () => `${prefix}:${inst.label}`;\n"
            "    return make() as Label;\n"
            "}\n"
        ),
    })

    # 3. Non-module script file: top-level globals are NOT unused locals, only function-scoped ones
    add("locals", "script-globals-exempt", [{"args": []}], {
        "tsconfig.json": jdump({"compilerOptions": base_co({"moduleDetection": "legacy", "noUnusedParameters": False}), "include": ["src/**/*"]}),
        "src/script.ts": (
            "const globalConst = 1;\n"
            "function globalFn() {\n"
            "    const innerUnused = 2;\n"
            "}\n"
        ),
    })

    # 4. Unused imports: default, namespace, partial named, import type, all-unused (TS6192), _ exemption
    add("imports", "unused-default-ns-named-type-and-all", [{"args": []}], {
        "package.json": jdump({"name": "u4", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"noUnusedParameters": False}), "include": ["src/**/*"]}),
        "src/dep.ts": (
            "export default function def() { return 1; }\n"
            "export const a = 1;\n"
            "export const b = 2;\n"
            "export const _u = 3;\n"
            "export interface T { x: number }\n"
            "export type _IgnoredType = string;\n"
        ),
        "src/a.ts": (
            "import def from './dep.js';\n"
            "import * as ns from './dep.js';\n"
            "import { a, b, _u } from './dep.js';\n"
            "import type { T } from './dep.js';\n"
            "import type { _IgnoredType } from './dep.js';\n"
            "export const used = a;\n"
        ),
        "src/b.ts": (
            "import { a, b } from './dep.js';\n"
            "export const x = 1;\n"
        ),
    })

    # 5. Unused params, type params (TS6196), underscore param exemption + clean Node check
    add("params", "unused-params-type-params-and-underscore", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.clean(7, 'skip') }));"
        ),
    }], {
        "package.json": jdump({"name": "u5", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function fn<T, U>(a: U, b: number, _c: string): U {\n"
            "    return a;\n"
            "}\n"
            "export function clean<V>(x: V, _ignored: string): V {\n"
            "    return x;\n"
            "}\n"
        ),
    })

    # 6. Constructor parameter properties (TS6138 on private, ZERO error on public/readonly) + private members
    add("params", "constructor-param-properties-and-private-members", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const box = new m.Box(1, 2, 3, 4, 'x', true);"
            "console.log(JSON.stringify({ pub: box.pubProp, ro: box.roProp, used: box.getUsed() }));"
        ),
    }], {
        "package.json": jdump({"name": "u6", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export class Box {\n"
            "    private unusedPriv = 1;\n"
            "    private usedField = 9;\n"
            "    #unusedHash = 2;\n"
            "    constructor(private unusedProp: number, private _unusedUnder: number, public pubProp: number, readonly roProp: number, unusedArg: string, _okArg: boolean) {}\n"
            "    private unusedMethod() {}\n"
            "    #unusedHashMethod() {}\n"
            "    getUsed() { return this.usedField; }\n"
            "}\n"
        ),
    })

    # 7. noUnusedParameters ONLY (locals and private param properties NOT flagged)
    add("params", "only-no-unused-parameters", [{"args": []}], {
        "package.json": jdump({"name": "u7", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"noUnusedLocals": False, "noUnusedParameters": True}), "include": ["src/**/*"]}),
        "src/a.ts": (
            "const topUnused = 1;\n"
            "export class C {\n"
            "    constructor(private p: number, public pub: number, unusedArg: string, _ok: boolean) {}\n"
            "}\n"
            "export function f(a: number, b: string, _c: boolean): number {\n"
            "    const localUnused = 2;\n"
            "    return a;\n"
            "}\n"
        ),
    })

    # 8. Destructuring: all unused (TS6198), partial (TS6133), rest sibling exempt, array _ exempt + Node check
    add("destructuring", "all-unused-partial-rest-and-underscore", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify(m.f({ a: 1, b: 2, c: 3 }, [10, 20])));"
        ),
    }], {
        "package.json": jdump({"name": "u8", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function f(obj: { a: number; b: number; c: number }, arr: [number, number]) {\n"
            "    const [d1, d2] = arr;\n"
            "    const { p1, _p2 } = { p1: 1, _p2: 2 };\n"
            "    const { a, ...rest } = obj;\n"
            "    const { b, c } = obj;\n"
            "    const [x, y] = arr;\n"
            "    const [_u1, u2] = arr;\n"
            "    return { rest, b, x, u2 };\n"
            "}\n"
        ),
    })

    # 9. Nested control flow (if, for-of, try/catch) unused locals + Node check
    add("controlflow", "nested-if-for-try-unused-locals", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ sum: m.sum([1, 2, 3]) }));"
        ),
    }], {
        "package.json": jdump({"name": "u9", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function sum(items: number[]): number {\n"
            "    let total = 0;\n"
            "    if (items.length > 0) {\n"
            "        const branchUnused = 99;\n"
            "        for (const item of items) {\n"
            "            total += item;\n"
            "        }\n"
            "    }\n"
            "    try {\n"
            "        const tryUnused = 1;\n"
            "    } catch (_e) {}\n"
            "    return total;\n"
            "}\n"
        ),
    })

    # 10. CLI overrides + --showConfig (2 steps)
    add("cli", "toggle-unused-flags-and-showconfig", [
        {
            "args": ["--noUnusedLocals", "false", "--noUnusedParameters", "false"],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ v: m.f(5, 'unused') }));"
            ),
        },
        {
            "args": ["--noUnusedLocals", "true", "--noUnusedParameters", "false", "--showConfig"],
            "show_config_keys": ["noUnusedLocals", "noUnusedParameters"],
        },
    ], {
        "package.json": jdump({"name": "u10", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "const unusedTop = 1;\n"
            "export function f(a: number, unusedParam: string): number {\n"
            "    return a;\n"
            "}\n"
        ),
    })

    # 11. Incremental fix & warm rebuild (2 steps)
    add("incremental", "fix-unused-local-and-rebuild", [
        {"args": []},
        {
            "args": [],
            "edits": {
                "src/a.ts": (
                    "export function add(a: number, b: number): number {\n"
                    "    return a + b;\n"
                    "}\n"
                ),
            },
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ sum: m.add(20, 22) }));"
            ),
        },
    ], {
        "package.json": jdump({"name": "u11", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({
                "incremental": True,
                "tsBuildInfoFile": "dist/project.tsbuildinfo",
            }),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "const deadConst = 0;\n"
            "export function add(a: number, b: number): number {\n"
            "    return a;\n"
            "}\n"
        ),
    })

    # 12. Composite -b solution with noUnusedLocals + noUnusedParameters (2 steps)
    add("build", "composite-solution-unused-check", [
        {
            "args": ["-b", "tsconfig.json"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ val: m.val }));"
            ),
        },
        {
            "args": ["-b", "tsconfig.json"],
            "edits": {
                "app/src/main.ts": (
                    "import { make, type Item } from '../../lib/dist/lib.js';\n"
                    "const unusedLocal = 1;\n"
                    "export const val = make(2).id;\n"
                ),
            },
        },
    ], {
        "package.json": jdump({"name": "u12", "type": "module"}),
        "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
        "lib/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "include": ["src/**/*"],
        }),
        "lib/src/lib.ts": (
            "export interface Item { id: number }\n"
            "export function make(id: number): Item { return { id }; }\n"
        ),
        "app/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "references": [{"path": "../lib"}],
            "include": ["src/**/*"],
        }),
        "app/src/main.ts": (
            "import { make, type Item } from '../../lib/dist/lib.js';\n"
            "const item: Item = make(1);\n"
            "export const val = item.id;\n"
        ),
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        # 1. Watch: unused top-level var + unused import type + unused param -> clean recovery + Node check
        {
            "id": "watch/unused-local-and-param-recovery",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w1", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/dep.ts": "export interface Foo { a: number }\n",
                "src/a.ts": (
                    "import type { Foo } from './dep.js';\n"
                    "const unusedTop = 1;\n"
                    "export function f(a: number, b: string): number { return a; }\n"
                ),
            },
            "phases": [
                {"name": "initial_unused_errors", "edits": None, "node_check": None},
                {
                    "name": "fix_all_unused",
                    "edits": {
                        "src/a.ts": (
                            "import type { Foo } from './dep.js';\n"
                            "export function f(a: number, _b: string): Foo { return { a }; }\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/a.js');"
                        "console.log(JSON.stringify(m.f(9, 'x')));"
                    ),
                },
            ],
        },
        # 2. Watch: constructor private parameter property TS6138 -> fix by reading this.secret + Node check
        {
            "id": "watch/ctor-param-prop-ts6138-fix",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w2", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/a.ts": (
                    "export class Holder {\n"
                    "    constructor(private secret: number, public pub: number) {}\n"
                    "}\n"
                ),
            },
            "phases": [
                {"name": "initial_ts6138", "edits": None, "node_check": None},
                {
                    "name": "read_private_prop",
                    "edits": {
                        "src/a.ts": (
                            "export class Holder {\n"
                            "    constructor(private secret: number, public pub: number) {}\n"
                            "    reveal() { return this.secret + this.pub; }\n"
                            "}\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/a.js');"
                        "console.log(JSON.stringify({ total: new m.Holder(4, 5).reveal() }));"
                    ),
                },
            ],
        },
        # 3. Watch: composite `-b -w` solution introducing unused type & destructuring
        {
            "id": "watch/build-solution-unused-edit",
            "args": ["-b", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w3", "type": "module"}),
                "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True}),
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": "export function double(n: number): number { return n * 2; }\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True}),
                    "references": [{"path": "../lib"}],
                    "include": ["src/**/*"],
                }),
                "app/src/main.ts": (
                    "import { double } from '../../lib/dist/lib.js';\n"
                    "export const out = double(21);\n"
                ),
            },
            "phases": [
                {"name": "initial_clean_build", "edits": None, "node_check": None},
                {
                    "name": "introduce_unused_in_app",
                    "edits": {
                        "app/src/main.ts": (
                            "import { double } from '../../lib/dist/lib.js';\n"
                            "type Dead = string;\n"
                            "const [x, y] = [1, 2];\n"
                            "export const out = double(21);\n"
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g48-{name}-{case['name']}-"))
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
    print(f"unused-locals-params matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g48-watch-{name}-"))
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
    print(f"unused-locals-params watch: {len(observations)} observations, {len(failures)} failures")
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
