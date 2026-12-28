#!/usr/bin/env python3
"""Goal 49 differential matrix and watch runner for control-flow strictness flags parity."""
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

CONTROL = Path(__file__).with_name("test-ts-control-flow-flags-controls.json")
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
        "noImplicitReturns": True,
        "noFallthroughCasesInSwitch": True,
        "allowUnreachableCode": False,
        "allowUnusedLabels": False,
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

    # 1. noImplicitReturns: unannotated, number | undefined, async Promise<number | undefined>, arrows, clean controls
    add("returns", "implicit-returns-union-async-arrow", [{"args": []}], {
        "package.json": jdump({"name": "cf1", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function unannotated(x: number) {\n"
            "    if (x > 0) return 1;\n"
            "}\n"
            "export function explicitVoid(x: number): void {\n"
            "    if (x > 0) return;\n"
            "}\n"
            "export function explicitAny(x: number): any {\n"
            "    if (x > 0) return 1;\n"
            "}\n"
            "export function explicitUndef(x: number): number | undefined {\n"
            "    if (x > 0) return x;\n"
            "}\n"
            "export function onlyImplicitVoid(x: number) {\n"
            "    if (x > 0) {\n"
            "        const y = x;\n"
            "        void y;\n"
            "    }\n"
            "}\n"
            "export async function asyncMaybe(x: number): Promise<number | undefined> {\n"
            "    if (x > 0) return x;\n"
            "}\n"
            "export const arrowMaybe = (x: number) => {\n"
            "    if (x > 0) return 1;\n"
            "};\n"
            "export const arrowExplicit = (x: number): number | undefined => {\n"
            "    if (x > 0) return 1;\n"
            "};\n"
            "export function alwaysReturns(x: number): number {\n"
            "    if (x > 0) {\n"
            "        return x;\n"
            "    } else {\n"
            "        return -x;\n"
            "    }\n"
            "}\n"
        ),
    })

    # 2. noImplicitReturns: false -> number | undefined conditional return is clean (NO bogus TS2366) + Node check
    add("returns", "union-return-clean-when-flag-off", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ pos: m.maybe(5), neg: m.maybe(-1) ?? null }));"
        ),
    }], {
        "package.json": jdump({"name": "cf2", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"noImplicitReturns": False}), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function maybe(x: number): number | undefined {\n"
            "    if (x > 0) return x;\n"
            "}\n"
        ),
    })

    # 3. TS2366 & TS2355 preserved alongside noImplicitReturns
    add("returns", "ts2366-and-ts2355-preserved", [{"args": []}], {
        "package.json": jdump({"name": "cf3", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function emptyUndef(): number | undefined {}\n"
            "export function missingReturn(x: number): number {\n"
            "    if (x > 0) return x;\n"
            "}\n"
        ),
    })

    # 4. noFallthroughCasesInSwitch: fallthrough, partial-if, stacked empty cases, throw/return/break + Node check
    add("switch", "fallthrough-cases-and-exemptions", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ c1: m.classify(1), c2: m.classify(2), c9: m.classify(9) }));"
        ),
    }], {
        "package.json": jdump({"name": "cf4", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function classify(x: number): number {\n"
            "    let r = 0;\n"
            "    switch (x) {\n"
            "        case 1:\n"
            "            r = 1;\n"
            "        case 2:\n"
            "        case 3:\n"
            "            r = 3;\n"
            "            break;\n"
            "        case 4:\n"
            "            if (x > 10) return 4;\n"
            "        case 5:\n"
            "            throw new Error('five');\n"
            "        default:\n"
            "            r = 9;\n"
            "    }\n"
            "    return r;\n"
            "}\n"
        ),
    })

    # 5. noFallthroughCasesInSwitch: false -> clean + Node check
    add("switch", "default-disabled-clean", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.fall(1) }));"
        ),
    }], {
        "package.json": jdump({"name": "cf5", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"noFallthroughCasesInSwitch": False}), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function fall(x: number): number {\n"
            "    let r = 0;\n"
            "    switch (x) {\n"
            "        case 1:\n"
            "            r += 1;\n"
            "        case 2:\n"
            "            r += 2;\n"
            "            break;\n"
            "    }\n"
            "    return r;\n"
            "}\n"
        ),
    })

    # 6. allowUnreachableCode: false -> return, throw, break, if/else, arrow, hoisted fn exempt
    add("unreachable", "return-throw-break-ifelse-arrow", [{"args": []}], {
        "package.json": jdump({"name": "cf6", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function afterReturn(): number {\n"
            "    return 1;\n"
            "    const dead = 2;\n"
            "    return dead;\n"
            "}\n"
            "export function afterThrow(): number {\n"
            "    throw new Error('boom');\n"
            "    return 1;\n"
            "}\n"
            "export function afterBreak(): number {\n"
            "    for (let i = 0; i < 3; i++) {\n"
            "        break;\n"
            "        const x = i;\n"
            "        void x;\n"
            "    }\n"
            "    return 0;\n"
            "}\n"
            "export function afterIfElse(b: boolean): number {\n"
            "    if (b) {\n"
            "        return 1;\n"
            "    } else {\n"
            "        throw new Error('x');\n"
            "    }\n"
            "    return 2;\n"
            "}\n"
            "export function hoistedFn(): number {\n"
            "    return helper();\n"
            "    function helper() { return 7; }\n"
            "}\n"
            "export const arrowDead = () => {\n"
            "    return 1;\n"
            "    return 2;\n"
            "};\n"
        ),
    })

    # 7. allowUnreachableCode: true -> clean + Node check
    add("unreachable", "allowed-when-true", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.run() }));"
        ),
    }], {
        "package.json": jdump({"name": "cf7", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"allowUnreachableCode": True}), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function run(): number {\n"
            "    return 42;\n"
            "    return 99;\n"
            "}\n"
        ),
    })

    # 8. allowUnusedLabels: false -> unused loop, nested, block, arrow vs used outer/block + Node check
    add("labels", "unused-nested-and-block-labels", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ count: m.run() }));"
        ),
    }], {
        "package.json": jdump({"name": "cf8", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function run(): number {\n"
            "    let count = 0;\n"
            "    outer: for (let i = 0; i < 2; i++) {\n"
            "        inner: for (let j = 0; j < 2; j++) {\n"
            "            count += 1;\n"
            "            if (j === 0) continue outer;\n"
            "        }\n"
            "    }\n"
            "    unusedBlock: {\n"
            "        count += 10;\n"
            "    }\n"
            "    usedBlock: {\n"
            "        count += 100;\n"
            "        break usedBlock;\n"
            "    }\n"
            "    return count;\n"
            "}\n"
            "export const arrowLabel = () => {\n"
            "    deadLbl: {\n"
            "        const a = 1;\n"
            "        void a;\n"
            "    }\n"
            "    return 1;\n"
            "};\n"
        ),
    })

    # 9. allowUnusedLabels: true -> clean + Node check
    add("labels", "allowed-when-true", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ v: m.run() }));"
        ),
    }], {
        "package.json": jdump({"name": "cf9", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"allowUnusedLabels": True}), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function run(): number {\n"
            "    ignoredLbl: {\n"
            "        return 5;\n"
            "    }\n"
            "}\n"
        ),
    })

    # 10. CLI overrides + --showConfig (2 steps)
    add("cli", "overrides-and-showconfig", [
        {
            "args": [
                "--noImplicitReturns", "false",
                "--noFallthroughCasesInSwitch", "false",
                "--allowUnreachableCode", "true",
                "--allowUnusedLabels", "true",
            ],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ v: m.all(1) }));"
            ),
        },
        {
            "args": [
                "--noImplicitReturns", "true",
                "--noFallthroughCasesInSwitch", "true",
                "--allowUnreachableCode", "false",
                "--allowUnusedLabels", "false",
                "--showConfig",
            ],
            "show_config_keys": [
                "noImplicitReturns",
                "noFallthroughCasesInSwitch",
                "allowUnreachableCode",
                "allowUnusedLabels",
            ],
        },
    ], {
        "package.json": jdump({"name": "cf10", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/a.ts": (
            "export function all(x: number): number | undefined {\n"
            "    unused: {\n"
            "        switch (x) {\n"
            "            case 1:\n"
            "                x += 1;\n"
            "            case 2:\n"
            "                return x;\n"
            "                return 0;\n"
            "        }\n"
            "    }\n"
            "}\n"
        ),
    })

    # 11. Incremental fix & warm rebuild (2 steps)
    add("incremental", "fix-control-flow-and-rebuild", [
        {"args": []},
        {
            "args": [],
            "edits": {
                "src/a.ts": (
                    "export function evalCode(x: number): number {\n"
                    "    switch (x) {\n"
                    "        case 1:\n"
                    "            return 10;\n"
                    "        default:\n"
                    "            return 20;\n"
                    "    }\n"
                    "}\n"
                ),
            },
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ a: m.evalCode(1), b: m.evalCode(2) }));"
            ),
        },
    ], {
        "package.json": jdump({"name": "cf11", "type": "module"}),
        "tsconfig.json": jdump({
            "compilerOptions": base_co({
                "incremental": True,
                "tsBuildInfoFile": "dist/project.tsbuildinfo",
            }),
            "include": ["src/**/*"],
        }),
        "src/a.ts": (
            "export function evalCode(x: number): number | undefined {\n"
            "    dead: {\n"
            "        switch (x) {\n"
            "            case 1:\n"
            "                x += 1;\n"
            "            case 2:\n"
            "                return x;\n"
            "                return 99;\n"
            "        }\n"
            "    }\n"
            "}\n"
        ),
    })

    # 12. Composite -b solution with all 4 flags (2 steps)
    add("build", "composite-solution-control-flow", [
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
                    "import { step } from '../../lib/dist/lib.js';\n"
                    "export function run(x: number): number | undefined {\n"
                    "    deadLbl: {\n"
                    "        switch (x) {\n"
                    "            case 1:\n"
                    "                x = step(x);\n"
                    "            case 2:\n"
                    "                return x;\n"
                    "                return 0;\n"
                    "        }\n"
                    "    }\n"
                    "}\n"
                    "export const out: number = run(1) ?? 0;\n"
                ),
            },
        },
    ], {
        "package.json": jdump({"name": "cf12", "type": "module"}),
        "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
        "lib/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "include": ["src/**/*"],
        }),
        "lib/src/lib.ts": "export function step(n: number): number { return n + 1; }\n",
        "app/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "references": [{"path": "../lib"}],
            "include": ["src/**/*"],
        }),
        "app/src/main.ts": (
            "import { step } from '../../lib/dist/lib.js';\n"
            "export const out = step(41);\n"
        ),
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        # 1. Watch: TS7030 + TS7029 -> clean recovery + Node check
        {
            "id": "watch/implicit-return-and-fallthrough-recovery",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w1", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/a.ts": (
                    "export function pick(x: number): number | undefined {\n"
                    "    switch (x) {\n"
                    "        case 1:\n"
                    "            x += 1;\n"
                    "        case 2:\n"
                    "            return x;\n"
                    "    }\n"
                    "}\n"
                ),
            },
            "phases": [
                {"name": "initial_errors", "edits": None, "node_check": None},
                {
                    "name": "fix_all",
                    "edits": {
                        "src/a.ts": (
                            "export function pick(x: number): number | undefined {\n"
                            "    switch (x) {\n"
                            "        case 1:\n"
                            "            return x + 1;\n"
                            "        case 2:\n"
                            "            return x;\n"
                            "        default:\n"
                            "            return undefined;\n"
                            "    }\n"
                            "}\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/a.js');"
                        "console.log(JSON.stringify({ v1: m.pick(1), v9: m.pick(9) ?? null }));"
                    ),
                },
            ],
        },
        # 2. Watch: TS7027 + TS7028 -> clean recovery + Node check
        {
            "id": "watch/unreachable-and-unused-label-recovery",
            "args": ["-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w2", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/a.ts": (
                    "export function compute(): number {\n"
                    "    deadLbl: {\n"
                    "        return 10;\n"
                    "        return 20;\n"
                    "    }\n"
                    "}\n"
                ),
            },
            "phases": [
                {"name": "initial_unreachable_and_label", "edits": None, "node_check": None},
                {
                    "name": "fix_unreachable_and_label",
                    "edits": {
                        "src/a.ts": (
                            "export function compute(): number {\n"
                            "    liveLbl: {\n"
                            "        if (Math.random() < 0) break liveLbl;\n"
                            "        return 10;\n"
                            "    }\n"
                            "    return 20;\n"
                            "}\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/a.js');"
                        "console.log(JSON.stringify({ v: m.compute() }));"
                    ),
                },
            ],
        },
        # 3. Watch: composite `-b -w` introducing TS7030, TS7027, TS7028
        {
            "id": "watch/build-solution-control-flow-edit",
            "args": ["-b", "tsconfig.json", "-w", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w3", "type": "module"}),
                "tsconfig.json": jdump({"files": [], "references": [{"path": "lib"}, {"path": "app"}]}),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True}),
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": "export function inc(n: number): number { return n + 1; }\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": base_co({"composite": True, "declaration": True}),
                    "references": [{"path": "../lib"}],
                    "include": ["src/**/*"],
                }),
                "app/src/main.ts": (
                    "import { inc } from '../../lib/dist/lib.js';\n"
                    "export const out = inc(9);\n"
                ),
            },
            "phases": [
                {"name": "initial_clean_build", "edits": None, "node_check": None},
                {
                    "name": "introduce_control_flow_errors",
                    "edits": {
                        "app/src/main.ts": (
                            "import { inc } from '../../lib/dist/lib.js';\n"
                            "export function run(x: number): number | undefined {\n"
                            "    unusedLbl: {\n"
                            "        if (x > 0) {\n"
                            "            return inc(x);\n"
                            "            return 0;\n"
                            "        }\n"
                            "    }\n"
                            "}\n"
                            "export const out: number = run(9) ?? 0;\n"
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g49-{name}-{case['name']}-"))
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
    print(f"control-flow-flags matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g49-watch-{name}-"))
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
    print(f"control-flow-flags watch: {len(observations)} observations, {len(failures)} failures")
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
