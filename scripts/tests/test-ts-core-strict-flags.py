#!/usr/bin/env python3
"""Goal 51 differential matrix and watch runner for core strict sub-flags parity."""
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

CONTROL = Path(__file__).with_name("test-ts-core-strict-flags-controls.json")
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

    # 1. strictBindCallApply: typed .bind partial application (0/1/2/3 args), .call, .apply, this checks
    add("bind_call_apply", "typed-bind-call-apply", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.okRun() }));"
        ),
    }], {
        "package.json": jdump({"name": "cs1", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "function add3(a: number, b: string, c: boolean): string {\n"
            "    return `${a}:${b}:${c}`;\n"
            "}\n"
            "function withThis(this: { id: number }, x: number): number {\n"
            "    return this.id + x;\n"
            "}\n"
            "export function okRun(): string {\n"
            "    const b1 = add3.bind(undefined, 7);\n"
            "    const bThis = withThis.bind({ id: 10 });\n"
            "    return `${b1('ok', true)}:${bThis(5)}:${withThis.call({ id: 2 }, 3)}:${withThis.apply({ id: 4 }, [6])}`;\n"
            "}\n"
            "export function badRun(): string {\n"
            "    const b0 = add3.bind(undefined);\n"
            "    const r0 = b0('bad', 'ok', true);\n"
            "    const b1 = add3.bind(undefined, 1);\n"
            "    const r1 = b1(2, true);\n"
            "    const b2 = add3.bind(undefined, 1, 'x');\n"
            "    const r2 = b2('notbool');\n"
            "    const badThisCall = withThis.call({ id: 'nope' }, 1);\n"
            "    const badThisApply = withThis.apply({ id: 'nope' }, [1]);\n"
            "    const badThisBind = withThis.bind({ id: 'nope' });\n"
            "    const okThisBind = withThis.bind({ id: 5 });\n"
            "    const badBoundArg = okThisBind('str');\n"
            "    const badBindArg = add3.bind(undefined, 'wrong');\n"
            "    return r0 + r1 + r2 + badThisCall + badThisApply + badThisBind(1) + badBoundArg + badBindArg('s', true);\n"
            "}\n"
        ),
    })

    # 2. strictBindCallApply: false overrides strict: true -> clean + Node check
    add("bind_call_apply", "disabled-under-strict", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.run() }));"
        ),
    }], {
        "package.json": jdump({"name": "cs2", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"strictBindCallApply": False}),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "function add(a: number, b: number): number { return a + b; }\n"
            "export function run(): number {\n"
            "    const bound = add.bind(undefined, 10);\n"
            "    return add.call(undefined, 1, 2) + add.apply(undefined, [3, 4]) + bound(5);\n"
            "}\n"
            "export function looseChecks(): unknown {\n"
            "    const b = add.bind(undefined, 'x');\n"
            "    return [add.call(undefined, 'a'), add.apply(undefined, ['b']), b('c')];\n"
            "}\n"
        ),
    })

    # 3. strictPropertyInitialization: TS2564 vs initializer, ctor, definite !, optional ?, declare
    add("prop_init", "uninitialized-vs-ctor-definite-optional-declare", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const u = new m.User();"
            "console.log(JSON.stringify({ age: u.age, initInCtor: u.initInCtor }));"
        ),
    }], {
        "package.json": jdump({"name": "cs3", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export class User {\n"
            "    name: string;\n"
            "    age: number = 0;\n"
            "    definite!: string;\n"
            "    optional?: string;\n"
            "    initInCtor: number;\n"
            "    declare ambientField: string;\n"
            "    constructor() {\n"
            "        this.initInCtor = 42;\n"
            "    }\n"
            "}\n"
        ),
    })

    # 4. strictPropertyInitialization: false overrides strict: true -> clean + Node check
    add("prop_init", "disabled-under-strict", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const u = new m.User();"
            "console.log(JSON.stringify({ ok: u.ok }));"
        ),
    }], {
        "package.json": jdump({"name": "cs4", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"strictPropertyInitialization": False}),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "export class User {\n"
            "    name: string;\n"
            "    ok: number = 7;\n"
            "}\n"
        ),
    })

    # 5. strictPropertyInitialization: true + strictNullChecks: false -> TS5052
    add("prop_init", "requires-strict-null-checks-ts5052", [{"args": []}], {
        "package.json": jdump({"name": "cs5", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "strictNullChecks": False,
                "strictPropertyInitialization": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
        }),
        "src/a.ts": "export class A { x: number = 1; }\n",
    })

    # 6. noImplicitThis: TS2683 vs explicit this parameter and class methods
    add("implicit_this", "unannotated-vs-explicit-this", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.explicitThisFn.call({ value: 10 }, 5) }));"
        ),
    }], {
        "package.json": jdump({"name": "cs6", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function implicitThisFn(x: number) {\n"
            "    return this.value + x;\n"
            "}\n"
            "export function explicitThisFn(this: { value: number }, x: number): number {\n"
            "    return this.value + x;\n"
            "}\n"
        ),
    })

    # 7. noImplicitThis: false overrides strict: true -> clean + Node check
    add("implicit_this", "disabled-under-strict", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.looseThis.call({ value: 3 }, 4) }));"
        ),
    }], {
        "package.json": jdump({"name": "cs7", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"noImplicitThis": False}),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "export function looseThis(x: number) {\n"
            "    return this.value + x;\n"
            "}\n"
        ),
    })

    # 8. strictFunctionTypes: contravariant function type (TS2322) vs bivariant method syntax
    add("fn_types", "contravariant-fn-vs-bivariant-method", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.runMethod() }));"
        ),
    }], {
        "package.json": jdump({"name": "cs8", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "class Animal { name = 'a'; }\n"
            "class Dog extends Animal { bark() { return 'woof'; } }\n"
            "type FnHandler = (a: Animal) => string;\n"
            "interface MethodHandler { handle(a: Animal): string; }\n"
            "export function badAssign(): FnHandler {\n"
            "    const fn: FnHandler = (d: Dog) => d.bark();\n"
            "    return fn;\n"
            "}\n"
            "export function runMethod(): string {\n"
            "    const m: MethodHandler = { handle(d: Dog) { return d.bark(); } };\n"
            "    return m.handle(new Dog());\n"
            "}\n"
        ),
    })

    # 9. strictFunctionTypes: false overrides strict: true -> clean + Node check
    add("fn_types", "disabled-under-strict", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.runFn() }));"
        ),
    }], {
        "package.json": jdump({"name": "cs9", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"strictFunctionTypes": False}),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "class Animal { name = 'a'; }\n"
            "class Dog extends Animal { bark() { return 'woof'; } }\n"
            "type FnHandler = (a: Animal) => string;\n"
            "export function runFn(): string {\n"
            "    const fn: FnHandler = (d: Dog) => d.bark();\n"
            "    return fn(new Dog());\n"
            "}\n"
        ),
    })

    # 10. CLI overrides + --showConfig (2 steps)
    add("cli", "overrides-and-showconfig", [
        {
            "args": [
                "--strictPropertyInitialization", "false",
                "--noImplicitThis", "false",
                "--strictBindCallApply", "false",
                "--strictFunctionTypes", "false",
            ],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ v: m.run() }));"
            ),
        },
        {
            "args": [
                "--strictPropertyInitialization", "true",
                "--noImplicitThis", "true",
                "--strictBindCallApply", "true",
                "--strictFunctionTypes", "true",
                "--showConfig",
            ],
            "show_config_keys": [
                "strictPropertyInitialization",
                "noImplicitThis",
                "strictBindCallApply",
                "strictFunctionTypes",
            ],
        },
    ], {
        "package.json": jdump({"name": "cs10", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "class Animal { name = 'a'; }\n"
            "class Dog extends Animal { bark() { return 'woof'; } }\n"
            "type FnHandler = (a: Animal) => string;\n"
            "function add(a: number, b: number): number { return a + b; }\n"
            "export class Box { label: string; }\n"
            "export function looseThis(x: number) { return this.v + x; }\n"
            "export function run(): string {\n"
            "    const fn: FnHandler = (d: Dog) => d.bark();\n"
            "    const b = add.bind(undefined, 1);\n"
            "    return `${fn(new Dog())}:${b(2)}:${looseThis.call({ v: 3 }, 4)}`;\n"
            "}\n"
        ),
    })

    # 11. Incremental fix & warm rebuild (2 steps)
    add("incremental", "fix-core-strict-and-rebuild", [
        {"args": []},
        {
            "args": [],
            "edits": {
                "src/a.ts": (
                    "class Animal { name = 'a'; }\n"
                    "type FnHandler = (a: Animal) => string;\n"
                    "function add(a: number, b: number): number { return a + b; }\n"
                    "export class Box { label: string = 'box'; }\n"
                    "export function goodThis(this: { v: number }, x: number): number { return this.v + x; }\n"
                    "export function run(): string {\n"
                    "    const fn: FnHandler = (a: Animal) => a.name;\n"
                    "    const b = add.bind(undefined, 10);\n"
                    "    return `${new Box().label}:${fn(new Animal())}:${b(5)}:${goodThis.call({ v: 2 }, 3)}`;\n"
                    "}\n"
                ),
            },
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ v: m.run() }));"
            ),
        },
    ], {
        "package.json": jdump({"name": "cs11", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({
                "incremental": True,
                "tsBuildInfoFile": "dist/project.tsbuildinfo",
            }),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "class Animal { name = 'a'; }\n"
            "class Dog extends Animal { bark() { return 'woof'; } }\n"
            "type FnHandler = (a: Animal) => string;\n"
            "function add(a: number, b: number): number { return a + b; }\n"
            "export class Box { label: string; }\n"
            "export function badThis(x: number) { return this.v + x; }\n"
            "export function run(): string {\n"
            "    const fn: FnHandler = (d: Dog) => d.bark();\n"
            "    const b = add.bind(undefined, 10);\n"
            "    return `${fn(new Dog())}:${b('bad')}`;\n"
            "}\n"
        ),
    })

    # 12. Composite -b solution with strict: true across referenced lib & app (2 steps)
    add("build", "composite-solution-core-strict", [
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
                    "import { add, Animal, Dog, type FnHandler } from '../../lib/dist/lib.js';\n"
                    "export class Box { title: string; }\n"
                    "export function badThis(x: number) { return this.v + x; }\n"
                    "const fn: FnHandler = (d: Dog) => d.bark();\n"
                    "const add10 = add.bind(undefined, 10);\n"
                    "export const out: string = `${fn(new Dog())}:${add10('oops')}`;\n"
                ),
            },
        },
    ], {
        "package.json": jdump({"name": "cs12", "type": "module"}),
        "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
        "lib/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "include": ["src/**/*"],
        }),
        "lib/src/lib.ts": (
            "export function add(a: number, b: number): number { return a + b; }\n"
            "export class Animal { name = 'a'; }\n"
            "export class Dog extends Animal { bark(): string { return 'woof'; } }\n"
            "export type FnHandler = (a: Animal) => string;\n"
        ),
        "app/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "references": [{"path": "../lib"}],
            "include": ["src/**/*"],
        }),
        "app/src/main.ts": (
            "import { add, Animal, type FnHandler } from '../../lib/dist/lib.js';\n"
            "const fn: FnHandler = (a: Animal) => a.name;\n"
            "const add10 = add.bind(undefined, 10);\n"
            "export const out: string = `${fn(new Animal())}:${add10(5)}`;\n"
        ),
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        # 1. Watch: TS2564 + TS2345 (bound fn) -> clean recovery + Node check
        {
            "id": "watch/bind-and-prop-init-recovery",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w1", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/a.ts": (
                    "function add(a: number, b: number): number { return a + b; }\n"
                    "export class Box { name: string; }\n"
                    "export function run(): number {\n"
                    "    const add10 = add.bind(undefined, 10);\n"
                    "    return add10('bad');\n"
                    "}\n"
                ),
            },
            "phases": [
                {"name": "initial_errors", "edits": None, "node_check": None},
                {
                    "name": "fix_all",
                    "edits": {
                        "src/a.ts": (
                            "function add(a: number, b: number): number { return a + b; }\n"
                            "export class Box { name: string = 'ok'; }\n"
                            "export function run(): number {\n"
                            "    const add10 = add.bind(undefined, 10);\n"
                            "    return add10(5);\n"
                            "}\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/a.js');"
                        "console.log(JSON.stringify({ name: new m.Box().name, sum: m.run() }));"
                    ),
                },
            ],
        },
        # 2. Watch: TS2683 + TS2322 (strictFunctionTypes) -> clean recovery + Node check
        {
            "id": "watch/implicit-this-and-fn-types-recovery",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w2", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/a.ts": (
                    "class Animal { name = 'a'; }\n"
                    "class Dog extends Animal { bark() { return 'woof'; } }\n"
                    "type FnHandler = (a: Animal) => string;\n"
                    "export function useThis(x: number) { return this.v + x; }\n"
                    "export const handler: FnHandler = (d: Dog) => d.bark();\n"
                ),
            },
            "phases": [
                {"name": "initial_this_and_fn", "edits": None, "node_check": None},
                {
                    "name": "fix_this_and_fn",
                    "edits": {
                        "src/a.ts": (
                            "class Animal { name = 'a'; }\n"
                            "type FnHandler = (a: Animal) => string;\n"
                            "export function useThis(this: { v: number }, x: number): number { return this.v + x; }\n"
                            "export const handler: FnHandler = (a: Animal) => a.name;\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/a.js');"
                        "console.log(JSON.stringify({ v: m.useThis.call({ v: 8 }, 2), h: m.handler({ name: 'cat' }) }));"
                    ),
                },
            ],
        },
        # 3. Watch: composite `-b -w` introducing TS2345 on bound lib fn + TS2564
        {
            "id": "watch/build-solution-core-strict-edit",
            "args": ["-b", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w3", "type": "module"}),
                "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True}),
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": "export function add(a: number, b: number): number { return a + b; }\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True}),
                    "references": [{"path": "../lib"}],
                    "include": ["src/**/*"],
                }),
                "app/src/main.ts": (
                    "import { add } from '../../lib/dist/lib.js';\n"
                    "const add10 = add.bind(undefined, 10);\n"
                    "export const out: number = add10(5);\n"
                ),
            },
            "phases": [
                {"name": "initial_clean_build", "edits": None, "node_check": None},
                {
                    "name": "introduce_core_strict_errors",
                    "edits": {
                        "app/src/main.ts": (
                            "import { add } from '../../lib/dist/lib.js';\n"
                            "export class Box { label: string; }\n"
                            "const add10 = add.bind(undefined, 10);\n"
                            "export const out: number = add10('oops');\n"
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g51-{name}-{case['name']}-"))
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
    print(f"core-strict-flags matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g51-watch-{name}-"))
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
    print(f"core-strict-flags watch: {len(observations)} observations, {len(failures)} failures")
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
