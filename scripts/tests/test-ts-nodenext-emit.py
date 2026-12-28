#!/usr/bin/env python3
"""Goal 29 differential matrix and watch runner for Node16/NodeNext per-file ESM/CJS emit."""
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

CONTROL = Path(__file__).with_name("test-ts-nodenext-emit-controls.json")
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


def classify_js_file(rel: str, text: str) -> dict:
    """Classify emitted JS/MJS/CJS module format and structural invariants."""
    lines = [ln.strip() for ln in text.splitlines() if ln.strip() and not ln.strip().startswith("//#")]
    has_use_strict = bool(lines) and lines[0] == '"use strict";'
    has_esmodule_marker = 'Object.defineProperty(exports, "__esModule", { value: true });' in text
    has_export_syntax = any(ln.startswith("export ") or ln == "export {};" for ln in lines)
    has_import_syntax = any(ln.startswith("import ") for ln in lines)
    has_module_exports_assign = "module.exports =" in text
    has_cjs_exports = (
        has_esmodule_marker
        or "exports." in text
        or "module.exports" in text
        or "require(" in text
    )
    has_native_dynamic_import = bool(re.search(r"\bimport\(", text))
    has_lowered_dynamic_import = "Promise.resolve(" in text and "require(" in text
    if has_export_syntax or has_import_syntax:
        fmt = "esm"
    elif has_esmodule_marker:
        fmt = "cjs_esmodule"
    elif has_module_exports_assign:
        fmt = "cjs_export_equals"
    elif has_cjs_exports:
        fmt = "cjs"
    else:
        fmt = "script"
    return {
        "format": fmt,
        "use_strict": has_use_strict,
        "esmodule_marker": has_esmodule_marker,
        "empty_export_marker": any(ln == "export {};" for ln in lines),
        "native_dynamic_import": has_native_dynamic_import,
        "lowered_dynamic_import": has_lowered_dynamic_import,
        "has_source_map_url": "//# sourceMappingURL=" in text,
    }


def collect_outputs(work_dir: Path) -> dict:
    js_info: dict[str, dict] = {}
    dts_files: dict[str, str] = {}
    map_info: dict[str, dict] = {}
    emitted_names: list[str] = []
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if not (rel.startswith("dist/") or "/dist/" in rel):
            continue
        emitted_names.append(rel)
        text = p.read_text(encoding="utf-8")
        if rel.endswith((".d.ts", ".d.mts", ".d.cts")):
            dts_files[rel] = text
        elif rel.endswith(".map"):
            try:
                parsed = json.loads(text)
                map_info[rel] = {
                    "version": parsed.get("version"),
                    "file": parsed.get("file"),
                    "sources": parsed.get("sources"),
                    "has_mappings": bool(parsed.get("mappings")),
                }
            except json.JSONDecodeError:
                map_info[rel] = {"invalid_json": True}
        elif rel.endswith((".js", ".mjs", ".cjs")):
            js_info[rel] = classify_js_file(rel, text)
    return {
        "emitted": emitted_names,
        "js_info": js_info,
        "dts_files": dts_files,
        "map_info": map_info,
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


def cfg(extra: dict | None = None, include: list[str] | None = None) -> str:
    co: dict = {
        "target": "ES2022",
        "module": "NodeNext",
        "moduleResolution": "NodeNext",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        co.update(extra)
    obj: dict = {"compilerOptions": co}
    if include is not None:
        obj["include"] = include
    return json.dumps(obj, indent=2) + "\n"


def solution_files() -> dict[str, str]:
    co = {
        "target": "ES2022",
        "module": "NodeNext",
        "moduleResolution": "NodeNext",
        "strict": True,
        "composite": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/package.json": json.dumps({"name": "lib", "type": "commonjs"}, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": co, "include": ["src/**/*"]}, indent=2) + "\n",
        "lib/src/a.ts": "export const a: number = 10;\n",
        "app/package.json": json.dumps({"name": "app", "type": "module"}, indent=2) + "\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": co,
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/b.ts": "import { a } from '../../lib/src/a.js';\nexport const b: number = a + 5;\n",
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

    # 1. Mixed .mts / .cts / .ts under type: module
    add("format", "mixed-type-module", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const a = await import('./dist/a.mjs');"
            "const b = req('./dist/b.cjs');"
            "const c = await import('./dist/c.js');"
            "console.log(JSON.stringify({ a: a.a, b: b.b, add: b.add(5), c: c.c }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.mts": "export const a: number = 1;\n",
        "src/b.cts": "export const b: number = 2;\nexport function add(x: number): number { return x + b; }\n",
        "src/c.ts": "import { a } from './a.mjs';\nexport const c: number = a + 3;\n",
    })

    # 2. Mixed .mts / .cts / .ts under type: commonjs
    add("format", "mixed-type-cjs", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const a = await import('./dist/a.mjs');"
            "const b = req('./dist/b.cjs');"
            "const c = req('./dist/c.js');"
            "console.log(JSON.stringify({ a: a.a, b: b.b, c: c.c }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.mts": "export const a: number = 1;\n",
        "src/b.cts": "export const b: number = 2;\n",
        "src/c.ts": "import { b } from './b.cjs';\nexport const c: number = b + 3;\n",
    })

    # 3. Absent package.json defaults .ts to CommonJS while .mts stays ESM
    add("format", "no-package-json", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const a = await import('./dist/a.mjs');"
            "const c = req('./dist/c.js');"
            "console.log(JSON.stringify({ a: a.a, c: c.c }));"
        ),
    }], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.mts": "export const a: number = 1;\n",
        "src/c.ts": "export const c: number = 3;\n",
    })

    # 4. Nested package.json override (root module, subdir commonjs)
    add("format", "nested-package-override", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const root = await import('./dist/root.js');"
            "const sub = req('./dist/cjs/sub.js');"
            "console.log(JSON.stringify({ r: root.r, s: sub.s }));"
        ),
    }], {
        "package.json": json.dumps({"name": "root", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/root.ts": "export const r: number = 1;\n",
        "src/cjs/package.json": json.dumps({"type": "commonjs"}) + "\n",
        "src/cjs/sub.ts": "export const s: number = 2;\n",
        "dist/cjs/package.json": json.dumps({"type": "commonjs"}) + "\n",
    })

    # 5. module: Node16 / moduleResolution: Node16
    add("format", "node16-mixed", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const a = await import('./dist/a.mjs');"
            "const b = req('./dist/b.cjs');"
            "const c = await import('./dist/c.js');"
            "console.log(JSON.stringify({ a: a.a, b: b.b, c: c.c }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"module": "Node16", "moduleResolution": "Node16"}, ["src/**/*"]),
        "src/a.mts": "export const a: number = 1;\n",
        "src/b.cts": "export const b: number = 2;\n",
        "src/c.ts": "export const c: number = 3;\n",
    })

    # 6. Dynamic import() preserved in CJS (.cts and CJS .ts) so Node can load .mjs
    add("cjs", "dynamic-import-preserved", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const loader = req('./dist/loader.cjs');"
            "const main = req('./dist/main.js');"
            "console.log(JSON.stringify({ load: await loader.load(), run: await main.run() }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/esm.mts": "export const v: number = 42;\n",
        "src/loader.cts": "export async function load(): Promise<number> {\n    const m = await import('./esm.mjs');\n    return m.v;\n}\n",
        "src/main.ts": "export async function run(): Promise<number> {\n    const m = await import('./esm.mjs');\n    return m.v;\n}\n",
    })

    # 7. export = and import = require in .cts
    add("cjs", "export-equals-and-import-require", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const dep = req('./dist/dep.cjs');"
            "const use = req('./dist/use.cjs');"
            "console.log(JSON.stringify({ dep, doubled: use.doubled }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/dep.cts": "const val = 10;\nexport = val;\n",
        "src/use.cts": "import dep = require('./dep.cjs');\nexport const doubled: number = dep * 2;\n",
    })

    # 8. Default + named import interop in CJS under NodeNext
    add("cjs", "default-and-named-interop", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const use = req('./dist/use.js');"
            "console.log(JSON.stringify({ out: use.out }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/dep.ts": "export const x: number = 1;\nexport default function greet(): string { return 'hi'; }\n",
        "src/use.ts": "import greet, { x } from './dep.js';\nexport const out: string = greet() + String(x);\n",
    })

    # 9. Namespace import interop in CJS under NodeNext
    add("cjs", "namespace-import-interop", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const use = req('./dist/use.js');"
            "console.log(JSON.stringify({ out: use.out }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/dep.ts": "export const x: number = 7;\n",
        "src/use.ts": "import * as ns from './dep.js';\nexport const out: number = ns.x + 10;\n",
    })

    # 10. Forced module detection for files without import/export
    add("detection", "no-imports-exports-forced", [{"args": []}], {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/plain.ts": "const x = 1;\n",
        "src/plain.mts": "const y = 2;\n",
        "src/plain.cts": "const z = 3;\n",
    })

    # 11. allowJs .mjs / .cjs / .js under NodeNext
    add("allowjs", "mjs-cjs-js", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const a = await import('./dist/a.mjs');"
            "const b = req('./dist/b.cjs');"
            "const c = req('./dist/c.js');"
            "console.log(JSON.stringify({ a: a.a, b: b.b, c: c.c }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({"allowJs": True}, ["src/**/*"]),
        "src/a.mjs": "export const a = 1;\n",
        "src/b.cjs": "module.exports = { b: 2 };\n",
        "src/c.js": "export const c = 3;\n",
    })

    # 12. Declarations + sourceMap re-emit preserves per-file CJS/ESM format
    add("emit", "declarations-and-sourcemaps", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const a = await import('./dist/a.mjs');"
            "const b = req('./dist/b.cjs');"
            "const c = await import('./dist/c.js');"
            "console.log(JSON.stringify({ a: a.a, b: b.b, c: c.c }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"declaration": True, "sourceMap": True}, ["src/**/*"]),
        "src/a.mts": "export const a: number = 1;\n",
        "src/b.cts": "export const b: number = 2;\n",
        "src/c.ts": "export const c: number = 3;\n",
    })

    # 13. Incremental build reacts to package.json type flip
    add("incremental", "package-type-flip", [
        {"args": []},
        {
            "args": [],
            "edits": {"package.json": json.dumps({"name": "p", "type": "module"}) + "\n"},
        },
    ], {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({"incremental": True}, ["src/**/*"]),
        "src/c.ts": "export const c: number = 3;\n",
    })

    # 14. Solution -b across CJS lib and ESM app
    add("build", "solution-cjs-lib-and-esm-app", [
        {"args": ["-b"]},
        {"args": ["-b"]},
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/mixed-edit-cts",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "tsconfig.json": cfg({}, ["src/**/*"]),
                "src/a.mts": "export const a: number = 1;\n",
                "src/b.cts": "export const b: number = 2;\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": (
                        "import { createRequire } from 'node:module';"
                        "const req = createRequire(import.meta.url);"
                        "const a = await import('./dist/a.mjs');"
                        "const b = req('./dist/b.cjs');"
                        "console.log(JSON.stringify({ a: a.a, b: b.b }));"
                    ),
                },
                {
                    "name": "edit_cts",
                    "edits": {"src/b.cts": "export const b: number = 99;\n"},
                    "node_check": (
                        "import { createRequire } from 'node:module';"
                        "const req = createRequire(import.meta.url);"
                        "const b = req('./dist/b.cjs');"
                        "console.log(JSON.stringify({ b: b.b }));"
                    ),
                },
            ],
        },
        {
            "id": "watch/package-type-flip",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
                "tsconfig.json": cfg({}, ["src/**/*"]),
                "src/c.ts": "export const c: number = 3;\n",
            },
            "phases": [
                {"name": "initial", "edits": None, "node_check": None},
                {
                    "name": "flip_to_module",
                    "edits": {"package.json": json.dumps({"name": "p", "type": "module"}) + "\n"},
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/solution-build-nodenext",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "edits": None, "node_check": None},
                {
                    "name": "edit_lib",
                    "edits": {"lib/src/a.ts": "export const a: number = 25;\n"},
                    "node_check": None,
                },
            ],
        },
    ]


def drain_fd(fd: int, duration: float) -> str:
    end = time.monotonic() + duration
    chunks: list[bytes] = []
    while time.monotonic() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if not r:
            continue
        data = os.read(fd, 65536)
        if not data:
            break
        chunks.append(data)
    return b"".join(chunks).decode("utf-8", errors="replace")


def wait_for_watch_cycle(proc: subprocess.Popen, timeout: float = 25.0) -> str:
    assert proc.stdout is not None
    fd = proc.stdout.fileno()
    buf = ""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buf += chunk.decode("utf-8", errors="replace")
            if "Watching for file changes." in buf:
                buf += drain_fd(fd, 0.35)
                return buf
    return buf


def compare_outputs(home: dict, classic: dict, native: dict) -> list[str]:
    reasons: list[str] = []
    if home["emitted"] != classic["emitted"] and home["emitted"] != native["emitted"]:
        reasons.append(f"emitted mismatch: home={home['emitted']} classic={classic['emitted']} native={native['emitted']}")
    if home["js_info"] != classic["js_info"] and home["js_info"] != native["js_info"]:
        reasons.append(f"js_info mismatch: home={home['js_info']} classic={classic['js_info']} native={native['js_info']}")
    if home["dts_files"] != classic["dts_files"] and home["dts_files"] != native["dts_files"]:
        reasons.append(f"dts_files mismatch: home={home['dts_files']} classic={classic['dts_files']} native={native['dts_files']}")
    if home["map_info"] != classic["map_info"] and home["map_info"] != native["map_info"]:
        reasons.append(f"map_info mismatch: home={home['map_info']} classic={classic['map_info']} native={native['map_info']}")
    if home.get("node_check") is not None:
        if home["node_check"] != classic["node_check"] and home["node_check"] != native["node_check"]:
            reasons.append(f"node_check mismatch: home={home['node_check']} classic={classic['node_check']} native={native['node_check']}")
        if home["node_check"]["exit"] != 0:
            reasons.append(f"node_check exited non-zero: {home['node_check']}")
    return reasons


def load_controls() -> dict:
    if CONTROL.exists():
        return json.loads(CONTROL.read_text(encoding="utf-8"))
    return {"matrix": {}, "watch": {}}


def run_matrix(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in matrix_cases():
        case_id = case["id"]
        by_step: dict[int, dict[str, dict]] = {}

        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g29-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                for step_idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        time.sleep(0.05)
                        apply_edits(work_dir, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=work_dir,
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    norm_out = normalize_output(proc.stdout + proc.stderr, work_dir)
                    outputs = collect_outputs(work_dir)
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    row = {
                        "case": case_id,
                        "step": step_idx,
                        "engine": eng_name,
                        "args": step["args"],
                        "exit": proc.returncode,
                        "diagnostics": extract_diagnostics(norm_out),
                        **outputs,
                        "node_check": node_res,
                    }
                    observations.append(row)
                    by_step.setdefault(step_idx, {})[eng_name] = row

        for step_idx, step_rows in sorted(by_step.items()):
            c_row = step_rows["classic"]
            n_row = step_rows["native"]
            key = f"{case_id}#{step_idx}"
            if args.controls_only:
                controls.setdefault("matrix", {})[key] = {
                    "classic_exit": c_row["exit"],
                    "native_exit": n_row["exit"],
                    "classic_js_info": c_row["js_info"],
                    "native_js_info": n_row["js_info"],
                    "classic_node_check": c_row["node_check"],
                    "native_node_check": n_row["node_check"],
                    "sdk_agrees_exactly": (
                        c_row["exit"] == n_row["exit"]
                        and c_row["emitted"] == n_row["emitted"]
                        and c_row["js_info"] == n_row["js_info"]
                        and c_row["dts_files"] == n_row["dts_files"]
                        and c_row["node_check"] == n_row["node_check"]
                    ),
                }
            else:
                h_row = step_rows["home"]
                reasons: list[str] = []
                if h_row["exit"] not in (c_row["exit"], n_row["exit"]):
                    reasons.append(f"exit home={h_row['exit']} classic={c_row['exit']} native={n_row['exit']}")
                if h_row["diagnostics"] != c_row["diagnostics"] and h_row["diagnostics"] != n_row["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h_row['diagnostics']} classic={c_row['diagnostics']} native={n_row['diagnostics']}")
                reasons.extend(compare_outputs(h_row, c_row, n_row))
                if reasons:
                    failures.append({
                        "case": case_id,
                        "step": step_idx,
                        "reasons": reasons,
                        "home": h_row,
                        "classic": c_row,
                        "native": n_row,
                    })

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    report = {
        "mode": "matrix",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"nodenext-emit matrix: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
    return report


def run_watch(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in watch_cases():
        case_id = case["id"]
        by_phase: dict[str, dict[str, dict]] = {}
        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g29-w-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                proc = subprocess.Popen(
                    [exe, *case["args"]],
                    cwd=work_dir,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                )
                try:
                    for phase in case["phases"]:
                        if phase["edits"]:
                            time.sleep(0.35)
                            apply_edits(work_dir, phase["edits"])
                        raw_out = wait_for_watch_cycle(proc, timeout=25.0)
                        norm_out = normalize_output(raw_out, work_dir)
                        has_errors = "Found 0 errors." not in norm_out
                        outputs = collect_outputs(work_dir)
                        node_res = run_node_check(work_dir, phase.get("node_check"))
                        row = {
                            "case": case_id,
                            "phase": phase["name"],
                            "engine": eng_name,
                            "args": case["args"],
                            "has_errors": has_errors,
                            "diagnostics": extract_diagnostics(norm_out),
                            **outputs,
                            "node_check": node_res,
                        }
                        observations.append(row)
                        by_phase.setdefault(phase["name"], {})[eng_name] = row
                finally:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=5)

        for phase in case["phases"]:
            pname = phase["name"]
            prows = by_phase[pname]
            c_row = prows["classic"]
            n_row = prows["native"]
            key = f"{case_id}#{pname}"
            if args.controls_only:
                controls.setdefault("watch", {})[key] = {
                    "classic_has_errors": c_row["has_errors"],
                    "native_has_errors": n_row["has_errors"],
                    "classic_js_info": c_row["js_info"],
                    "native_js_info": n_row["js_info"],
                    "classic_node_check": c_row["node_check"],
                    "native_node_check": n_row["node_check"],
                    "sdk_agrees_exactly": (
                        c_row["has_errors"] == n_row["has_errors"]
                        and c_row["js_info"] == n_row["js_info"]
                        and c_row["node_check"] == n_row["node_check"]
                    ),
                }
            else:
                h_row = prows["home"]
                reasons: list[str] = []
                if h_row["has_errors"] != c_row["has_errors"] and h_row["has_errors"] != n_row["has_errors"]:
                    reasons.append(f"has_errors mismatch: home={h_row['has_errors']} classic={c_row['has_errors']} native={n_row['has_errors']}")
                reasons.extend(compare_outputs(h_row, c_row, n_row))
                if reasons:
                    failures.append({
                        "case": case_id,
                        "phase": pname,
                        "reasons": reasons,
                        "home": h_row,
                        "classic": c_row,
                        "native": n_row,
                    })

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    report = {
        "mode": "watch",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"nodenext-emit watch: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
    return report


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["matrix", "watch"], required=True)
    ap.add_argument("--output", required=True)
    ap.add_argument("--home", default=str(Path("zig-out/bin/home-tsc").resolve()))
    ap.add_argument("--classic", default="/opt/homebrew/lib/node_modules/typescript/bin/tsc")
    ap.add_argument("--native", default="/Users/glennmichaeltorregosa/.bun/install/cache/@typescript/typescript-darwin-arm64@7.0.2@@@1/lib/tsc")
    ap.add_argument("--controls-only", action="store_true")
    args = ap.parse_args()
    report = run_matrix(args) if args.mode == "matrix" else run_watch(args)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
