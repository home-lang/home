#!/usr/bin/env python3
"""Goal 33 differential matrix and watch runner for useDefineForClassFields emit parity."""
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

CONTROL = Path(__file__).with_name("test-ts-class-fields-controls.json")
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


def extract_tsfiles(norm_text: str) -> list[str]:
    return sorted(ln for ln in norm_text.splitlines() if ln.startswith("TSFILE: "))


def summarize_js_file(text: str) -> dict:
    return {
        "uses_define_property": "Object.defineProperty(" in text,
        "has_static_this_assign": "static { this." in text,
        "has_source_map_url": "//# sourceMappingURL=" in text,
    }


def collect_outputs(work_dir: Path) -> dict:
    emitted: list[str] = []
    js_info: dict[str, dict] = {}
    dts_files: dict[str, str] = {}
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if not (rel.startswith("dist/") or "/dist/" in rel):
            continue
        emitted.append(rel)
        text = p.read_bytes().decode("utf-8", errors="replace")
        if rel.endswith((".js", ".mjs", ".cjs")):
            js_info[rel] = summarize_js_file(text)
        elif rel.endswith((".d.ts", ".d.mts", ".d.cts")):
            dts_files[rel] = text
    return {
        "emitted": emitted,
        "js_info": js_info,
        "dts_files": dts_files,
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
        "module": "ESNext",
        "moduleResolution": "Bundler",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        for k, v in extra.items():
            if v is None:
                co.pop(k, None)
            else:
                co[k] = v
    obj: dict = {"compilerOptions": co}
    if include is not None:
        obj["include"] = include
    return json.dumps(obj, indent=2) + "\n"


def solution_files() -> dict[str, str]:
    return {
        "package.json": json.dumps({"name": "sol", "type": "module"}) + "\n",
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./base"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "base/tsconfig.json": cfg({
            "composite": True,
            "declaration": True,
            "sourceMap": True,
            "useDefineForClassFields": False,
        }, ["src/**/*"]),
        "base/src/index.ts": (
            "export class Base {\n"
            "  log: string[] = [];\n"
            "  amount: number = 10;\n"
            "  uninit?: number;\n"
            "  declare amb: string;\n"
            "  constructor(public name: string) { this.log.push('base:' + name); }\n"
            "}\n"
        ),
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "useDefineForClassFields": False,
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
            "references": [{"path": "../base"}],
        }, indent=2) + "\n",
        "app/src/main.ts": (
            "import { Base } from '../../base/dist/index.js';\n"
            "export class Sub extends Base {\n"
            "  doubled: number = this.amount * 2;\n"
            "  extra?: string;\n"
            "  constructor(name: string, public tag: string) {\n"
            "    super(name);\n"
            "    this.log.push('sub:' + tag + ':' + String(this.doubled));\n"
            "  }\n"
            "}\n"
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

    # 1. ES2022 default (useDefineForClassFields = true): own properties for p, x, y; declare z erased; shadows base setter
    add("es2022", "default-true-define-semantics", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const a = new m.Sub(7);"
            "console.log(JSON.stringify({ keys: Object.getOwnPropertyNames(a), p: a.p, x: a.x, hasY: Object.hasOwn(a, 'y'), hasZ: Object.hasOwn(a, 'z'), log: a.log }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": (
            "export class Base {\n"
            "  log: string[] = [];\n"
            "  set x(v: number) { this.log.push('setter:' + String(v)); }\n"
            "  get x(): number { return 0; }\n"
            "}\n"
            "export class Sub extends Base {\n"
            "  x = 1;\n"
            "  y?: number;\n"
            "  declare z: string;\n"
            "  constructor(public p: number) { super(); }\n"
            "}\n"
        ),
    })

    # 2. ES2022 explicit useDefineForClassFields: false: omits y and declare z, invokes base setter ([[Set]])
    add("es2022", "explicit-false-assign-semantics", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const a = new m.Sub(7);"
            "console.log(JSON.stringify({ keys: Object.getOwnPropertyNames(a), p: a.p, hasY: Object.hasOwn(a, 'y'), hasZ: Object.hasOwn(a, 'z'), log: a.log }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"useDefineForClassFields": False}, ["src/**/*"]),
        "src/a.ts": (
            "export class Base {\n"
            "  log: string[] = [];\n"
            "  set x(v: number) { this.log.push('setter:' + String(v)); }\n"
            "  get x(): number { return 0; }\n"
            "}\n"
            "export class Sub extends Base {\n"
            "  x = 1;\n"
            "  y?: number;\n"
            "  declare z: string;\n"
            "  constructor(public p: number) { super(); }\n"
            "}\n"
        ),
    })

    # 3. ES2021 defaults useDefineForClassFields to false
    add("target-default", "es2021-defaults-false", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const a = new m.Sub(9);"
            "console.log(JSON.stringify({ keys: Object.getOwnPropertyNames(a), p: a.p, hasY: Object.hasOwn(a, 'y'), hasZ: Object.hasOwn(a, 'z'), log: a.log }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"target": "ES2021"}, ["src/**/*"]),
        "src/a.ts": (
            "export class Base {\n"
            "  log: string[] = [];\n"
            "  set x(v: number) { this.log.push('setter:' + String(v)); }\n"
            "  get x(): number { return 0; }\n"
            "}\n"
            "export class Sub extends Base {\n"
            "  x = 1;\n"
            "  y?: number;\n"
            "  declare z: string;\n"
            "  constructor(public p: number) { super(); }\n"
            "}\n"
        ),
    })

    # 4. ES2021 explicit useDefineForClassFields: true lowers via Object.defineProperty
    add("target-default", "es2021-explicit-true-define-property", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const a = new m.Sub(5);"
            "console.log(JSON.stringify({ keys: Object.getOwnPropertyNames(a), p: a.p, x: a.x, hasY: Object.hasOwn(a, 'y'), y: a.y, hasZ: Object.hasOwn(a, 'z'), sc: m.Sub.sc, hasSu: Object.hasOwn(m.Sub, 'su'), log: a.log }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"target": "ES2021", "useDefineForClassFields": True}, ["src/**/*"]),
        "src/a.ts": (
            "export class Base {\n"
            "  log: string[] = [];\n"
            "  set x(v: number) { this.log.push('setter:' + String(v)); }\n"
            "  get x(): number { return 0; }\n"
            "}\n"
            "export class Sub extends Base {\n"
            "  static sc = 11;\n"
            "  static su?: number;\n"
            "  x = 1;\n"
            "  y?: number;\n"
            "  declare z: string;\n"
            "  constructor(public p: number) { super(); }\n"
            "}\n"
        ),
    })

    # 5. Derived class super() -> param prop -> field init -> ctor body ordering under false
    add("derived", "false-super-order-and-param-prop", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const s = new m.Sub('abc');"
            "console.log(JSON.stringify({ tag: s.tag, log: s.log, hasOther: Object.hasOwn(s, 'other') }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"useDefineForClassFields": False}, ["src/**/*"]),
        "src/a.ts": (
            "export class Base {\n"
            "  log: string[] = [];\n"
            "  set val(v: number) { this.log.push('set:' + String(v)); }\n"
            "  get val(): number { return 0; }\n"
            "}\n"
            "export class Sub extends Base {\n"
            "  val = this.tag.length;\n"
            "  other?: number;\n"
            "  constructor(public tag: string) {\n"
            "    super();\n"
            "    this.log.push('sub:' + this.tag);\n"
            "  }\n"
            "}\n"
        ),
    })

    # 6. Derived class with NO explicit ctor under useDefineForClassFields: false
    add("derived", "false-synthesized-ctor", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const s = new m.Sub('hero');"
            "console.log(JSON.stringify({ name: s.name, extra: s.extra, log: s.log, hasUninit: Object.hasOwn(s, 'uninit') }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"useDefineForClassFields": False}, ["src/**/*"]),
        "src/a.ts": (
            "export class Base {\n"
            "  log: string[] = [];\n"
            "  constructor(public name: string) { this.log.push('base:' + name); }\n"
            "}\n"
            "export class Sub extends Base {\n"
            "  extra = 'ok';\n"
            "  uninit?: number;\n"
            "}\n"
        ),
    })

    # 7. declare field preserves base-initialized property under useDefineForClassFields: true
    add("derived", "true-declare-preserves-inherited", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const s = new m.Sub();"
            "console.log(JSON.stringify({ inherited: s.inherited, ownY: Object.hasOwn(s, 'y'), y: s.y }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"useDefineForClassFields": True}, ["src/**/*"]),
        "src/a.ts": (
            "export class Base {\n"
            "  inherited: number;\n"
            "  constructor() { this.inherited = 99; }\n"
            "}\n"
            "export class Sub extends Base {\n"
            "  declare inherited: number;\n"
            "  y?: number;\n"
            "}\n"
        ),
    })

    # 8. Static fields under false (static { this.count = 1; }) vs true (static count = 1; static empty;)
    add("static", "false-vs-true-static-fields", [
        {
            "args": ["--useDefineForClassFields", "false"],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ log: m.Base.log, hasEmpty: Object.hasOwn(m.Sub, 'empty'), hasAmb: Object.hasOwn(m.Sub, 'amb') }));"
            ),
        },
        {
            "args": ["--useDefineForClassFields", "true"],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify({ log: m.Base.log, count: m.Sub.count, hasEmpty: Object.hasOwn(m.Sub, 'empty'), hasAmb: Object.hasOwn(m.Sub, 'amb') }));"
            ),
        },
    ], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": (
            "export class Base {\n"
            "  static log: string[] = [];\n"
            "  static set count(v: number) { Base.log.push('static-set:' + String(v)); }\n"
            "  static get count(): number { return 0; }\n"
            "}\n"
            "export class Sub extends Base {\n"
            "  static count = 5;\n"
            "  static empty?: string;\n"
            "  static declare amb: number;\n"
            "}\n"
        ),
    })

    # 9. Computed property key & private field under useDefineForClassFields: false
    add("fields", "computed-and-private-under-false", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const a = new m.A();"
            "console.log(JSON.stringify({ dyn: a.dyn, hasK: Object.hasOwn(a, 'k'), sec: a.getSec() }));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"useDefineForClassFields": False}, ["src/**/*"]),
        "src/a.ts": (
            "const k = 'dyn' as const;\n"
            "export class A {\n"
            "  #sec = 10;\n"
            "  #uninit?: number;\n"
            "  [k] = 20;\n"
            "  getSec(): number { return this.#sec; }\n"
            "}\n"
        ),
    })

    # 10. CLI --useDefineForClassFields override on ES2022
    add("flags", "cli-override-true-to-false", [
        {
            "args": [],
            "node_check": "const m = await import('./dist/a.js'); const a = new m.A(); console.log(JSON.stringify({ hasY: Object.hasOwn(a, 'y'), x: a.x }));",
        },
        {
            "args": ["--useDefineForClassFields", "false"],
            "node_check": "const m = await import('./dist/a.js'); const a = new m.A(); console.log(JSON.stringify({ hasY: Object.hasOwn(a, 'y'), x: a.x }));",
        },
    ], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export class A { x = 3; y?: number; }\n",
    })

    # 11. Incremental cold -> edit uninitialized field to initialized -> warm
    add("incremental", "class-field-edit", [
        {
            "args": [],
            "node_check": "const m = await import('./dist/a.js'); const a = new m.A(); console.log(JSON.stringify({ x: a.x, hasY: Object.hasOwn(a, 'y') }));",
        },
        {
            "args": [],
            "edits": {"src/a.ts": "export class A { x = 2; y: number = 9; }\n"},
            "node_check": "const m = await import('./dist/a.js'); const a = new m.A(); console.log(JSON.stringify({ x: a.x, hasY: Object.hasOwn(a, 'y'), y: a.y }));",
        },
        {
            "args": [],
            "node_check": "const m = await import('./dist/a.js'); const a = new m.A(); console.log(JSON.stringify({ x: a.x, hasY: Object.hasOwn(a, 'y'), y: a.y }));",
        },
    ], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"useDefineForClassFields": False, "incremental": True}, ["src/**/*"]),
        "src/a.ts": "export class A { x = 1; y?: number; }\n",
    })

    # 12. Solution -b cold + warm with composite library using useDefineForClassFields: false
    add("build", "solution-composite-class-fields", [
        {
            "args": ["-b", "--listEmittedFiles"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "const s = new m.Sub('n', 't');"
                "console.log(JSON.stringify({ log: s.log, doubled: s.doubled, hasUninit: Object.hasOwn(s, 'uninit'), hasExtra: Object.hasOwn(s, 'extra'), hasAmb: Object.hasOwn(s, 'amb') }));"
            ),
        },
        {
            "args": ["-b", "--listEmittedFiles"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "const s = new m.Sub('n', 't');"
                "console.log(JSON.stringify({ log: s.log, doubled: s.doubled, hasUninit: Object.hasOwn(s, 'uninit'), hasExtra: Object.hasOwn(s, 'extra'), hasAmb: Object.hasOwn(s, 'amb') }));"
            ),
        },
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/ordinary-field-init-toggle",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "tsconfig.json": cfg({"useDefineForClassFields": False}, ["src/**/*"]),
                "src/a.ts": "export class A { x = 1; y?: number; }\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/a.js'); const a = new m.A(); console.log(JSON.stringify({ x: a.x, hasY: Object.hasOwn(a, 'y') }));",
                },
                {
                    "name": "init_y",
                    "edits": {"src/a.ts": "export class A { x = 1; y: number = 5; }\n"},
                    "node_check": "const m = await import('./dist/a.js'); const a = new m.A(); console.log(JSON.stringify({ x: a.x, hasY: Object.hasOwn(a, 'y'), y: a.y }));",
                },
            ],
        },
        {
            "id": "watch/tsconfig-flag-flip",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "tsconfig.json": cfg({"useDefineForClassFields": True}, ["src/**/*"]),
                "src/a.ts": "export class A { x = 1; y?: number; }\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/a.js'); const a = new m.A(); console.log(JSON.stringify({ hasY: Object.hasOwn(a, 'y') }));",
                },
                {
                    "name": "flip_false",
                    "edits": {"tsconfig.json": cfg({"useDefineForClassFields": False}, ["src/**/*"])},
                    "node_check": "const m = await import('./dist/a.js'); const a = new m.A(); console.log(JSON.stringify({ hasY: Object.hasOwn(a, 'y') }));",
                },
            ],
        },
        {
            "id": "watch/solution-build-class-fields",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./app/dist/main.js'); const s = new m.Sub('n', 't'); console.log(JSON.stringify({ doubled: s.doubled, log: s.log }));",
                },
                {
                    "name": "edit_base_amount",
                    "edits": {
                        "base/src/index.ts": (
                            "export class Base {\n"
                            "  log: string[] = [];\n"
                            "  amount: number = 25;\n"
                            "  uninit?: number;\n"
                            "  declare amb: string;\n"
                            "  constructor(public name: string) { this.log.push('base:' + name); }\n"
                            "}\n"
                        ),
                    },
                    "node_check": "const m = await import('./app/dist/main.js'); const s = new m.Sub('n', 't'); console.log(JSON.stringify({ doubled: s.doubled, log: s.log }));",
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
    if home.get("tsfiles") is not None:
        if home["tsfiles"] != classic["tsfiles"] and home["tsfiles"] != native["tsfiles"]:
            reasons.append(f"tsfiles mismatch: home={home['tsfiles']} classic={classic['tsfiles']} native={native['tsfiles']}")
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

    engines = [("classic", str(Path(args.classic).resolve())), ("native", str(Path(args.native).resolve()))]
    if not args.controls_only:
        engines.append(("home", str(Path(args.home).resolve())))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in matrix_cases():
        case_id = case["id"]
        by_step: dict[int, dict[str, dict]] = {}

        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g33-{eng_name}-") as td:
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
                        "tsfiles": extract_tsfiles(norm_out),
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
                    "classic_emitted": c_row["emitted"],
                    "native_emitted": n_row["emitted"],
                    "classic_js_info": c_row["js_info"],
                    "native_js_info": n_row["js_info"],
                    "classic_node_check": c_row["node_check"],
                    "native_node_check": n_row["node_check"],
                    "sdk_agrees_exactly": (
                        c_row["exit"] == n_row["exit"]
                        and c_row["emitted"] == n_row["emitted"]
                        and c_row["js_info"] == n_row["js_info"]
                        and c_row["dts_files"] == n_row["dts_files"]
                        and c_row["tsfiles"] == n_row["tsfiles"]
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
    print(f"class-fields matrix: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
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
        case_id = case["id"]
        by_phase: dict[str, dict[str, dict]] = {}

        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g33w-{eng_name}-") as td:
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
                        pname = phase["name"]
                        if phase.get("edits"):
                            time.sleep(0.35)
                            apply_edits(work_dir, phase["edits"])
                        cycle_out = wait_for_watch_cycle(proc, timeout=25.0)
                        norm_out = normalize_output(cycle_out, work_dir)
                        outputs = collect_outputs(work_dir)
                        node_res = run_node_check(work_dir, phase.get("node_check"))
                        row = {
                            "case": case_id,
                            "phase": pname,
                            "engine": eng_name,
                            "watched": "Watching for file changes." in norm_out,
                            "diagnostics": extract_diagnostics(norm_out),
                            **outputs,
                            "node_check": node_res,
                        }
                        observations.append(row)
                        by_phase.setdefault(pname, {})[eng_name] = row
                finally:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=5)

        for phase in case["phases"]:
            pname = phase["name"]
            c_row = by_phase[pname]["classic"]
            n_row = by_phase[pname]["native"]
            key = f"{case_id}#{pname}"
            if args.controls_only:
                controls.setdefault("watch", {})[key] = {
                    "classic_watched": c_row["watched"],
                    "native_watched": n_row["watched"],
                    "classic_emitted": c_row["emitted"],
                    "native_emitted": n_row["emitted"],
                    "classic_js_info": c_row["js_info"],
                    "native_js_info": n_row["js_info"],
                    "classic_node_check": c_row["node_check"],
                    "native_node_check": n_row["node_check"],
                    "sdk_agrees_exactly": (
                        c_row["watched"] == n_row["watched"]
                        and c_row["emitted"] == n_row["emitted"]
                        and c_row["js_info"] == n_row["js_info"]
                        and c_row["dts_files"] == n_row["dts_files"]
                        and c_row["node_check"] == n_row["node_check"]
                    ),
                }
            else:
                h_row = by_phase[pname]["home"]
                reasons: list[str] = []
                if not h_row["watched"]:
                    reasons.append("home did not reach 'Watching for file changes.'")
                if h_row["diagnostics"] != c_row["diagnostics"] and h_row["diagnostics"] != n_row["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h_row['diagnostics']} classic={c_row['diagnostics']} native={n_row['diagnostics']}")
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
    print(f"class-fields watch: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
    return report


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["matrix", "watch"], required=True)
    ap.add_argument("--home", default="zig-out/bin/home-tsc")
    ap.add_argument("--classic", default="/opt/homebrew/lib/node_modules/typescript/bin/tsc")
    ap.add_argument(
        "--native",
        default="/Users/glennmichaeltorregosa/.bun/install/cache/@typescript/typescript-darwin-arm64@7.0.2@@@1/lib/tsc",
    )
    ap.add_argument("--output", required=True)
    ap.add_argument("--controls-only", action="store_true")
    args = ap.parse_args()
    report = run_matrix(args) if args.mode == "matrix" else run_watch(args)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
