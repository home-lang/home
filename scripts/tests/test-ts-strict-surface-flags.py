#!/usr/bin/env python3
"""Goal 50 differential matrix and watch runner for strict surface flags parity."""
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

CONTROL = Path(__file__).with_name("test-ts-strict-surface-flags-controls.json")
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
        "moduleResolution": "Bundler",
        "strict": True,
        "noPropertyAccessFromIndexSignature": True,
        "noUncheckedIndexedAccess": True,
        "exactOptionalPropertyTypes": True,
        "noImplicitOverride": True,
        "useUnknownInCatchVariables": True,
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

    # 1. noPropertyAccessFromIndexSignature: TS4111 on dot read/write/delete vs known & bracket OK
    add("index_sig", "dot-access-and-bracket-ok", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.readSetting({ known: 'k', extra: 'e' }, { foo: 2 }) }));"
        ),
    }], {
        "package.json": jdump({"name": "s1", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "interface Settings {\n"
            "    known: string;\n"
            "    [key: string]: string;\n"
            "}\n"
            "export function readSetting(s: Settings, r: Record<string, number>): string {\n"
            "    const a = s.known;\n"
            "    const b = s.extra;\n"
            "    const c = s['extra'];\n"
            "    const d = r.foo;\n"
            "    s.extra = 'updated';\n"
            "    return `${a}:${b ?? ''}:${c ?? ''}:${d ?? 0}`;\n"
            "}\n"
        ),
    })

    # 2. noPropertyAccessFromIndexSignature: false -> clean + Node check
    add("index_sig", "disabled-allows-dot", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.readDot({ known: 'k', extra: 'e' }) }));"
        ),
    }], {
        "package.json": jdump({"name": "s2", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"noPropertyAccessFromIndexSignature": False}),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "interface Settings {\n"
            "    known: string;\n"
            "    [key: string]: string;\n"
            "}\n"
            "export function readDot(s: Settings): string {\n"
            "    return s.known + ':' + (s.extra ?? '');\n"
            "}\n"
        ),
    })

    # 3. noUncheckedIndexedAccess: arrays, records, readonly arrays, destructuring vs fixed tuples
    add("unchecked_idx", "arrays-records-tuples-destructuring", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.readAll(['hi'], { x: 4 }, ['ab', 3], [7, 8], 0) }));"
        ),
    }], {
        "package.json": jdump({"name": "s3", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function readAll(\n"
            "    arr: string[],\n"
            "    rec: Record<string, number>,\n"
            "    tup: [string, number],\n"
            "    ro: readonly number[],\n"
            "    i: number,\n"
            "): number {\n"
            "    const first: string = arr[0];\n"
            "    const val: number = rec['x'];\n"
            "    const s: string = tup[0];\n"
            "    const n: number = tup[1];\n"
            "    const dyn: number = ro[i];\n"
            "    const [head] = ro;\n"
            "    const h: number = head;\n"
            "    return first.length + val + s.length + n + dyn + h;\n"
            "}\n"
        ),
    })

    # 4. exactOptionalPropertyTypes: TS2375 (assign & return), TS2379 (call arg), TS2412 (write anchored on c.host)
    add("exact_opt", "assign-call-return-write-and-delete", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.run() }));"
        ),
    }], {
        "package.json": jdump({"name": "s4", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "interface Cfg {\n"
            "    host?: string;\n"
            "    port?: number | undefined;\n"
            "}\n"
            "function takeCfg(c: Cfg): string { return c.host ?? 'localhost'; }\n"
            "export function makeBadCfg(): Cfg {\n"
            "    return { host: undefined };\n"
            "}\n"
            "export function run(): string {\n"
            "    const o1: Cfg = { host: undefined };\n"
            "    const o2: Cfg = { port: undefined };\n"
            "    o2.host = undefined;\n"
            "    o2.port = undefined;\n"
            "    delete o2.host;\n"
            "    return takeCfg({ host: undefined }) + ':' + (o1.host ?? 'none');\n"
            "}\n"
        ),
    })

    # 5. exactOptionalPropertyTypes + strictNullChecks: false -> TS5052
    add("exact_opt", "requires-strict-null-checks-ts5052", [{"args": []}], {
        "package.json": jdump({"name": "s5", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "strictNullChecks": False,
                "exactOptionalPropertyTypes": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
        }),
        "src/a.ts": "export const ok = 1;\n",
    })

    # 6. noImplicitOverride: TS4114 (method/field/getter/static), TS4115 (param prop), TS4113, TS4112 + valid override
    add("override", "implicit-override-and-modifiers", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const leaf = new m.Leaf(9);"
            "console.log(JSON.stringify({ id: leaf.id, tag: leaf.tag, kind: m.Leaf.kind(), ok: new m.GoodLeaf(4).greet() }));"
        ),
    }], {
        "package.json": jdump({"name": "s6", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "class Grand {\n"
            "    id = 1;\n"
            "    get tag(): string { return 'g'; }\n"
            "    static kind(): string { return 'G'; }\n"
            "    greet(): string { return 'hi'; }\n"
            "}\n"
            "class Mid extends Grand {}\n"
            "export class Leaf extends Mid {\n"
            "    constructor(public id: number) { super(); }\n"
            "    get tag(): string { return 'l'; }\n"
            "    static kind(): string { return 'L'; }\n"
            "    override missingField = 3;\n"
            "}\n"
            "export class GoodLeaf extends Mid {\n"
            "    constructor(public override id: number) { super(); }\n"
            "    override greet(): string { return 'good:' + this.id; }\n"
            "}\n"
            "export class Standalone {\n"
            "    override orphan(): void {}\n"
            "}\n"
        ),
    })

    # 7. noImplicitOverride: false -> clean + Node check
    add("override", "disabled-clean", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ msg: new m.Sub().greet() }));"
        ),
    }], {
        "package.json": jdump({"name": "s7", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"noImplicitOverride": False}),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "class Base {\n"
            "    greet(): string { return 'base'; }\n"
            "}\n"
            "export class Sub extends Base {\n"
            "    greet(): string { return 'sub'; }\n"
            "}\n"
        ),
    })

    # 8. useUnknownInCatchVariables: true -> TS18046 vs narrowed & explicit : any
    add("catch_unknown", "unknown-vs-narrowed-and-explicit-any", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ a: m.catchAny(), b: m.catchNarrow() }));"
        ),
    }], {
        "package.json": jdump({"name": "s8", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function catchBad(): string {\n"
            "    try {\n"
            "        throw new Error('boom');\n"
            "    } catch (e) {\n"
            "        return e.message;\n"
            "    }\n"
            "}\n"
            "export function catchAny(): string {\n"
            "    try {\n"
            "        throw new Error('any-ok');\n"
            "    } catch (e: any) {\n"
            "        return e.message;\n"
            "    }\n"
            "}\n"
            "export function catchNarrow(): string {\n"
            "    try {\n"
            "        throw new Error('narrow-ok');\n"
            "    } catch (e) {\n"
            "        if (e instanceof Error) return e.message;\n"
            "        return String(e);\n"
            "    }\n"
            "}\n"
        ),
    })

    # 9. useUnknownInCatchVariables: false overrides strict: true -> clean + Node check
    add("catch_unknown", "false-overrides-strict", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.catchLoose() }));"
        ),
    }], {
        "package.json": jdump({"name": "s9", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"useUnknownInCatchVariables": False}),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "export function catchLoose(): string {\n"
            "    try {\n"
            "        throw new Error('loose');\n"
            "    } catch (e) {\n"
            "        return e.message;\n"
            "    }\n"
            "}\n"
        ),
    })

    # 10. CLI overrides + --showConfig (2 steps)
    add("cli", "overrides-and-showconfig", [
        {
            "args": [
                "--noPropertyAccessFromIndexSignature", "false",
                "--noUncheckedIndexedAccess", "false",
                "--exactOptionalPropertyTypes", "false",
                "--noImplicitOverride", "false",
                "--useUnknownInCatchVariables", "false",
            ],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ v: m.run({ k: 'hi' }, ['ok']) }));"
            ),
        },
        {
            "args": [
                "--noPropertyAccessFromIndexSignature", "true",
                "--noUncheckedIndexedAccess", "true",
                "--exactOptionalPropertyTypes", "true",
                "--noImplicitOverride", "true",
                "--useUnknownInCatchVariables", "true",
                "--showConfig",
            ],
            "show_config_keys": [
                "noPropertyAccessFromIndexSignature",
                "noUncheckedIndexedAccess",
                "exactOptionalPropertyTypes",
                "noImplicitOverride",
                "useUnknownInCatchVariables",
            ],
        },
    ], {
        "package.json": jdump({"name": "s10", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "class Base { m(): string { return 'b'; } }\n"
            "export class Sub extends Base { m(): string { return 's'; } }\n"
            "interface Opt { x?: number }\n"
            "export function run(r: Record<string, string>, arr: string[]): string {\n"
            "    const a = r.k;\n"
            "    const first: string = arr[0];\n"
            "    const o: Opt = { x: undefined };\n"
            "    o.x = undefined;\n"
            "    try {\n"
            "        throw new Error('e');\n"
            "    } catch (e) {\n"
            "        return `${a}:${first}:${new Sub().m()}:${e.message}`;\n"
            "    }\n"
            "}\n"
        ),
    })

    # 11. Incremental fix & warm rebuild (2 steps)
    add("incremental", "fix-strict-surface-and-rebuild", [
        {"args": []},
        {
            "args": [],
            "edits": {
                "src/a.ts": (
                    "class Base { m(): string { return 'b'; } }\n"
                    "export class Sub extends Base { override m(): string { return 's'; } }\n"
                    "interface Opt { x?: number | undefined }\n"
                    "export function run(r: Record<string, string>, arr: string[]): string {\n"
                    "    const a = r['k'] ?? '';\n"
                    "    const first = arr[0] ?? '';\n"
                    "    const o: Opt = { x: undefined };\n"
                    "    o.x = undefined;\n"
                    "    try {\n"
                    "        throw new Error('fixed');\n"
                    "    } catch (e) {\n"
                    "        const msg = e instanceof Error ? e.message : String(e);\n"
                    "        return `${a}:${first}:${new Sub().m()}:${msg}`;\n"
                    "    }\n"
                    "}\n"
                ),
            },
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ v: m.run({ k: 'hi' }, ['ok']) }));"
            ),
        },
    ], {
        "package.json": jdump({"name": "s11", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({
                "incremental": True,
                "tsBuildInfoFile": "dist/project.tsbuildinfo",
            }),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "class Base { m(): string { return 'b'; } }\n"
            "export class Sub extends Base { m(): string { return 's'; } }\n"
            "interface Opt { x?: number }\n"
            "export function run(r: Record<string, string>, arr: string[]): string {\n"
            "    const a = r.k;\n"
            "    const first: string = arr[0];\n"
            "    const o: Opt = {};\n"
            "    o.x = undefined;\n"
            "    try {\n"
            "        throw new Error('bad');\n"
            "    } catch (e) {\n"
            "        return `${a ?? ''}:${first}:${new Sub().m()}:${e.message}`;\n"
            "    }\n"
            "}\n"
        ),
    })

    # 12. Composite -b solution with all 5 flags (2 steps)
    add("build", "composite-solution-strict-surface", [
        {
            "args": ["-b", "tsconfig.json"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ out: m.out }));"
            ),
        },
        {
            "args": ["-b", "tsconfig.json"],
            "edits": {
                "app/src/main.ts": (
                    "import { Base, type Bag, type Cfg } from '../../lib/dist/lib.js';\n"
                    "export class Sub extends Base { label(): string { return 'sub'; } }\n"
                    "export function run(bag: Bag): string {\n"
                    "    const v = bag.extra;\n"
                    "    const cfg: Cfg = {};\n"
                    "    cfg.host = undefined;\n"
                    "    try {\n"
                    "        throw new Error('err');\n"
                    "    } catch (e) {\n"
                    "        return `${v ?? ''}:${new Sub().label()}:${e.message}`;\n"
                    "    }\n"
                    "}\n"
                    "export const out: string = run({ extra: 'ok' });\n"
                ),
            },
        },
    ], {
        "package.json": jdump({"name": "s12", "type": "module"}),
        "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
        "lib/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "include": ["src/**/*"],
        }),
        "lib/src/lib.ts": (
            "export interface Bag { [k: string]: string }\n"
            "export interface Cfg { host?: string }\n"
            "export class Base { label(): string { return 'base'; } }\n"
        ),
        "app/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "references": [{"path": "../lib"}],
            "include": ["src/**/*"],
        }),
        "app/src/main.ts": (
            "import { Base, type Bag } from '../../lib/dist/lib.js';\n"
            "export class Sub extends Base { override label(): string { return 'sub'; } }\n"
            "export function run(bag: Bag): string {\n"
            "    return `${bag['extra'] ?? ''}:${new Sub().label()}`;\n"
            "}\n"
            "export const out: string = run({ extra: 'ok' });\n"
        ),
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        # 1. Watch: TS4111 + TS2412 + TS2322 (unchecked index) -> clean recovery + Node check
        {
            "id": "watch/index-and-exact-opt-recovery",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w1", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/a.ts": (
                    "interface Cfg { host?: string }\n"
                    "export function run(r: Record<string, string>, arr: string[]): string {\n"
                    "    const a = r.host;\n"
                    "    const first: string = arr[0];\n"
                    "    const cfg: Cfg = {};\n"
                    "    cfg.host = undefined;\n"
                    "    return `${a ?? ''}:${first}`;\n"
                    "}\n"
                ),
            },
            "phases": [
                {"name": "initial_errors", "edits": None, "node_check": None},
                {
                    "name": "fix_all",
                    "edits": {
                        "src/a.ts": (
                            "interface Cfg { host?: string }\n"
                            "export function run(r: Record<string, string>, arr: string[]): string {\n"
                            "    const a = r['host'] ?? '';\n"
                            "    const first = arr[0] ?? '';\n"
                            "    const cfg: Cfg = {};\n"
                            "    delete cfg.host;\n"
                            "    return `${a}:${first}`;\n"
                            "}\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/a.js');"
                        "console.log(JSON.stringify({ v: m.run({ host: 'h' }, ['f']) }));"
                    ),
                },
            ],
        },
        # 2. Watch: TS4114 + TS18046 -> clean recovery + Node check
        {
            "id": "watch/override-and-catch-unknown-recovery",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w2", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/a.ts": (
                    "class Base { tag(): string { return 'b'; } }\n"
                    "export class Sub extends Base { tag(): string { return 's'; } }\n"
                    "export function failMsg(): string {\n"
                    "    try {\n"
                    "        throw new Error('oops');\n"
                    "    } catch (e) {\n"
                    "        return e.message;\n"
                    "    }\n"
                    "}\n"
                ),
            },
            "phases": [
                {"name": "initial_override_and_catch", "edits": None, "node_check": None},
                {
                    "name": "fix_override_and_catch",
                    "edits": {
                        "src/a.ts": (
                            "class Base { tag(): string { return 'b'; } }\n"
                            "export class Sub extends Base { override tag(): string { return 's'; } }\n"
                            "export function failMsg(): string {\n"
                            "    try {\n"
                            "        throw new Error('oops');\n"
                            "    } catch (e) {\n"
                            "        return e instanceof Error ? e.message : String(e);\n"
                            "    }\n"
                            "}\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/a.js');"
                        "console.log(JSON.stringify({ tag: new m.Sub().tag(), msg: m.failMsg() }));"
                    ),
                },
            ],
        },
        # 3. Watch: composite `-b -w` introducing TS4111 + TS2412 + TS4114
        {
            "id": "watch/build-solution-strict-surface-edit",
            "args": ["-b", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w3", "type": "module"}),
                "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True}),
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": (
                    "export interface Bag { [k: string]: string }\n"
                    "export interface Cfg { host?: string }\n"
                    "export class Base { label(): string { return 'base'; } }\n"
                ),
                "app/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True}),
                    "references": [{"path": "../lib"}],
                    "include": ["src/**/*"],
                }),
                "app/src/main.ts": (
                    "import { Base, type Bag } from '../../lib/dist/lib.js';\n"
                    "export class Sub extends Base { override label(): string { return 'sub'; } }\n"
                    "export function run(bag: Bag): string { return bag['x'] ?? ''; }\n"
                ),
            },
            "phases": [
                {"name": "initial_clean_build", "edits": None, "node_check": None},
                {
                    "name": "introduce_strict_surface_errors",
                    "edits": {
                        "app/src/main.ts": (
                            "import { Base, type Bag, type Cfg } from '../../lib/dist/lib.js';\n"
                            "export class Sub extends Base { label(): string { return 'sub'; } }\n"
                            "export function run(bag: Bag): string {\n"
                            "    const cfg: Cfg = {};\n"
                            "    cfg.host = undefined;\n"
                            "    return bag.x ?? '';\n"
                            "}\n"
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g50-{name}-{case['name']}-"))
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
    print(f"strict-surface-flags matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g50-watch-{name}-"))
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
    print(f"strict-surface-flags watch: {len(observations)} observations, {len(failures)} failures")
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
