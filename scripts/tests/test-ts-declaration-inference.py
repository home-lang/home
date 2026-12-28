#!/usr/bin/env python3
"""Differential qualification for lazy declaration inference across CLI, build, --noCheck, and watch.

Uses installed TypeScript 5.7.3 (classic) and native TSgo 7.0.2 (native) only;
never downloads a compiler. Controls JSON is generated strictly via
--controls-only from classic vs native (zero Home-derived waivers).

Verifies exact exit codes, stdout/stderr, and byte-for-byte emitted `.d.ts`
declaration files across ordinary compilation, `--noCheck`, `--build`, and
live multi-phase `--watch`.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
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
import time

CONTROLS_FILE = Path(__file__).with_name("test-ts-declaration-inference-controls.json")
CLOCK_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?: [AP]M)? - ")


def digest(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def save(path: Path, data: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def write_files(root: Path, files: dict[str, str]) -> None:
    for rel, content in files.items():
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")


def publish(path: Path, content: str) -> None:
    data = content.encode("utf-8")
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_bytes(data)
    os.replace(tmp, path)


def collect_dts(root: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for p in sorted(root.rglob("*.d.ts")):
        out[str(p.relative_to(root))] = p.read_text(encoding="utf-8", errors="replace")
    return out


def watch_payload(raw: str, work: Path) -> str:
    text = raw.replace(str(work.resolve()), "<ROOT>").replace(str(work), "<ROOT>")
    lines = [CLOCK_RE.sub("", line) for line in text.splitlines()]
    return "\n".join(line for line in lines if line) + ("\n" if any(lines) else "")


def collapse_duplicate_watch_cycles(payload: str) -> str:
    marker = "Watching for file changes.\n"
    if payload.count(marker) <= 1:
        return payload
    parts: list[str] = []
    idx = 0
    while True:
        pos = payload.find(marker, idx)
        if pos < 0:
            if idx < len(payload):
                parts.append(payload[idx:])
            break
        end = pos + len(marker)
        parts.append(payload[idx:end])
        idx = end
    if len(parts) > 1:
        first_norm = parts[0].replace(
            "Starting compilation in watch mode...",
            "File change detected. Starting incremental compilation...",
        )
        if all(p == parts[0] or p == first_norm for p in parts[1:]):
            return parts[0]
    return payload


def wait_watch_cycle(proc: subprocess.Popen, fd: int, timeout: float = 20.0) -> tuple[str, bool]:
    buf = b""
    deadline = time.monotonic() + timeout
    settled: float | None = None
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            buf += data
            settled = None
        if proc.poll() is not None:
            return buf.decode("utf-8", errors="replace"), False
        if b"Watching for file changes." in buf:
            settled = settled or time.monotonic()
            if time.monotonic() - settled >= 0.45:
                return buf.decode("utf-8", errors="replace"), False
    return buf.decode("utf-8", errors="replace"), True


def base_cfg(extra: dict | None = None, files: list[str] | None = None) -> str:
    obj: dict = {
        "compilerOptions": {
            "strict": True,
            "target": "ESNext",
            "module": "ESNext",
            "declaration": True,
            "emitDeclarationOnly": True,
            "outDir": "dist",
            **(extra or {}),
        }
    }
    if files is not None:
        obj["files"] = files
    return json.dumps(obj, indent=2) + "\n"


def matrix_cases() -> list[dict]:
    primitives_src = (
        'export const num = 42;\n'
        'export const neg = -7;\n'
        'export const str = "hello";\n'
        'export const flag = true;\n'
        'export const no = false;\n'
        'export const big = 10n;\n'
        'export let mutableNum = 42;\n'
        'export let mutableStr = "hello";\n'
        'export let mutableBool = true;\n'
        'export var varNum = 1;\n'
        'export const computed = 1 + 2;\n'
        'export const strExpr = "a" + "b";\n'
        'export const nil = null;\n'
        'export const undef = undefined;\n'
    )
    objects_src = (
        'export const obj = { a: 1, b: "two", c: true };\n'
        'export const arr = [1, 2, 3];\n'
        'export const mixed = [1, "a"];\n'
        'function makeObj() { return { count: 1 }; }\n'
        'export const refVal = makeObj();\n'
    )
    as_const_src = (
        'export const lit = "fixed" as const;\n'
        'export const numLit = 7 as const;\n'
        'export const objConst = { a: 1, b: "x" } as const;\n'
        'export const tupConst = [1, "a"] as const;\n'
    )
    module_local_src = (
        'const internal = 123;\n'
        'function helper(x: number) { return x + internal; }\n'
        'export const result = helper(1);\n'
    )
    arrows_src = (
        'export const arrow = (x: number, y: number) => x + y;\n'
        'export const arrowVoid = (x: string) => { const y = x; };\n'
        'export function greet(name = "world", count = 1, loud = false) {\n'
        '  return loud ? name : count;\n'
        '}\n'
        'export function withRest(first = "a", ...rest: number[]) {\n'
        '  return first;\n'
        '}\n'
        'export function optParam(x?: number) {\n'
        '  return x;\n'
        '}\n'
    )
    widening_src = (
        'export const C = 42;\n'
        'export const S = "hi";\n'
        'export const B = true;\n'
        'export function retConstNum() { return C; }\n'
        'export function retConstStr() { return S; }\n'
        'export function retLitNum() { return 42; }\n'
        'export function retLitBool() { return true; }\n'
        'export const arrowConst = () => C;\n'
        'export const arrowDefault = (a: number, b = "x") => b;\n'
        'export const fnExpr = function (a = 1) { return a + 1; };\n'
    )
    counter_src = (
        'export class Counter {\n'
        '  value = 0;\n'
        '  readonly tag = "counter";\n'
        '  static kind = "v1";\n'
        '  readonly num: number = 1;\n'
        '  inc(step = 1) { return this.value + step; }\n'
        '  get current() { return this.value; }\n'
        '}\n'
    )
    box_src = (
        'export class Box {\n'
        '  public pub = 1;\n'
        '  protected prot = "a";\n'
        '  private priv = true;\n'
        '  private readonly privRo = "secret";\n'
        '  static readonly ST = 42;\n'
        '  readonly obj = { x: 1 };\n'
        '  private helper() { return 1; }\n'
        '  protected protoFn(n = 2) { return n; }\n'
        '  static make() { return new Box(); }\n'
        '  get val() { return this.pub; }\n'
        '  set val(v: number) { this.pub = v; }\n'
        '  constructor(public x = 1, private y = "hi", readonly z = true) {}\n'
        '}\n'
    )
    cross_files = {
        "tsconfig.json": base_cfg(),
        "dep.ts": (
            'export const SEED = 42;\n'
            'export let label = "dep";\n'
            'export function createItem() { return { id: 1 }; }\n'
        ),
        "app.ts": (
            'import { createItem, SEED, label } from "./dep";\n'
            'export const item = createItem();\n'
            'export const doubled = SEED + 1;\n'
            'export function getSeed() { return SEED; }\n'
            'export function getLabel() { return label; }\n'
        ),
    }
    solution_files = {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./lib"}, {"path": "./app"}]}, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({
            "compilerOptions": {"composite": True, "strict": True, "target": "ESNext", "module": "ESNext", "outDir": "dist"},
            "files": ["index.ts"],
        }, indent=2) + "\n",
        "lib/index.ts": (
            'export const VERSION = 1;\n'
            'export let mode = "fast";\n'
            'export function scale(n: number, factor = 2) { return n * factor; }\n'
        ),
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {"composite": True, "strict": True, "target": "ESNext", "module": "ESNext", "outDir": "dist"},
            "references": [{"path": "../lib"}],
            "files": ["index.ts"],
        }, indent=2) + "\n",
        "app/index.ts": (
            'import { VERSION, mode, scale } from "../lib/index";\n'
            'export const out = scale(VERSION);\n'
            'export const summary = mode;\n'
        ),
    }

    cases: list[dict] = []

    def add(group: str, name: str, steps: list[list[str]], files: dict[str, str]):
        cases.append({
            "group": group,
            "name": name,
            "id": f"{group}/{name}",
            "steps": steps,
            "files": files,
        })

    # 1. primitives-and-literals
    add("primitives-and-literals", "const-and-widening", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": primitives_src})
    add("primitives-and-literals", "const-and-widening-nocheck", [["-p", "tsconfig.json", "--noCheck", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": primitives_src})
    add("primitives-and-literals", "direct-cli-declaration", [["--declaration", "--emitDeclarationOnly", "--strict", "--target", "ESNext", "--module", "ESNext", "--outDir", "dist", "--pretty", "false", "index.ts"]], {"index.ts": primitives_src})
    add("primitives-and-literals", "script-global-unannotated", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": 'const gNum = 42;\nlet gStr = "hi";\nfunction gFn(x = 1) { return x + gNum; }\n'})

    # 2. objects-arrays-as-const
    add("objects-arrays-as-const", "objects-arrays-calls", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": objects_src})
    add("objects-arrays-as-const", "as-const-literals-objects-tuples", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": as_const_src})
    add("objects-arrays-as-const", "module-local-pruning", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": module_local_src})

    # 3. functions-and-defaults
    add("functions-and-defaults", "arrows-and-defaults", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": arrows_src})
    add("functions-and-defaults", "return-widening", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": widening_src})
    add("functions-and-defaults", "export-default-fn", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": 'export default function (x = 1) { return x + 1; }\n'})
    add("functions-and-defaults", "export-default-literal", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": 'export default 42;\n'})

    # 4. class-members
    add("class-members", "class-basic-and-getters", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": counter_src})
    add("class-members", "class-modifiers-and-privacy", [["-p", "tsconfig.json", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": box_src})
    add("class-members", "class-nocheck", [["-p", "tsconfig.json", "--noCheck", "--pretty", "false"]], {"tsconfig.json": base_cfg(), "index.ts": box_src})

    # 5. cross-file-and-build
    add("cross-file-and-build", "cross-file-project", [["-p", "tsconfig.json", "--pretty", "false"]], cross_files)
    add("cross-file-and-build", "cross-file-nocheck", [["-p", "tsconfig.json", "--noCheck", "--pretty", "false"]], cross_files)
    add("cross-file-and-build", "build-solution-inferred", [["-b", "tsconfig.json", "--pretty", "false"]], solution_files)
    add("cross-file-and-build", "build-solution-nocheck", [["-b", "tsconfig.json", "--noCheck", "--pretty", "false"]], solution_files)
    add("cross-file-and-build", "build-solution-emit-decl-only", [["-b", "tsconfig.json", "--emitDeclarationOnly", "--pretty", "false"]], solution_files)
    add("cross-file-and-build", "build-solution-incremental-up-to-date", [["-b", "tsconfig.json", "--pretty", "false"], ["-b", "tsconfig.json", "--pretty", "false"]], solution_files)

    return cases


def watch_cases() -> list[dict]:
    proj_files = {
        "tsconfig.json": base_cfg(),
        "index.ts": 'export const val = 1;\nexport let tag = "a";\nexport function inc(n = 1) { return n + val; }\n',
    }
    nocheck_files = {
        "tsconfig.json": base_cfg(),
        "dep.ts": 'export const SEED = 42;\nexport function createItem() { return { id: 1 }; }\n',
        "app.ts": 'import { createItem, SEED } from "./dep";\nexport const item = createItem();\nexport const next = SEED + 1;\n',
    }
    solution_files = {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./lib"}, {"path": "./app"}]}, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({
            "compilerOptions": {"composite": True, "strict": True, "target": "ESNext", "module": "ESNext", "outDir": "dist"},
            "files": ["index.ts"],
        }, indent=2) + "\n",
        "lib/index.ts": (
            'export const VERSION = 1;\n'
            'export let mode = "fast";\n'
            'export function scale(n: number, factor = 2) { return n * factor; }\n'
        ),
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {"composite": True, "strict": True, "target": "ESNext", "module": "ESNext", "outDir": "dist"},
            "references": [{"path": "../lib"}],
            "files": ["index.ts"],
        }, indent=2) + "\n",
        "app/index.ts": (
            'import { VERSION, mode, scale } from "../lib/index";\n'
            'export const out = scale(VERSION);\n'
            'export const summary = mode;\n'
        ),
    }
    return [
        {
            "id": "watch-project-inferred",
            "args": ["-p", "tsconfig.json", "-w", "--pretty", "false", "--preserveWatchOutput"],
            "files": proj_files,
            "phases": [
                ("initial", None),
                ("change-literal", ("index.ts", 'export const val = 2;\nexport let tag = "a";\nexport function inc(n = 1) { return n + val; }\n')),
                ("change-type", ("index.ts", 'export const val = 2;\nexport let tag = 99;\nexport function inc(n = 1) { return n + val; }\n')),
            ],
        },
        {
            "id": "watch-project-nocheck",
            "args": ["-p", "tsconfig.json", "-w", "--noCheck", "--pretty", "false", "--preserveWatchOutput"],
            "files": nocheck_files,
            "phases": [
                ("initial", None),
                ("edit-dep", ("dep.ts", 'export const SEED = 42;\nexport function createItem() { return { id: 1, name: "x" }; }\n')),
            ],
        },
        {
            "id": "watch-build-inferred",
            "args": ["-b", "tsconfig.json", "-w", "--pretty", "false", "--preserveWatchOutput"],
            "files": solution_files,
            "phases": [
                ("initial", None),
                ("same-dts-impl", ("lib/index.ts", 'export const VERSION = 1;\nexport let mode = "fast";\nexport function scale(n: number, factor = 2) { return n * factor + 0; }\n')),
                ("change-inferred-type", ("lib/index.ts", 'export const VERSION = 1;\nexport let mode = 123;\nexport function scale(n: number, factor = 2) { return n * factor; }\n')),
            ],
        },
    ]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", type=Path)
    parser.add_argument("--classic", type=Path, required=True)
    parser.add_argument("--native", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--controls-only", action="store_true")
    parser.add_argument("--watch", action="store_true")
    parser.add_argument("--case", action="append")
    args = parser.parse_args()

    if not args.controls_only and args.home is None:
        parser.error("--home is required unless --controls-only is set")

    out_root = args.output.resolve()
    out_root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(__file__, out_root / "runner.py")

    engines: dict[str, Path] = {
        "classic": args.classic.resolve(),
        "native": args.native.resolve(),
    }
    if not args.controls_only:
        engines["home"] = args.home.resolve()

    report: dict = {
        "passed": False,
        "mode": "watch" if args.watch else "matrix",
        "controls_only": args.controls_only,
        "compilers": {},
        "observations": [],
        "failures": [],
    }

    for name, exe in engines.items():
        v = _run_process_group([str(exe), "--version"], capture_output=True, text=True, timeout=15)
        assert v.returncode == 0 and not v.stderr, f"version check failed for {name}: {v}"
        if name == "classic":
            assert v.stdout.strip() == "Version 5.7.3", v.stdout
        elif name == "native":
            assert v.stdout.strip() == "Version 7.0.2", v.stdout
        report["compilers"][name] = {"path": str(exe), "sha256": digest(exe), "version": v.stdout}
    report["compilers"]["classic"]["implementation_sha256"] = digest(
        engines["classic"].parent.parent / "lib/_tsc.js"
    )

    controls_data: dict = {}
    if CONTROLS_FILE.exists():
        controls_data = json.loads(CONTROLS_FILE.read_text(encoding="utf-8"))

    section_key = "watch" if args.watch else "matrix"
    if args.controls_only:
        controls_data.setdefault("compilers", {})
        controls_data["compilers"]["classic"] = report["compilers"]["classic"]
        controls_data["compilers"]["native"] = report["compilers"]["native"]
        controls_data[section_key] = {}

    def check(ok: bool, msg: str) -> None:
        if not ok:
            report["failures"].append(msg)

    if not args.watch:
        selected = [c for c in matrix_cases() if not args.case or c["group"] in args.case or c["id"] in args.case]
        for case in selected:
            cid = case["id"]
            per_engine_steps: dict[str, list[dict]] = {eng: [] for eng in engines}
            for eng, exe in engines.items():
                work = out_root / "runs" / cid.replace("/", "__") / eng
                work.mkdir(parents=True, exist_ok=True)
                write_files(work, case["files"])
                for step_idx, step_args in enumerate(case["steps"]):
                    cmd = [str(exe)] + step_args
                    p = _run_process_group(cmd, cwd=work, capture_output=True, text=True, timeout=30)
                    dts = collect_dts(work)
                    norm_out = p.stdout.replace(str(work.resolve()), "<ROOT>").replace(str(work), "<ROOT>")
                    row = {
                        "case": cid,
                        "step": step_idx,
                        "group": case["group"],
                        "engine": eng,
                        "command": cmd,
                        "exit": p.returncode,
                        "stdout": p.stdout,
                        "stderr": p.stderr,
                        "normalized_stdout": norm_out,
                        "dts": dts,
                    }
                    save(work / f"step-{step_idx}.json", row)
                    report["observations"].append(row)
                    per_engine_steps[eng].append(row)
                    check(p.stderr == "", f"{cid}/{eng}/step{step_idx}: unexpected stderr: {p.stderr!r}")

            if args.controls_only:
                controls_data[section_key][cid] = {
                    "classic": [{"exit": r["exit"], "normalized_stdout": r["normalized_stdout"], "dts": r["dts"]} for r in per_engine_steps["classic"]],
                    "native": [{"exit": r["exit"], "normalized_stdout": r["normalized_stdout"], "dts": r["dts"]} for r in per_engine_steps["native"]],
                }
            else:
                pinned = controls_data.get(section_key, {}).get(cid)
                check(pinned is not None, f"{cid}: missing pinned SDK control")
                if pinned is not None:
                    for sdk in ("classic", "native"):
                        actual_steps = [{"exit": r["exit"], "normalized_stdout": r["normalized_stdout"], "dts": r["dts"]} for r in per_engine_steps[sdk]]
                        check(actual_steps == pinned[sdk], f"{cid}/{sdk}: drifted from pinned SDK control")
                    for idx, home_row in enumerate(per_engine_steps["home"]):
                        expected = pinned["native"][idx]
                        check(home_row["exit"] == expected["exit"], f"{cid}/home/step{idx}: exit {home_row['exit']} != {expected['exit']}")
                        check(home_row["normalized_stdout"] == expected["normalized_stdout"], f"{cid}/home/step{idx}: stdout mismatch\n  expected: {expected['normalized_stdout']!r}\n  actual  : {home_row['normalized_stdout']!r}")
                        check(home_row["dts"] == expected["dts"], f"{cid}/home/step{idx}: .d.ts mismatch vs native\n  expected: {expected['dts']!r}\n  actual  : {home_row['dts']!r}")
    else:
        selected = [c for c in watch_cases() if not args.case or c["id"] in args.case]
        for case in selected:
            cid = case["id"]
            per_engine_phases: dict[str, dict[str, dict]] = {eng: {} for eng in engines}
            for eng, exe in engines.items():
                work = out_root / "runs" / cid / eng
                work.mkdir(parents=True, exist_ok=True)
                write_files(work, case["files"])
                cmd = [str(exe)] + case["args"]
                proc = subprocess.Popen(
                    cmd,
                    cwd=work,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    bufsize=0,
                    start_new_session=True,
                )
                try:
                    fd = proc.stdout.fileno()
                    for phase_name, edit in case["phases"]:
                        if edit is not None:
                            rel, content = edit
                            publish(work / rel, content)
                        raw_out, timed_out = wait_watch_cycle(proc, fd)
                        payload = watch_payload(raw_out, work)
                        if eng != "home":
                            payload = collapse_duplicate_watch_cycles(payload)
                        dts = collect_dts(work)
                        row = {
                            "case": cid,
                            "phase": phase_name,
                            "engine": eng,
                            "command": cmd,
                            "timeout": timed_out,
                            "stdout": raw_out,
                            "normalized_stdout": payload,
                            "dts": dts,
                        }
                        save(work / f"phase-{phase_name}.json", row)
                        report["observations"].append(row)
                        per_engine_phases[eng][phase_name] = row
                        check(not timed_out, f"{cid}/{eng}/{phase_name}: timed out")
                finally:
                    proc.terminate()
                    try:
                        _, err_bytes = proc.communicate(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        _, err_bytes = proc.communicate(timeout=5)
                    err_text = err_bytes.decode("utf-8", errors="replace")
                    check(err_text == "", f"{cid}/{eng}: unexpected stderr: {err_text!r}")

            if args.controls_only:
                controls_data[section_key][cid] = {
                    phase_name: {
                        "classic": {
                            "normalized_stdout": per_engine_phases["classic"][phase_name]["normalized_stdout"],
                            "dts": per_engine_phases["classic"][phase_name]["dts"],
                        },
                        "native": {
                            "normalized_stdout": per_engine_phases["native"][phase_name]["normalized_stdout"],
                            "dts": per_engine_phases["native"][phase_name]["dts"],
                        },
                    }
                    for phase_name, _ in case["phases"]
                }
            else:
                pinned_case = controls_data.get(section_key, {}).get(cid)
                check(pinned_case is not None, f"{cid}: missing pinned SDK watch control")
                if pinned_case is not None:
                    for phase_name, _ in case["phases"]:
                        pinned = pinned_case[phase_name]
                        for sdk in ("classic", "native"):
                            actual = {
                                "normalized_stdout": per_engine_phases[sdk][phase_name]["normalized_stdout"],
                                "dts": per_engine_phases[sdk][phase_name]["dts"],
                            }
                            check(actual == pinned[sdk], f"{cid}/{sdk}/{phase_name}: drifted from pinned SDK control")
                        expected = pinned["native"]
                        home_row = per_engine_phases["home"][phase_name]
                        check(
                            home_row["normalized_stdout"] == expected["normalized_stdout"],
                            f"{cid}/home/{phase_name}: watch stdout mismatch\n  expected: {expected['normalized_stdout']!r}\n  actual  : {home_row['normalized_stdout']!r}",
                        )
                        check(
                            home_row["dts"] == expected["dts"],
                            f"{cid}/home/{phase_name}: watch .d.ts mismatch vs native\n  expected: {expected['dts']!r}\n  actual  : {home_row['dts']!r}",
                        )

    if args.controls_only:
        save(CONTROLS_FILE, controls_data)

    report["passed"] = len(report["failures"]) == 0
    save(out_root / "report.json", report)
    print(f"{section_key}: observations={len(report['observations'])} failures={len(report['failures'])} passed={report['passed']}")
    for fail in report["failures"]:
        print("FAIL:", fail)
    raise SystemExit(0 if report["passed"] else 1)


if __name__ == "__main__":
    main()
