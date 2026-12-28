#!/usr/bin/env python3
"""Goal 52 differential matrix and watch runner for isolatedDeclarations parity."""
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

CONTROL = Path(__file__).with_name("test-ts-isolated-declarations-controls.json")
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


def collect_emitted_maps(work_dir: Path) -> list[str]:
    out: list[str] = []
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.endswith(".map") and (rel.startswith("dist/") or "/dist/" in rel):
            out.append(rel)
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
        "declaration": True,
        "isolatedDeclarations": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        co.update(extra)
    return co


def matrix_cases() -> list[dict]:
    return [
        # 1. Multi-file partial .d.ts + .d.ts.map skip on TS9010
        {
            "id": "emit_skip/multi-file-partial-dts-and-decl-map",
            "name": "emit-skip-partial",
            "files": {
                "package.json": jdump({"name": "c1", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co({"declarationMap": True}), "include": ["src/**/*"]}),
                "src/good.ts": (
                    "export const ok: number = 42;\n"
                    "export function add(a: number, b: number): number { return a + b; }\n"
                ),
                "src/bad.ts": "export const bad = 1 + 2;\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const g = await import('./dist/good.js');"
                        "const b = await import('./dist/bad.js');"
                        "console.log(JSON.stringify({ sum: g.add(g.ok, b.bad) }));"
                    ),
                },
            ],
        },
        # 2. isolatedDeclarations + emitDeclarationOnly + noCheck skips only bad .d.ts
        {
            "id": "emit_skip/emit-declaration-only-and-nocheck",
            "name": "emit-skip-decl-only-nocheck",
            "files": {
                "package.json": jdump({"name": "c2", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"emitDeclarationOnly": True, "noCheck": True}),
                    "include": ["src/**/*"],
                }),
                "src/good.ts": (
                    "export function ok(n: number): number {\n"
                    "    const wrong: string = n;\n"
                    "    return wrong ? n : 0;\n"
                    "}\n"
                ),
                "src/bad.ts": "export const bad = 1 + 2;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
            ],
        },
        # 3. Regular semantic error (TS2322) without TS9xxx still emits .d.ts and exits 2
        {
            "id": "emit_skip/semantic-error-still-emits-dts",
            "name": "emit-skip-semantic",
            "files": {
                "package.json": jdump({"name": "c3", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/index.ts": "export const x: number = 'oops';\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/index.js');"
                        "console.log(JSON.stringify({ x: m.x }));"
                    ),
                },
            ],
        },
        # 4. noEmitOnError blocks both JS and .d.ts across all files
        {
            "id": "emit_skip/no-emit-on-error-blocks-all",
            "name": "emit-skip-no-emit-on-error",
            "files": {
                "package.json": jdump({"name": "c4", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co({"noEmitOnError": True}), "include": ["src/**/*"]}),
                "src/good.ts": "export const ok: number = 42;\n",
                "src/bad.ts": "export const bad = 1 + 2;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
            ],
        },
        # 5. Core missing annotations: TS9007, TS9008, TS9010, TS9011, TS9012, TS9037
        {
            "id": "annotations/fn-method-param-var-prop-default-errors",
            "name": "annotations-errors",
            "files": {
                "package.json": jdump({"name": "c5", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/index.ts": (
                    "export function multi(flag: boolean) {\n"
                    "    if (flag) return 1;\n"
                    "    return 2;\n"
                    "}\n"
                    "export function badParam(x = 1 + 2): number {\n"
                    "    return x;\n"
                    "}\n"
                    "export const computed = 1 + 2;\n"
                    "export class Box {\n"
                    "    value = 1 + 2;\n"
                    "    compute(flag: boolean) {\n"
                    "        if (flag) return 10;\n"
                    "        return 20;\n"
                    "    }\n"
                    "}\n"
                    "export default 1 + 2;\n"
                ),
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/index.js');"
                        "const b = new m.Box();"
                        "console.log(JSON.stringify({ m: m.multi(true), p: m.badParam(), c: m.computed, v: b.value, cm: b.compute(false), d: m.default }));"
                    ),
                },
            ],
        },
        # 6. Trivial literal getters, paired typed setter, and literal parameter defaults emit cleanly
        {
            "id": "annotations/accessors-and-literal-defaults-clean",
            "name": "annotations-clean",
            "files": {
                "package.json": jdump({"name": "c6", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/index.ts": (
                    "export function defaults(a = 'hi', b = 42, c = -1, d = true, e = null): string {\n"
                    "    return `${a}:${b}:${c}:${d}:${e}`;\n"
                    "}\n"
                    "export class G {\n"
                    "    private _p = 'init';\n"
                    "    get a() { return 'ok'; }\n"
                    "    get b() { return 42; }\n"
                    "    get c() { return -1; }\n"
                    "    get d() { return true; }\n"
                    "    get h() { return 1 as number; }\n"
                    "    get i() { return null; }\n"
                    "    get paired() {\n"
                    "        const s = this._p;\n"
                    "        return s;\n"
                    "    }\n"
                    "    set paired(v: string) {\n"
                    "        this._p = v;\n"
                    "    }\n"
                    "}\n"
                ),
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/index.js');"
                        "const g = new m.G();"
                        "g.paired = 'next';"
                        "console.log(JSON.stringify({ d: m.defaults(), a: g.a, b: g.b, c: g.c, flag: g.d, h: g.h, i: g.i, p: g.paired }));"
                    ),
                },
            ],
        },
        # 7. Non-trivial getter bodies emit TS9009 while trivial literal getter does not
        {
            "id": "annotations/accessor-nontrivial-getter-ts9009",
            "name": "annotations-ts9009",
            "files": {
                "package.json": jdump({"name": "c7", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/index.ts": (
                    "export class Box {\n"
                    "    get ok() { return 'ok'; }\n"
                    "    get calc() { return 1 + 2; }\n"
                    "    get indirect() {\n"
                    "        const s = 'x';\n"
                    "        return s;\n"
                    "    }\n"
                    "}\n"
                ),
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/index.js');"
                        "const b = new m.Box();"
                        "console.log(JSON.stringify({ ok: b.ok, calc: b.calc, indirect: b.indirect }));"
                    ),
                },
            ],
        },
        # 8. Construct errors: TS9015, TS9016, TS9017, TS9018, TS9019, TS9020, TS9021, TS9022, TS9023, TS9038
        {
            "id": "constructs/array-spread-binding-class-expr-computed-expando-enum",
            "name": "constructs-errors",
            "files": {
                "package.json": jdump({"name": "c8", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/index.ts": (
                    "const base = { a: 1 };\n"
                    "const localVal = 2;\n"
                    "export const arr = [1, 2];\n"
                    "export const objSpread = { ...base, b: 2 };\n"
                    "export const objShort = { localVal };\n"
                    "const nums = [1, 2] as const;\n"
                    "export const spreadArr = [...nums] as const;\n"
                    "export const { a } = base;\n"
                    "let ext = 10;\n"
                    "export enum E { A = ext }\n"
                    "function getBase() { return class {}; }\n"
                    "export class Sub extends getBase() {}\n"
                    "export const Derived = class { x: number = 1; };\n"
                    "export function expFn(): number { return 7; }\n"
                    "expFn.tag = 'v1';\n"
                    "const key = 'k';\n"
                    "export class Comp {\n"
                    "    [key]: number = 9;\n"
                    "}\n"
                ),
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/index.js');"
                        "const c = new m.Comp();"
                        "console.log(JSON.stringify({ a: m.a, e: m.E.A, fn: m.expFn(), tag: m.expFn.tag, k: c.k }));"
                    ),
                },
            ],
        },
        # 9. Config validation: TS5053 (allowJs + isolatedDeclarations) with location + TS5069 (missing declaration/composite)
        {
            "id": "config/ts5069-no-declaration-and-ts5053-allowjs",
            "name": "config-errors",
            "files": {
                "package.json": jdump({"name": "c9", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "isolatedDeclarations": True,
                        "allowJs": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                }),
                "src/index.ts": "export const x: number = 1;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
            ],
        },
        # 10. CLI override (--isolatedDeclarations) + --showConfig
        {
            "id": "cli/override-and-showconfig",
            "name": "cli-override",
            "files": {
                "package.json": jdump({"name": "c10", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"isolatedDeclarations": False}),
                    "include": ["src/**/*"],
                }),
                "src/index.ts": "export const bad = 1 + 2;\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json", "--isolatedDeclarations"],
                    "node_check": (
                        "const m = await import('./dist/index.js');"
                        "console.log(JSON.stringify({ bad: m.bad }));"
                    ),
                },
                {
                    "args": ["-p", "tsconfig.json", "--isolatedDeclarations", "--showConfig"],
                    "show_config_keys": ["declaration", "isolatedDeclarations"],
                },
            ],
        },
        # 11. Incremental rebuild: TS9010 skips .d.ts -> fix annotation -> .d.ts emitted cleanly
        {
            "id": "incremental/fix-isolated-decl-and-emit-dts",
            "name": "incremental-fix",
            "files": {
                "package.json": jdump({"name": "c11", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"incremental": True}),
                    "include": ["src/**/*"],
                }),
                "src/index.ts": "export const bad = 1 + 2;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {
                    "edits": {"src/index.ts": "export const bad: number = 1 + 2;\n"},
                    "args": ["-p", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./dist/index.js');"
                        "console.log(JSON.stringify({ bad: m.bad }));"
                    ),
                },
            ],
        },
        # 12. Composite `-b` solution: lib TS9010 skips lib.d.ts -> app TS6305 -> fix lib -> clean build
        {
            "id": "build/composite-solution-isolated-declarations",
            "name": "build-composite",
            "files": {
                "package.json": jdump({"name": "c12", "type": "module"}),
                "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True}),
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": "export const val = 1 + 2;\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True}),
                    "references": [{"path": "../lib"}],
                    "include": ["src/**/*"],
                }),
                "app/src/main.ts": (
                    "import { val } from '../../lib/dist/lib.js';\n"
                    "export const out: number = val + 10;\n"
                ),
            },
            "steps": [
                {"args": ["-b", "tsconfig.json"]},
                {
                    "edits": {"lib/src/lib.ts": "export const val: number = 1 + 2;\n"},
                    "args": ["-b", "tsconfig.json"],
                    "node_check": (
                        "const m = await import('./app/dist/main.js');"
                        "console.log(JSON.stringify({ out: m.out }));"
                    ),
                },
            ],
        },
    ]


def watch_cases() -> list[dict]:
    return [
        # 1. Watch: TS9010 skips .d.ts -> fix emits .d.ts and passes Node check
        {
            "id": "watch/dts-skip-and-recovery",
            "args": ["-p", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w1", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/index.ts": "export const val = 1 + 2;\n",
            },
            "phases": [
                {"name": "initial_ts9010_skips_dts", "edits": None, "node_check": None},
                {
                    "name": "fix_emits_dts",
                    "edits": {"src/index.ts": "export const val: number = 1 + 2;\n"},
                    "node_check": (
                        "const m = await import('./dist/index.js');"
                        "console.log(JSON.stringify({ val: m.val }));"
                    ),
                },
            ],
        },
        # 2. Watch: TS9011 default param + TS9009 non-trivial getter -> fix -> emits .d.ts
        {
            "id": "watch/param-default-and-accessor-recovery",
            "args": ["-p", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w2", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/index.ts": (
                    "export function f(x = 1 + 2): number { return x; }\n"
                    "export class Box {\n"
                    "    get label() { return 'a' + 'b'; }\n"
                    "}\n"
                ),
            },
            "phases": [
                {"name": "initial_param_and_getter_errors", "edits": None, "node_check": None},
                {
                    "name": "fix_with_annotations_and_literals",
                    "edits": {
                        "src/index.ts": (
                            "export function f(x: number = 1 + 2): number { return x; }\n"
                            "export class Box {\n"
                            "    get label() { return 'ab'; }\n"
                            "}\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/index.js');"
                        "const b = new m.Box();"
                        "console.log(JSON.stringify({ f: m.f(), label: b.label }));"
                    ),
                },
            ],
        },
        # 3. Watch: composite `-b -w` recovery from lib TS9010 + app TS6305 to clean dual-project emit
        {
            "id": "watch/build-solution-isolated-decl-recovery",
            "args": ["-b", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w3", "type": "module"}),
                "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True}),
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": "export const val = 1 + 2;\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True}),
                    "references": [{"path": "../lib"}],
                    "include": ["src/**/*"],
                }),
                "app/src/main.ts": (
                    "import { val } from '../../lib/dist/lib.js';\n"
                    "export const out: number = val + 10;\n"
                ),
            },
            "phases": [
                {"name": "initial_lib_ts9010_and_app_ts6305", "edits": None, "node_check": None},
                {
                    "name": "fix_lib_builds_both",
                    "edits": {"lib/src/lib.ts": "export const val: number = 1 + 2;\n"},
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g52-{name}-{case['name']}-"))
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
                    emitted_maps = collect_emitted_maps(work_dir)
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
                        "emitted_maps": emitted_maps,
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
                    "classic_emitted_maps": c["emitted_maps"],
                    "native_emitted_maps": n["emitted_maps"],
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
                if h["emitted_maps"] != c["emitted_maps"] and h["emitted_maps"] != n["emitted_maps"]:
                    reasons.append(f"emitted_maps mismatch: home={h['emitted_maps']} classic={c['emitted_maps']} native={n['emitted_maps']}")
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
    print(f"isolated-declarations matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g52-watch-{name}-"))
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
                    emitted_maps = collect_emitted_maps(work_dir)
                    node_res = run_node_check(work_dir, phase.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "phase": phase["name"],
                        "engine": name,
                        "watched_ready": "Watching for file changes." in norm,
                        "diagnostics": diags,
                        "emitted": emitted,
                        "emitted_maps": emitted_maps,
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
                    "classic_emitted_maps": c["emitted_maps"],
                    "native_emitted_maps": n["emitted_maps"],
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
                if h["emitted_maps"] != c["emitted_maps"] and h["emitted_maps"] != n["emitted_maps"]:
                    reasons.append(f"emitted_maps mismatch: home={h['emitted_maps']} classic={c['emitted_maps']} native={n['emitted_maps']}")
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
    print(f"isolated-declarations watch: {len(observations)} observations, {len(failures)} failures")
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
