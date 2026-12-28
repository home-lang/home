#!/usr/bin/env python3
"""Goal 20 differential matrix and watch runner for emitBOM, stripInternal, removeComments, and const enum .d.ts."""
from __future__ import annotations

import argparse
import base64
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
import time
from pathlib import Path

CONTROL = Path(__file__).with_name("test-ts-emit-modifiers-controls.json")
WATCH_TS_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\s*-\s*", re.MULTILINE)
BUILD_TS_RE = re.compile(r"^\[\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\]\s*", re.MULTILINE)
B64 = {c: i for i, c in enumerate("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")}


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


def decode_vlq_mappings(mappings: str) -> list[list[int]]:
    decoded: list[list[int]] = []
    src_idx = 0
    src_line = 0
    src_col = 0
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
                v = 0
                shift = 0
                while True:
                    d = B64[seg[i]]
                    i += 1
                    v |= (d & 31) << shift
                    shift += 5
                    if not (d & 32):
                        break
                vals.append(-(v >> 1) if (v & 1) else (v >> 1))
            gen_col += vals[0]
            if len(vals) >= 4:
                src_idx += vals[1]
                src_line += vals[2]
                src_col += vals[3]
                decoded.append([gen_line, gen_col, src_idx, src_line, src_col])
    return decoded


def collect_emitted(work_dir: Path) -> tuple[dict[str, str], dict[str, list[list[int]]]]:
    files: dict[str, str] = {}
    decoded_maps: dict[str, list[list[int]]] = {}
    for base in ("dist", "lib/dist", "app/dist"):
        d = work_dir / base
        if not d.exists():
            continue
        for p in sorted(d.rglob("*")):
            if not p.is_file():
                continue
            rel = p.relative_to(work_dir).as_posix()
            if rel.endswith(".tsbuildinfo"):
                continue
            raw_bytes = p.read_bytes()
            raw = raw_bytes.decode("utf-8", errors="replace")
            files[rel] = raw
            if rel.endswith(".map"):
                try:
                    obj = json.loads(raw)
                    decoded_maps[rel] = decode_vlq_mappings(obj.get("mappings", ""))
                except Exception:
                    pass
            elif rel.endswith(".js") and "sourceMappingURL=data:application/json;base64," in raw:
                idx = raw.rfind("sourceMappingURL=data:application/json;base64,")
                b64 = raw[idx + len("sourceMappingURL=data:application/json;base64,"):].strip()
                try:
                    obj = json.loads(base64.b64decode(b64).decode("utf-8"))
                    decoded_maps[rel + "#inline"] = decode_vlq_mappings(obj.get("mappings", ""))
                except Exception:
                    pass
    for bi in sorted(work_dir.rglob("*.tsbuildinfo")):
        rel = bi.relative_to(work_dir).as_posix()
        raw_bytes = bi.read_bytes()
        has_bom = raw_bytes.startswith(b"\xef\xbb\xbf")
        try:
            obj = json.loads(raw_bytes.decode("utf-8"))
            files[rel + "#meta"] = f"bom={has_bom},valid={isinstance(obj, dict) and 'program' in obj}"
        except Exception:
            files[rel + "#meta"] = f"bom={has_bom},valid=False"
    return files, decoded_maps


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
    obj: dict = {"compilerOptions": co}
    if files is not None:
        obj["files"] = files
    else:
        obj["include"] = ["src/**/*"]
    return json.dumps(obj, indent=2) + "\n"


STRIP_FULL_SRC = (
    "export const visible = 1;\n"
    "/** @internal */\n"
    "export const hiddenConst = 2;\n"
    "/**\n * Internal helper\n * @internal\n */\n"
    "export function hiddenFn(x: number): number {\n  return x + 1;\n}\n"
    "// @internal\n"
    "export function lineInternal(x: number): number {\n  return x + 2;\n}\n"
    "/* @internal */\n"
    "export type BlockInternal = string;\n"
    "/** @internal */\n"
    "export interface HiddenIface {\n  x: number;\n}\n"
    "export interface PublicIface {\n"
    "  ok: string;\n"
    "  /** @internal */\n"
    "  secret?: number;\n"
    "}\n"
    "export class Service {\n"
    "  public name: string = 'svc';\n"
    "  /** @internal */\n"
    "  private token: string = 'tok';\n"
    "  /** @internal */\n"
    "  _debug(): number {\n    return 0;\n  }\n"
    "  run(): number {\n    return 1;\n  }\n"
    "}\n"
)

ALL_INTERNAL_SRC = (
    "/** @internal */\n"
    "export const onlySecret = 1;\n"
    "/** @internal */\n"
    "export function onlyHidden(n: number): number {\n  return n;\n}\n"
)

COMMENT_JS_SRC = (
    "/** Leading JSDoc */\n"
    "export function greet(name: string): string {\n"
    "  return name;\n"
    "}\n"
)


def solution_files() -> dict[str, str]:
    comp_co = {
        "target": "ESNext",
        "module": "ESNext",
        "strict": True,
        "composite": True,
        "rootDir": "src",
        "outDir": "dist",
        "sourceMap": True,
        "declaration": True,
        "declarationMap": True,
        "emitBOM": True,
        "stripInternal": True,
        "removeComments": True,
        "newLine": "crlf",
    }
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": comp_co, "include": ["src/**/*"]}, indent=2) + "\n",
        "lib/src/index.ts": (
            "export const pubFactor = 2;\n"
            "/** @internal */\n"
            "export const secretOffset = 10;\n"
            "export function scale(n: number): number {\n"
            "  return n * pubFactor + secretOffset;\n"
            "}\n"
        ),
        "app/tsconfig.json": json.dumps({
            "compilerOptions": comp_co,
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/index.ts": (
            "import { scale } from '../../lib/src/index';\n"
            "export const result: number = scale(5);\n"
        ),
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(group: str, name: str, steps: list[dict], files: dict[str, str]) -> None:
        cases.append({
            "group": group,
            "name": name,
            "id": f"{group}/{name}",
            "steps": steps,
            "files": files,
        })

    simple_src = "export const a = 1;\nexport function f(n: number): number {\n  return n + a;\n}\n"

    # 1. emit-bom
    add("emit-bom", "emit-bom-basic", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"emitBOM": True}, files=["src/index.ts"]),
        "src/index.ts": simple_src,
    })

    add("emit-bom", "emit-bom-crlf-and-incremental", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"emitBOM": True, "newLine": "crlf", "incremental": True}, files=["src/index.ts"]),
        "src/index.ts": simple_src,
    })

    add("emit-bom", "emit-bom-inline-map-cli", [
        {"args": ["-p", "tsconfig.json", "--emitBOM", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"sourceMap": False, "inlineSourceMap": True, "inlineSources": True}, files=["src/index.ts"]),
        "src/index.ts": "export const a = 1;\n",
    })

    add("emit-bom", "emit-bom-toggle-incremental", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
        {"args": ["-p", "tsconfig.json", "--emitBOM", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"incremental": True, "emitBOM": False}, files=["src/index.ts"]),
        "src/index.ts": simple_src,
    })

    # 2. strip-internal
    add("strip-internal", "strip-internal-full", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"stripInternal": True, "removeComments": True}, files=["src/index.ts"]),
        "src/index.ts": STRIP_FULL_SRC,
    })

    add("strip-internal", "strip-internal-all-stripped", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"stripInternal": True, "removeComments": True}, files=["src/index.ts"]),
        "src/index.ts": ALL_INTERNAL_SRC,
    })

    add("strip-internal", "strip-internal-cli-override", [
        {"args": ["-p", "tsconfig.json", "--stripInternal", "--removeComments", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"stripInternal": False}, files=["src/index.ts"]),
        "src/index.ts": STRIP_FULL_SRC,
    })

    add("strip-internal", "strip-internal-unused-import-elision", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"stripInternal": True, "removeComments": True}),
        "src/types.ts": "export interface Secret { id: number; }\nexport interface Public { name: string; }\n",
        "src/index.ts": (
            "import type { Secret, Public } from './types';\n"
            "/** @internal */\n"
            "export function makeSecret(): Secret {\n  return { id: 1 };\n}\n"
            "export function makePublic(): Public {\n  return { name: 'ok' };\n}\n"
        ),
    })

    add("strip-internal", "strip-internal-nocheck", [
        {"args": ["-p", "tsconfig.json", "--noCheck", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"stripInternal": True, "removeComments": True}, files=["src/index.ts"]),
        "src/index.ts": STRIP_FULL_SRC,
    })

    add("strip-internal", "strip-internal-toggle-incremental", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
        {"args": ["-p", "tsconfig.json", "--stripInternal", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"incremental": True, "stripInternal": False, "removeComments": True}, files=["src/index.ts"]),
        "src/index.ts": STRIP_FULL_SRC,
    })

    add("strip-internal", "strip-internal-enum-and-namespace-dts", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"emitDeclarationOnly": True, "sourceMap": False, "stripInternal": True}, files=["src/index.ts"]),
        "src/index.ts": (
            "export enum PublicEnum {\n  One = 1,\n}\n"
            "/** @internal */\n"
            "export enum HiddenEnum {\n  A = 1,\n}\n"
            "/** @internal */\n"
            "export namespace HiddenNs {\n  export const v = 1;\n}\n"
        ),
    })

    # 3. remove-comments-and-const-enum
    add("remove-comments-and-const-enum", "remove-comments-true", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"removeComments": True}, files=["src/index.ts"]),
        "src/index.ts": COMMENT_JS_SRC,
    })

    add("remove-comments-and-const-enum", "remove-comments-cli", [
        {"args": ["-p", "tsconfig.json", "--removeComments", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"removeComments": False}, files=["src/index.ts"]),
        "src/index.ts": COMMENT_JS_SRC,
    })

    add("remove-comments-and-const-enum", "const-enum-dts-map", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"emitDeclarationOnly": True, "sourceMap": False}, files=["src/index.ts"]),
        "src/index.ts": "export const enum Mode {\n  Off = 0,\n  On = 1,\n}\nexport const initial: Mode = Mode.On;\n",
    })

    # 4. solution-build-emit-modifiers
    add("solution-build-emit-modifiers", "build-solution-bom-and-strip-internal", [
        {"args": ["-b", "tsconfig.json", "--pretty", "false"]},
        {"args": ["-b", "tsconfig.json", "--pretty", "false"]},
        {
            "edits": {
                "lib/src/index.ts": (
                    "export const pubFactor = 2;\n"
                    "/** @internal */\n"
                    "export const secretOffset = 20;\n"
                    "export function scale(n: number): number {\n"
                    "  return n * pubFactor + secretOffset;\n"
                    "}\n"
                ),
            },
            "args": ["-b", "tsconfig.json", "--pretty", "false"],
        },
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch-strip-internal-and-bom",
            "args": ["-p", "tsconfig.json", "--watch", "--pretty", "false", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": base_cfg({"emitBOM": True, "stripInternal": True, "removeComments": True}, files=["src/index.ts"]),
                "src/index.ts": (
                    "export const pub = 1;\n"
                    "export function helper(n: number): number {\n"
                    "  return n + pub;\n"
                    "}\n"
                ),
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "mark-internal", "edits": {
                    "src/index.ts": (
                        "export const pub = 1;\n"
                        "/** @internal */\n"
                        "export function helper(n: number): number {\n"
                        "  return n + pub;\n"
                        "}\n"
                    ),
                }},
                {"name": "expose-public", "edits": {
                    "src/index.ts": (
                        "export const pub = 2;\n"
                        "export function helper(n: number): number {\n"
                        "  return n + pub;\n"
                        "}\n"
                    ),
                }},
            ],
        },
        {
            "id": "watch-build-emit-modifiers",
            "args": ["-b", "tsconfig.json", "--watch", "--pretty", "false", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-internal-lib", "edits": {
                    "lib/src/index.ts": (
                        "export const pubFactor = 2;\n"
                        "/** @internal */\n"
                        "export const secretOffset = 30;\n"
                        "export function scale(n: number): number {\n"
                        "  return n * pubFactor + secretOffset;\n"
                        "}\n"
                    ),
                }},
                {"name": "add-public-lib", "edits": {
                    "lib/src/index.ts": (
                        "export const pubFactor = 3;\n"
                        "/** @internal */\n"
                        "export const secretOffset = 30;\n"
                        "export function scale(n: number): number {\n"
                        "  return n * pubFactor + secretOffset;\n"
                        "}\n"
                        "export const label = 'ok';\n"
                    ),
                    "app/src/index.ts": (
                        "import { scale, label } from '../../lib/src/index';\n"
                        "export const result: string = `${label}:${scale(5)}`;\n"
                    ),
                }},
            ],
        },
    ]


def drain_fd(fd: int, idle_sec: float = 0.2) -> bytes:
    buf = b""
    end = time.time() + idle_sec
    while time.time() < end:
        rem = max(0.01, end - time.time())
        r, _, _ = select.select([fd], [], [], min(0.05, rem))
        if not r:
            continue
        chunk = os.read(fd, 65536)
        if not chunk:
            break
        buf += chunk
        end = time.time() + 0.1
    return buf


def wait_for_watch_cycle(proc: subprocess.Popen, timeout_sec: float = 30.0) -> str:
    fd = proc.stdout.fileno()
    buf = b""
    deadline = time.time() + timeout_sec
    marker = b"Watching for file changes."
    while time.time() < deadline:
        rem = max(0.05, deadline - time.time())
        r, _, _ = select.select([fd], [], [], min(0.2, rem))
        if r:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buf += chunk
            if marker in buf:
                time.sleep(0.15)
                buf += drain_fd(fd, 0.15)
                break
    return buf.decode("utf-8", errors="replace")


def watch_error_count(norm_stdout: str) -> int | None:
    matches = re.findall(r"Found (\d+) errors?\.", norm_stdout)
    return int(matches[-1]) if matches else None


def compare_step(home_obs: dict, classic_obs: dict, native_obs: dict) -> bool:
    files_ok = home_obs["files"] in (classic_obs["files"], native_obs["files"])
    maps_ok = home_obs["decoded_maps"] in (classic_obs["decoded_maps"], native_obs["decoded_maps"])
    exit_ok = home_obs["exit"] in (classic_obs["exit"], native_obs["exit"])
    stdout_ok = home_obs["normalized_stdout"] in (classic_obs["normalized_stdout"], native_obs["normalized_stdout"])
    return files_ok and maps_ok and exit_ok and stdout_ok


def compare_watch_phase(home_obs: dict, classic_obs: dict, native_obs: dict) -> bool:
    h_err = watch_error_count(home_obs["normalized_stdout"])
    c_err = watch_error_count(classic_obs["normalized_stdout"])
    n_err = watch_error_count(native_obs["normalized_stdout"])
    err_ok = h_err is not None and h_err in (c_err, n_err)
    files_ok = home_obs["files"] in (classic_obs["files"], native_obs["files"])
    maps_ok = home_obs["decoded_maps"] in (classic_obs["decoded_maps"], native_obs["decoded_maps"])
    return err_ok and files_ok and maps_ok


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
    work_root = out_dir / "work"
    if work_root.exists():
        shutil.rmtree(work_root)
    work_root.mkdir(parents=True)

    for case in matrix_cases():
        eng_steps: dict[str, list[dict]] = {}
        for eng, exe in engines:
            wd = work_root / f"{case['group']}__{case['name']}__{eng}"
            write_fixture(wd, case["files"])
            step_rows: list[dict] = []
            for s_idx, step in enumerate(case["steps"]):
                if step.get("edits"):
                    apply_edits(wd, step["edits"])
                proc = _run_process_group(
                    [exe, *step["args"]],
                    cwd=wd,
                    capture_output=True,
                    text=True,
                    timeout=90,
                )
                files, decoded_maps = collect_emitted(wd)
                row = {
                    "group": case["group"],
                    "case": case["id"],
                    "step": s_idx,
                    "engine": eng,
                    "args": step["args"],
                    "exit": proc.returncode,
                    "normalized_stdout": normalize_output(proc.stdout, wd),
                    "normalized_stderr": normalize_output(proc.stderr, wd),
                    "files": files,
                    "decoded_maps": decoded_maps,
                }
                observations.append(row)
                step_rows.append(row)
            eng_steps[eng] = step_rows

        if args.controls_only:
            controls.setdefault("matrix", {})[case["id"]] = {
                "classic": eng_steps["classic"],
                "native": eng_steps["native"],
            }
        else:
            for s_idx in range(len(case["steps"])):
                c_row = eng_steps["classic"][s_idx]
                n_row = eng_steps["native"][s_idx]
                h_row = eng_steps["home"][s_idx]
                if not compare_step(h_row, c_row, n_row):
                    failures.append({
                        "case": case["id"],
                        "step": s_idx,
                        "engine": "home",
                        "reason": "home_mismatch",
                        "classic": c_row,
                        "native": n_row,
                        "home": h_row,
                    })

    if args.controls_only:
        controls["compilers"] = compilers
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "controls-only-matrix" if args.controls_only else "matrix",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"matrix: observations={len(observations)} failures={len(failures)} passed={report['passed']}")
    if failures:
        print(json.dumps(failures[:3], indent=2))
        raise SystemExit(1)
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
    work_root = out_dir / "work"
    if work_root.exists():
        shutil.rmtree(work_root)
    work_root.mkdir(parents=True)

    for case in watch_cases():
        eng_phases: dict[str, list[dict]] = {}
        for eng, exe in engines:
            wd = work_root / f"{case['id']}__{eng}"
            write_fixture(wd, case["files"])
            time.sleep(0.15)
            proc = subprocess.Popen(
                [exe, *case["args"]],
                cwd=wd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            rows: list[dict] = []
            try:
                for p_idx, phase in enumerate(case["phases"]):
                    if p_idx == 0:
                        raw_out = wait_for_watch_cycle(proc)
                    else:
                        time.sleep(0.45)
                        drain_fd(proc.stdout.fileno(), 0.15)
                        apply_edits(wd, phase["edits"])
                        raw_out = wait_for_watch_cycle(proc)
                    files, decoded_maps = collect_emitted(wd)
                    row = {
                        "case": case["id"],
                        "phase": phase["name"],
                        "engine": eng,
                        "args": case["args"],
                        "normalized_stdout": normalize_output(raw_out, wd),
                        "files": files,
                        "decoded_maps": decoded_maps,
                    }
                    observations.append(row)
                    rows.append(row)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except Exception:
                    proc.kill()
            eng_phases[eng] = rows

        if args.controls_only:
            controls.setdefault("watch", {})[case["id"]] = {
                "classic": eng_phases["classic"],
                "native": eng_phases["native"],
            }
        else:
            for p_idx, phase in enumerate(case["phases"]):
                c_row = eng_phases["classic"][p_idx]
                n_row = eng_phases["native"][p_idx]
                h_row = eng_phases["home"][p_idx]
                if not compare_watch_phase(h_row, c_row, n_row):
                    failures.append({
                        "case": case["id"],
                        "phase": phase["name"],
                        "engine": "home",
                        "reason": "home_mismatch",
                        "classic": c_row,
                        "native": n_row,
                        "home": h_row,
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
        print(json.dumps(failures[:3], indent=2))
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
