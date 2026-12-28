#!/usr/bin/env python3
"""Differential qualification for Goal 18 V3 source maps across non-modules and broader syntax.

Verifies exact V3 .js.map, inline source maps, and .d.ts.map VLQ mappings across
non-module scripts, control flow (if, for..of, for..in, while, do..while, switch,
try/throw, labeled loops), async/await, generators/yield, destructuring/spread/rest,
optional chaining/nullish coalescing, template literals, abstract classes, class
members/accessors/statics, constructor parameter properties, enums, --noCheck,
--build solutions, and --watch across TypeScript 5.7.3 (classic), TSgo 7.0.2
(native), and Home.

Control file scripts/tests/test-ts-syntax-maps-controls.json contains ONLY
classic (5.7.3) vs native (7.0.2) SDK differences generated via --controls-only,
never Home-derived waivers.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import selectors
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import time
from pathlib import Path

CONTROL = Path(__file__).with_name("test-ts-syntax-maps-controls.json")
WATCH_SENTINEL = re.compile(r"Found \d+ errors?\. Watching for file changes\.")
WATCH_CLOCK_PREFIX = re.compile(r"^(?:\[\d{1,2}:\d{2}:\d{2}(?: [AP]M)?\] |\d{1,2}:\d{2}:\d{2}(?: [AP]M)? - )", re.MULTILINE)
INLINE_MAP_PREFIX = "//# sourceMappingURL=data:application/json;base64,"
B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def decode_vlq_mappings(mappings: str) -> list[list[int]]:
    state = [0, 0, 0, 0, 0]
    out: list[list[int]] = []
    for gen_line, line in enumerate(mappings.split(";")):
        if not line:
            continue
        gen_col = 0
        for seg in line.split(","):
            if not seg:
                continue
            vals: list[int] = []
            i = 0
            while i < len(seg):
                shift = 0
                value = 0
                while True:
                    digit = B64.index(seg[i])
                    i += 1
                    cont = digit & 32
                    value += (digit & 31) << shift
                    shift += 5
                    if not cont:
                        break
                neg = value & 1
                value >>= 1
                vals.append(-value if neg else value)
            gen_col += vals[0]
            if len(vals) == 1:
                out.append([gen_line, gen_col])
            else:
                for k in range(1, len(vals)):
                    state[k] += vals[k]
                entry = [gen_line, gen_col, state[1], state[2], state[3]]
                if len(vals) > 4:
                    entry.append(state[4])
                out.append(entry)
    return out


def compiler_meta(home: str | None, classic: str, native: str) -> dict:
    def info(path_str: str, is_classic: bool = False) -> dict:
        p = Path(path_str)
        ver = _run_process_group([path_str, "--version"], capture_output=True, text=True).stdout
        entry = {"path": path_str, "sha256": sha256_file(p), "version": ver}
        if is_classic:
            impl = p.parent.parent / "lib" / "_tsc.js"
            if impl.exists():
                entry["implementation_sha256"] = sha256_file(impl)
        return entry

    meta = {"classic": info(classic, is_classic=True), "native": info(native)}
    if home:
        meta["home"] = info(home)
    return meta


def clean_env() -> dict[str, str]:
    return {
        k: v
        for k, v in os.environ.items()
        if k not in ("NO_COLOR", "FORCE_COLOR", "CLICOLOR", "CLICOLOR_FORCE")
    }


def normalize_output(text: str, root: Path) -> str:
    resolved = str(root.resolve())
    raw = str(root)
    out = text.replace("\r\n", "\n")
    if resolved:
        out = out.replace(resolved, "<ROOT>")
    if raw and raw != resolved:
        out = out.replace(raw, "<ROOT>")
    out = WATCH_CLOCK_PREFIX.sub("", out)
    return out


def write_fixture(root: Path, files: dict[str, str]) -> None:
    if root.exists():
        shutil.rmtree(root)
    root.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")


def snapshot_outputs(root: Path, initial_files: set[str]) -> dict:
    files: dict[str, str] = {}
    decoded_maps: dict[str, list[list[int]]] = {}
    for p in sorted(root.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(root).as_posix()
        if rel in initial_files:
            continue
        if rel.endswith(".tsbuildinfo"):
            files[rel] = "<TSBUILDINFO>"
            continue
        text = p.read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n")
        files[rel] = text
        if rel.endswith(".map"):
            obj = json.loads(text)
            decoded_maps[rel] = decode_vlq_mappings(obj["mappings"])
        elif rel.endswith(".js") and INLINE_MAP_PREFIX in text:
            b64 = text.split(INLINE_MAP_PREFIX, 1)[1].strip()
            obj = json.loads(base64.b64decode(b64).decode("utf-8"))
            decoded_maps[rel + "#inline"] = decode_vlq_mappings(obj["mappings"])
    return {"files": files, "decoded_maps": decoded_maps}


def base_cfg(extra: dict | None = None, files: list[str] | None = None) -> str:
    co = {
        "target": "ESNext",
        "module": "ESNext",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
        "sourceMap": True,
        "declaration": True,
        "declarationMap": True,
    }
    if extra:
        co.update(extra)
    return json.dumps({"compilerOptions": co, "files": files or ["src/index.ts"]}, indent=2) + "\n"


SCRIPT_SRC = (
    "const base = 10;\n"
    "let total = base + 5;\n"
    "function add(a: number, b: number): number {\n"
    "  const sum = a + b;\n"
    "  return sum;\n"
    "}\n"
    "class Box {\n"
    "  value: number = 1;\n"
    "  get(): number {\n"
    "    return this.value;\n"
    "  }\n"
    "}\n"
    "total = add(total, new Box().get());\n"
)

LOOPS_SRC = (
    "export function run(n: number, items: number[], obj: Record<string, number>): number {\n"
    "  let acc = 0;\n"
    "  if (n > 10) {\n"
    "    acc += n;\n"
    "  }\n"
    "  for (const v of items) {\n"
    "    acc += v;\n"
    "  }\n"
    "  for (const k in obj) {\n"
    "    acc += obj[k];\n"
    "  }\n"
    "  while (acc > 100) {\n"
    "    acc -= 10;\n"
    "  }\n"
    "  do {\n"
    "    acc += 1;\n"
    "  } while (acc < 0);\n"
    "  switch (n) {\n"
    "    case 1:\n"
    "      acc += 2;\n"
    "      break;\n"
    "    default:\n"
    "      acc += 3;\n"
    "  }\n"
    "  return acc;\n"
    "}\n"
)

TRY_THROW_SRC = (
    "export function checkPositive(n: number): number {\n"
    "  if (n < 0) {\n"
    "    throw new Error('neg');\n"
    "  }\n"
    "  return n + 1;\n"
    "}\n"
)

LABELED_SRC = (
    "export function findFirst(rows: number[][]): number {\n"
    "  let found = -1;\n"
    "  outer: for (const row of rows) {\n"
    "    for (const v of row) {\n"
    "      if (v < 0) {\n"
    "        continue;\n"
    "      }\n"
    "      found = v;\n"
    "      break outer;\n"
    "    }\n"
    "  }\n"
    "  return found;\n"
    "}\n"
)

ASYNC_GEN_SRC = (
    "export async function fetchSum(p: Promise<number>): Promise<number> {\n"
    "  const v = await p;\n"
    "  return v + 1;\n"
    "}\n"
    "export function* pair(a: number): Generator<number> {\n"
    "  yield a;\n"
    "  yield a + 1;\n"
    "}\n"
    "export function extract(obj: { a: number; b?: { c?: number } }, arr: number[]): string {\n"
    "  const { a } = obj;\n"
    "  const [first, ...rest] = arr;\n"
    "  const fallback = obj?.b?.c ?? 0;\n"
    "  const merged = [first, ...rest, a, fallback];\n"
    "  return `len=${merged.length}`;\n"
    "}\n"
)

ARROW_COND_SRC = (
    "export const pick = (flag: boolean, left: number, right: number): number => flag ? left : right;\n"
    "export const wrap = (obj: { a: number; b?: { c?: number } }): Promise<number> => Promise.resolve(obj.b?.c ?? obj.a);\n"
)

CLASS_MEMBERS_SRC = (
    "export abstract class Base {\n"
    "  abstract compute(): number;\n"
    "}\n"
    "export class Counter extends Base {\n"
    "  private count: number;\n"
    "  constructor(initial: number = 0) {\n"
    "    super();\n"
    "    this.count = initial;\n"
    "  }\n"
    "  get current(): number {\n"
    "    return this.count;\n"
    "  }\n"
    "  set current(next: number) {\n"
    "    this.count = next;\n"
    "  }\n"
    "  compute(): number {\n"
    "    return this.count + 1;\n"
    "  }\n"
    "  static create(initial: number): Counter {\n"
    "    return new Counter(initial);\n"
    "  }\n"
    "}\n"
)

CLASS_PARAM_PROPS_SRC = (
    "export abstract class Base {\n"
    "  abstract compute(): number;\n"
    "}\n"
    "export class Counter extends Base {\n"
    "  private count: number;\n"
    "  constructor(public label: string, initial: number = 0) {\n"
    "    super();\n"
    "    this.count = initial;\n"
    "  }\n"
    "  compute(): number {\n"
    "    return this.count + 1;\n"
    "  }\n"
    "  static create(label: string): Counter {\n"
    "    return new Counter(label, 1);\n"
    "  }\n"
    "}\n"
)

ENUM_SRC = (
    "export enum Direction {\n"
    "  Up = 1,\n"
    "  Down = 'DOWN',\n"
    "}\n"
)


def solution_files() -> dict[str, str]:
    return {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./lib"}, {"path": "./app"}]}, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({
            "compilerOptions": {
                "composite": True,
                "strict": True,
                "target": "ESNext",
                "module": "ESNext",
                "rootDir": "src",
                "outDir": "dist",
                "sourceMap": True,
                "declarationMap": True,
            },
            "files": ["src/index.ts"],
        }, indent=2) + "\n",
        "lib/src/index.ts": (
            "export async function load(p: Promise<number>): Promise<number> {\n"
            "  const n = await p;\n"
            "  return n + 1;\n"
            "}\n"
            "export function sum(items: number[]): number {\n"
            "  let total = 0;\n"
            "  for (const item of items) {\n"
            "    total += item;\n"
            "  }\n"
            "  return total;\n"
            "}\n"
        ),
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "composite": True,
                "strict": True,
                "target": "ESNext",
                "module": "ESNext",
                "rootDir": "src",
                "outDir": "dist",
                "sourceMap": True,
                "declarationMap": True,
            },
            "references": [{"path": "../lib"}],
            "files": ["src/index.ts"],
        }, indent=2) + "\n",
        "app/src/index.ts": (
            "import { load, sum } from '../../lib/src/index';\n"
            "export async function run(p: Promise<number>, items: number[]): Promise<number> {\n"
            "  const head = await load(p);\n"
            "  return sum([head, ...items]);\n"
            "}\n"
        ),
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(group: str, name: str, steps: list[list[str]], files: dict[str, str]):
        cases.append({
            "group": group,
            "name": name,
            "id": f"{group}/{name}",
            "steps": steps,
            "files": files,
        })

    # 1. non-module-scripts
    add("non-module-scripts", "script-global-basic", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg(),
        "src/index.ts": SCRIPT_SRC,
    })
    add("non-module-scripts", "script-global-inline-sources", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg({
            "inlineSources": True,
            "sourceRoot": "https://example.test/src",
            "mapRoot": "https://example.test/maps",
        }),
        "src/index.ts": SCRIPT_SRC,
    })
    add("non-module-scripts", "script-global-inline-source-map", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg({
            "sourceMap": False,
            "inlineSourceMap": True,
            "inlineSources": True,
        }),
        "src/index.ts": SCRIPT_SRC,
    })
    add("non-module-scripts", "script-global-direct-cli", [[
        "--target", "ESNext", "--module", "ESNext", "--strict",
        "--sourceMap", "--declaration", "--declarationMap",
        "--rootDir", "src", "--outDir", "dist", "--pretty", "false", "src/index.ts",
    ]], {
        "src/index.ts": SCRIPT_SRC,
    })

    # 2. control-flow-and-loops
    add("control-flow-and-loops", "loops-for-of-for-in-while-do-switch", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg(),
        "src/index.ts": LOOPS_SRC,
    })
    add("control-flow-and-loops", "if-throw-and-return", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg(),
        "src/index.ts": TRY_THROW_SRC,
    })
    add("control-flow-and-loops", "labeled-break-continue", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg(),
        "src/index.ts": LABELED_SRC,
    })
    add("control-flow-and-loops", "control-flow-inline-map", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg({"sourceMap": False, "inlineSourceMap": True, "inlineSources": True}),
        "src/index.ts": LOOPS_SRC,
    })

    # 3. async-generators-destructuring
    add("async-generators-destructuring", "async-gen-destructuring-spread", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg(),
        "src/index.ts": ASYNC_GEN_SRC,
    })
    add("async-generators-destructuring", "arrow-conditional-and-generics", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg(),
        "src/index.ts": ARROW_COND_SRC,
    })
    add("async-generators-destructuring", "async-gen-nocheck", [["-p", "tsconfig.json", "--noCheck", "--pretty", "false"]], {
        "tsconfig.json": base_cfg(),
        "src/index.ts": ASYNC_GEN_SRC,
    })

    # 4. classes-and-enums
    add("classes-and-enums", "abstract-class-and-members", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg(),
        "src/index.ts": CLASS_MEMBERS_SRC,
    })
    add("classes-and-enums", "class-param-props-dts-map", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg({"sourceMap": False, "emitDeclarationOnly": True}),
        "src/index.ts": CLASS_PARAM_PROPS_SRC,
    })
    add("classes-and-enums", "enum-literal-initializers-dts-map", [["-p", "tsconfig.json", "--pretty", "false"]], {
        "tsconfig.json": base_cfg({"sourceMap": False, "emitDeclarationOnly": True}),
        "src/index.ts": ENUM_SRC,
    })

    # 5. solution-build-syntax-maps
    add("solution-build-syntax-maps", "build-solution-scripts-and-async", [["-b", "tsconfig.json", "--pretty", "false"]], solution_files())
    add("solution-build-syntax-maps", "build-solution-incremental-up-to-date", [
        ["-b", "tsconfig.json", "--pretty", "false"],
        ["-b", "tsconfig.json", "--pretty", "false"],
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch-script-global-maps",
            "args": ["-p", "tsconfig.json", "--watch", "--pretty", "false", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": base_cfg(),
                "src/index.ts": SCRIPT_SRC,
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-script", "edits": {
                    "src/index.ts": SCRIPT_SRC + "const extra = add(base, 2);\n",
                }},
            ],
        },
        {
            "id": "watch-async-and-control-flow-maps",
            "args": ["-p", "tsconfig.json", "--watch", "--pretty", "false", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": base_cfg(),
                "src/index.ts": ASYNC_GEN_SRC,
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-generator", "edits": {
                    "src/index.ts": ASYNC_GEN_SRC.replace("yield a + 1;\n", "yield a + 1;\n  yield a + 2;\n"),
                }},
                {"name": "add-switch", "edits": {
                    "src/index.ts": ASYNC_GEN_SRC + "\nexport function tag(n: number): number {\n  switch (n) {\n    case 1:\n      return 10;\n    default:\n      return 0;\n  }\n}\n",
                }},
            ],
        },
        {
            "id": "watch-build-syntax-maps",
            "args": ["-b", "tsconfig.json", "--watch", "--pretty", "false", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-lib", "edits": {
                    "lib/src/index.ts": (
                        "export async function load(p: Promise<number>): Promise<number> {\n"
                        "  const n = await p;\n"
                        "  return n + 2;\n"
                        "}\n"
                        "export function sum(items: number[]): number {\n"
                        "  let total = 0;\n"
                        "  for (const item of items) {\n"
                        "    total += item;\n"
                        "  }\n"
                        "  return total;\n"
                        "}\n"
                    ),
                }},
            ],
        },
    ]


def read_until_watch_sentinel(proc: subprocess.Popen, timeout: float = 35.0) -> str:
    assert proc.stdout is not None
    sel = selectors.DefaultSelector()
    sel.register(proc.stdout, selectors.EVENT_READ)
    buf = ""
    deadline = time.monotonic() + timeout
    try:
        while time.monotonic() < deadline:
            remaining = max(0.05, deadline - time.monotonic())
            events = sel.select(timeout=min(0.25, remaining))
            if not events:
                if proc.poll() is not None:
                    buf += os.read(proc.stdout.fileno(), 65536).decode("utf-8", errors="replace")
                    break
                continue
            chunk = os.read(proc.stdout.fileno(), 65536).decode("utf-8", errors="replace")
            if not chunk:
                break
            buf += chunk
            if WATCH_SENTINEL.search(buf):
                if not buf.endswith("\n"):
                    if sel.select(timeout=0.05):
                        buf += os.read(proc.stdout.fileno(), 65536).decode("utf-8", errors="replace")
                break
    finally:
        sel.close()
    return buf


def collapse_duplicate_watch_cycles(norm: str) -> str:
    marker = "File change detected. Starting incremental compilation...\n"
    noop = marker + "\nFound 0 errors. Watching for file changes.\n\n"
    if norm.startswith("Starting compilation in watch mode...") and norm.endswith(noop):
        norm = norm[: -len(noop)]
    if norm.count(marker) <= 1:
        return norm
    parts = norm.split(marker)
    head = parts[0]
    cycles = [marker + p for p in parts[1:]]
    deduped: list[str] = []
    for c in cycles:
        if not deduped or deduped[-1] != c:
            deduped.append(c)
    return head + "".join(deduped)


def run_matrix(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(Path(__file__), out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))

    controls = json.loads(CONTROL.read_text(encoding="utf-8")) if CONTROL.exists() else {}
    matrix_controls = controls.setdefault("matrix", {})
    compilers = compiler_meta(None if args.controls_only else args.home, args.classic, args.native)

    observations: list[dict] = []
    failures: list[dict] = []

    for case in matrix_cases():
        cid = case["id"]
        initial_files = set(case["files"].keys())
        per_engine: dict[str, list[dict]] = {}
        for eng, bin_path in engines:
            work = out_dir / "work" / cid.replace("/", "__") / eng
            write_fixture(work, case["files"])
            step_rows: list[dict] = []
            for step_idx, step_args in enumerate(case["steps"]):
                proc = _run_process_group(
                    [bin_path, *step_args],
                    cwd=work,
                    env=clean_env(),
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                norm_out = normalize_output(proc.stdout, work)
                norm_err = normalize_output(proc.stderr, work)
                snap = snapshot_outputs(work, initial_files)
                row = {
                    "case": cid,
                    "group": case["group"],
                    "step": step_idx,
                    "engine": eng,
                    "args": step_args,
                    "exit": proc.returncode,
                    "raw_stdout": proc.stdout,
                    "raw_stderr": proc.stderr,
                    "normalized_stdout": norm_out,
                    "normalized_stderr": norm_err,
                    "files": snap["files"],
                    "decoded_maps": snap["decoded_maps"],
                }
                observations.append(row)
                step_rows.append({
                    "exit": proc.returncode,
                    "normalized_stdout": norm_out,
                    "normalized_stderr": norm_err,
                    "files": snap["files"],
                    "decoded_maps": snap["decoded_maps"],
                })
            per_engine[eng] = step_rows

        if args.controls_only:
            matrix_controls[cid] = {"classic": per_engine["classic"], "native": per_engine["native"]}
        else:
            expected = matrix_controls.get(cid)
            if not expected:
                failures.append({"case": cid, "reason": "missing_control"})
                continue
            for sdk in ("classic", "native"):
                if per_engine[sdk] != expected[sdk]:
                    failures.append({
                        "case": cid,
                        "engine": sdk,
                        "reason": "sdk_control_drift",
                        "expected": expected[sdk],
                        "actual": per_engine[sdk],
                    })
            if per_engine["home"] != per_engine["native"] and per_engine["home"] != per_engine["classic"]:
                failures.append({
                    "case": cid,
                    "engine": "home",
                    "reason": "home_mismatch",
                    "classic": per_engine["classic"],
                    "native": per_engine["native"],
                    "home": per_engine["home"],
                })

    if args.controls_only:
        controls["compilers"] = compilers
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "controls-only" if args.controls_only else "matrix",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"matrix: observations={len(observations)} failures={len(failures)} passed={report['passed']}")
    if failures:
        print(json.dumps(failures[:5], indent=2))
        raise SystemExit(1)
    return report


def run_watch(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(Path(__file__), out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))

    controls = json.loads(CONTROL.read_text(encoding="utf-8")) if CONTROL.exists() else {}
    watch_controls = controls.setdefault("watch", {})
    compilers = compiler_meta(None if args.controls_only else args.home, args.classic, args.native)

    observations: list[dict] = []
    failures: list[dict] = []

    for case in watch_cases():
        cid = case["id"]
        initial_files = set(case["files"].keys())
        per_phase: dict[str, dict[str, dict]] = {p["name"]: {} for p in case["phases"]}

        for eng, bin_path in engines:
            work = out_dir / "work" / cid / eng
            write_fixture(work, case["files"])
            time.sleep(0.15)
            proc = subprocess.Popen(
                [bin_path, *case["args"]],
                cwd=work,
                env=clean_env(),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            try:
                for phase in case["phases"]:
                    pname = phase["name"]
                    if phase["edits"]:
                        time.sleep(0.45)
                        drain_sel = selectors.DefaultSelector()
                        drain_sel.register(proc.stdout, selectors.EVENT_READ)
                        try:
                            while drain_sel.select(timeout=0.08):
                                stale = os.read(proc.stdout.fileno(), 65536)
                                if not stale:
                                    break
                        finally:
                            drain_sel.close()
                        for rel, content in phase["edits"].items():
                            p = work / rel
                            p.parent.mkdir(parents=True, exist_ok=True)
                            p.write_text(content, encoding="utf-8")
                    raw_out = read_until_watch_sentinel(proc, timeout=35.0)
                    norm_out = collapse_duplicate_watch_cycles(normalize_output(raw_out, work))
                    snap = snapshot_outputs(work, initial_files)
                    row = {
                        "case": cid,
                        "phase": pname,
                        "engine": eng,
                        "args": case["args"],
                        "raw_stdout": raw_out,
                        "normalized_stdout": norm_out,
                        "files": snap["files"],
                        "decoded_maps": snap["decoded_maps"],
                    }
                    observations.append(row)
                    per_phase[pname][eng] = {
                        "files": snap["files"],
                        "decoded_maps": snap["decoded_maps"],
                    }
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)

        if args.controls_only:
            watch_controls[cid] = {
                pname: {"classic": per_phase[pname]["classic"], "native": per_phase[pname]["native"]}
                for pname in per_phase
            }
        else:
            expected_case = watch_controls.get(cid)
            if not expected_case:
                failures.append({"case": cid, "reason": "missing_control"})
                continue
            for pname, engines_data in per_phase.items():
                expected = expected_case.get(pname)
                if not expected:
                    failures.append({"case": cid, "phase": pname, "reason": "missing_phase_control"})
                    continue
                for sdk in ("classic", "native"):
                    if engines_data[sdk] != expected[sdk]:
                        failures.append({
                            "case": cid,
                            "phase": pname,
                            "engine": sdk,
                            "reason": "sdk_control_drift",
                            "expected": expected[sdk],
                            "actual": engines_data[sdk],
                        })
                if engines_data["home"] != engines_data["native"] and engines_data["home"] != engines_data["classic"]:
                    failures.append({
                        "case": cid,
                        "phase": pname,
                        "engine": "home",
                        "reason": "home_mismatch",
                        "classic": engines_data["classic"],
                        "native": engines_data["native"],
                        "home": engines_data["home"],
                    })

    if args.controls_only:
        controls["compilers"] = compilers
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "controls-only-watch" if args.controls_only else "watch",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"watch: observations={len(observations)} failures={len(failures)} passed={report['passed']}")
    if failures:
        print(json.dumps(failures[:5], indent=2))
        raise SystemExit(1)
    return report


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--home")
    parser.add_argument("--classic", required=True)
    parser.add_argument("--native", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--watch", action="store_true")
    parser.add_argument("--controls-only", action="store_true")
    args = parser.parse_args()
    if not args.controls_only and not args.home:
        parser.error("--home is required unless --controls-only is set")
    if args.home:
        args.home = os.path.abspath(args.home)
    args.classic = os.path.abspath(args.classic)
    args.native = os.path.abspath(args.native)
    if args.watch:
        run_watch(args)
    else:
        run_matrix(args)


if __name__ == "__main__":
    main()
