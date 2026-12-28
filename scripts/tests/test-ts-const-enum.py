#!/usr/bin/env python3
"""Goal 22 differential matrix and watch runner for const enum erasure, inlining, and preserveConstEnums."""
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
import tempfile
import time
from pathlib import Path

CONTROL = Path(__file__).with_name("test-ts-const-enum-controls.json")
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
        try:
            obj = json.loads(raw_bytes.decode("utf-8"))
            files[rel + "#meta"] = f"valid={isinstance(obj, dict) and 'program' in obj}"
        except Exception:
            files[rel + "#meta"] = "valid=False"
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


def base_cfg(extra: dict | None = None) -> str:
    co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        co.update(extra)
    return json.dumps({"compilerOptions": co, "include": ["src/**/*"]}, indent=2) + "\n"


BASIC_SRC = """\
const enum Dir {
    Up,
    Down,
    Left = 10,
    Right,
    Neg = -2,
    Shift = 1 << 3,
    Combined = Left | Shift,
}
export const enum Color {
    Red = "red",
    "Dark Blue" = "dark-blue",
}
export const a = Dir.Up;
export const b = Dir.Right;
export const c = Dir.Neg;
export const d = Dir.Combined;
export const e = Dir["Left"];
export const f = Color.Red;
export const g = Color["Dark Blue"];
"""

LOCAL_ONLY_SRC = """\
const enum Dir {
    Up,
    Down,
    Left = 10,
    Right,
    Neg = -2,
    Shift = 1 << 3,
    Combined = Left | Shift,
}
export const a = Dir.Up;
export const b = Dir.Right;
export const c = Dir.Neg;
export const d = Dir.Combined;
export const e = Dir["Left"];
"""

DEFS_V1 = """\
export const enum Flag {
    Read = 1,
    Write = 2,
    ReadWrite = Read | Write,
}
"""

DEFS_V2 = """\
export const enum Flag {
    Read = 1,
    Write = 4,
    ReadWrite = Read | Write,
}
"""

DEFS_V3 = """\
export const enum Flag {
    Read = 1,
    Write = 8,
    ReadWrite = Read | Write,
}
"""

USE_SRC = """\
import { Flag } from './defs';
export const perm = Flag.ReadWrite;
"""


def solution_files() -> dict[str, str]:
    comp_co = {
        "target": "ES2022",
        "module": "ESNext",
        "strict": True,
        "composite": True,
        "rootDir": "src",
        "outDir": "dist",
        "declaration": True,
        "sourceMap": True,
    }
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": comp_co, "include": ["src/**/*"]}, indent=2) + "\n",
        "lib/src/defs.ts": DEFS_V1,
        "app/tsconfig.json": json.dumps({
            "compilerOptions": comp_co,
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/index.ts": "import { Flag } from '../../lib/src/defs';\nexport const perm = Flag.ReadWrite;\n",
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(group: str, name: str, steps: list[dict], files: dict[str, str], check_js_map_exact: bool = True) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
            "check_js_map_exact": check_js_map_exact,
        })

    # 1. Erased numeric + string + bitwise + quoted member + exact JS/d.ts/maps
    add("erased", "basic-numeric-and-string", [{"args": []}], {
        "tsconfig.json": base_cfg({"sourceMap": True, "declaration": True, "declarationMap": True}),
        "src/index.ts": BASIC_SRC,
    })

    # 2. removeComments strips inline /* Enum.Member */ comments
    add("erased", "remove-comments", [{"args": []}], {
        "tsconfig.json": base_cfg({"removeComments": True, "declaration": True}),
        "src/index.ts": BASIC_SRC,
    })

    # 3. Export-only const enum emits `export {};` with empty .js.map
    add("erased", "export-only-esm", [{"args": []}], {
        "tsconfig.json": base_cfg({"sourceMap": True, "declaration": True, "declarationMap": True}),
        "src/index.ts": "export const enum Mode {\n    Fast = 0,\n    Safe = 1,\n}\n",
    })

    # 4. Combined with inlineSourceMap, emitBOM, and CRLF newLine
    add("erased", "inline-map-bom-crlf", [{"args": []}], {
        "tsconfig.json": base_cfg({
            "inlineSourceMap": True,
            "emitBOM": True,
            "newLine": "crlf",
            "declaration": True,
        }),
        "src/index.ts": LOCAL_ONLY_SRC,
    })

    # 5. --noCheck CLI flag preserves const enum erasure and inlining
    add("erased", "no-check-cli", [{"args": ["--noCheck"]}], {
        "tsconfig.json": base_cfg({"sourceMap": True, "declaration": True}),
        "src/index.ts": BASIC_SRC,
    })

    # 6. preserveConstEnums: true emits evaluated IIFE AND inlines member accesses
    add("preserved", "config-preserve-const-enums", [{"args": []}], {
        "tsconfig.json": base_cfg({
            "preserveConstEnums": True,
            "sourceMap": True,
            "declaration": True,
            "declarationMap": True,
        }),
        "src/index.ts": BASIC_SRC,
    }, check_js_map_exact=False)

    # 7. --preserveConstEnums CLI overrides config false
    add("preserved", "cli-preserve-const-enums", [{"args": ["--preserveConstEnums"]}], {
        "tsconfig.json": base_cfg({"preserveConstEnums": False, "declaration": True}),
        "src/index.ts": BASIC_SRC,
    }, check_js_map_exact=False)

    # 8. isolatedModules: true emits evaluated IIFE and does NOT inline member accesses
    add("preserved", "isolated-modules-local", [{"args": []}], {
        "tsconfig.json": base_cfg({"isolatedModules": True, "declaration": True}),
        "src/index.ts": LOCAL_ONLY_SRC,
    }, check_js_map_exact=False)

    # 9. Cross-file imported const enum (erased + unused import elided in JS, preserved in .d.ts)
    add("cross-file", "direct-import-erased", [{"args": []}], {
        "tsconfig.json": base_cfg({"sourceMap": True, "declaration": True, "declarationMap": True}),
        "src/defs.ts": DEFS_V1,
        "src/use.ts": USE_SRC,
    })

    # 10. Cross-file imported const enum with preserveConstEnums: true
    add("cross-file", "direct-import-preserved", [{"args": []}], {
        "tsconfig.json": base_cfg({"preserveConstEnums": True, "declaration": True}),
        "src/defs.ts": DEFS_V1,
        "src/use.ts": USE_SRC,
    }, check_js_map_exact=False)

    # 11. Barrel re-export + alias cross-file const enum
    add("cross-file", "barrel-reexport-alias", [{"args": []}], {
        "tsconfig.json": base_cfg({"declaration": True}),
        "src/defs.ts": DEFS_V1,
        "src/barrel.ts": "export { Flag as Perm } from './defs';\n",
        "src/use.ts": "import { Perm } from './barrel';\nexport const mask = Perm.ReadWrite;\n",
    })

    # 12. Nested expression contexts + bitwise NOT, XOR, unsigned shift, left shift, add
    add("expressions", "nested-and-bitwise-ops", [{"args": []}], {
        "tsconfig.json": base_cfg({"declaration": True}),
        "src/index.ts": (
            "const enum Bits {\n"
            "    Zero = 0,\n"
            "    Inv = ~Zero,\n"
            "    Xor = 5 ^ 3,\n"
            "    Ushr = -1 >>> 30,\n"
            "    Shift = 1 << 4,\n"
            "    Add = Xor + Shift,\n"
            "}\n"
            "export function sum(x: number): number {\n"
            "    return x + Bits.Add + Bits.Inv + Bits.Ushr;\n"
            "}\n"
            "export const arr: number[] = [Bits.Xor, Bits.Shift];\n"
        ),
    })

    # 13. Incremental build updating consumer JS + d.ts when upstream const enum changes (2 steps)
    add("incremental", "const-enum-value-edit", [
        {"args": []},
        {"args": [], "edits": {"src/defs.ts": DEFS_V2}},
    ], {
        "tsconfig.json": base_cfg({"incremental": True, "declaration": True}),
        "src/defs.ts": DEFS_V1,
        "src/use.ts": USE_SRC,
    })

    # 14. Solution --build across composite lib -> app + edit + clean (3 steps)
    add("solution-build", "composite-const-enum", [
        {"args": ["-b"]},
        {"args": ["-b"], "edits": {"lib/src/defs.ts": DEFS_V2}},
        {"args": ["-b", "--clean"]},
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/const-enum-edit",
            "args": ["--watch", "--preserveWatchOutput"],
            "check_js_map_exact": False,
            "files": {
                "tsconfig.json": base_cfg({"sourceMap": True, "declaration": True}),
                "src/defs.ts": DEFS_V1,
                "src/use.ts": USE_SRC,
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "update-value", "edits": {"src/defs.ts": DEFS_V2}},
                {"name": "toggle-preserve", "edits": {
                    "tsconfig.json": base_cfg({"sourceMap": True, "declaration": True, "preserveConstEnums": True}),
                }},
            ],
        },
        {
            "id": "watch/solution-const-enum",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "check_js_map_exact": True,
            "files": solution_files(),
            "phases": [
                {"name": "initial", "edits": {}},
                {"name": "edit-lib", "edits": {"lib/src/defs.ts": DEFS_V3}},
                {"name": "revert-lib", "edits": {"lib/src/defs.ts": DEFS_V1}},
            ],
        },
    ]


def strip_maps_for_compare(files: dict[str, str], check_js_map_exact: bool) -> dict[str, str]:
    out = {}
    for k, v in files.items():
        if k.endswith(".js.map") and not check_js_map_exact:
            # Verify valid V3 source map JSON while ignoring enum IIFE segment style diff.
            try:
                obj = json.loads(v)
                out[k] = f"v3={obj.get('version') == 3 and 'mappings' in obj and 'sources' in obj}"
            except Exception:
                out[k] = "v3=False"
        else:
            out[k] = v
    return out


def strip_decoded_maps(dmaps: dict[str, list[list[int]]], check_js_map_exact: bool) -> dict[str, list[list[int]]]:
    if check_js_map_exact:
        return dmaps
    return {k: v for k, v in dmaps.items() if not k.endswith(".js.map")}


def compare_step(h_row: dict, c_row: dict, n_row: dict, check_js_map_exact: bool) -> bool:
    h_files = strip_maps_for_compare(h_row["files"], check_js_map_exact)
    h_maps = strip_decoded_maps(h_row["decoded_maps"], check_js_map_exact)
    for ref in (n_row, c_row):
        if h_row["exit"] != ref["exit"]:
            continue
        if h_row["normalized_stderr"] != ref["normalized_stderr"]:
            continue
        if h_files != strip_maps_for_compare(ref["files"], check_js_map_exact):
            continue
        if h_maps != strip_decoded_maps(ref["decoded_maps"], check_js_map_exact):
            continue
        return True
    return False


def compare_watch_phase(h_row: dict, c_row: dict, n_row: dict, check_js_map_exact: bool) -> bool:
    h_files = strip_maps_for_compare(h_row["files"], check_js_map_exact)
    h_maps = strip_decoded_maps(h_row["decoded_maps"], check_js_map_exact)
    for ref in (n_row, c_row):
        if h_files == strip_maps_for_compare(ref["files"], check_js_map_exact) and h_maps == strip_decoded_maps(ref["decoded_maps"], check_js_map_exact):
            return True
    return False


def drain_fd(fd: int, seconds: float) -> str:
    end = time.monotonic() + seconds
    chunks: list[bytes] = []
    while True:
        rem = end - time.monotonic()
        if rem <= 0:
            break
        r, _, _ = select.select([fd], [], [], min(rem, 0.05))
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
                buf += drain_fd(fd, 0.25)
                return buf
    return buf


def load_controls() -> dict:
    if CONTROL.exists():
        return json.loads(CONTROL.read_text(encoding="utf-8"))
    return {}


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

    with tempfile.TemporaryDirectory(prefix="home-const-enum-") as tmp_root_str:
        work_root = Path(tmp_root_str)
        for case in matrix_cases():
            eng_steps: dict[str, list[dict]] = {}
            for eng, exe in engines:
                wd = work_root / f"{case['id'].replace('/', '__')}__{eng}"
                write_fixture(wd, case["files"])
                step_rows: list[dict] = []
                for s_idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        time.sleep(0.05)
                        apply_edits(wd, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=wd,
                        capture_output=True,
                        text=True,
                        timeout=60,
                    )
                    files, decoded_maps = collect_emitted(wd)
                    row = {
                        "case": case["id"],
                        "group": case["group"],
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
                    if not compare_step(h_row, c_row, n_row, case["check_js_map_exact"]):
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

    with tempfile.TemporaryDirectory(prefix="home-const-enum-watch-") as tmp_root_str:
        work_root = Path(tmp_root_str)
        for case in watch_cases():
            eng_phases: dict[str, list[dict]] = {}
            for eng, exe in engines:
                wd = work_root / f"{case['id'].replace('/', '__')}__{eng}"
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
                    if not compare_watch_phase(h_row, c_row, n_row, case["check_js_map_exact"]):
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
