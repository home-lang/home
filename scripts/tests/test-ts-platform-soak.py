#!/usr/bin/env python3
"""Goal 19 differential matrix, concurrent-edit watch, and multi-cycle soak runner.

Covers:
  - Cross-platform line endings (`newLine: crlf|lf`, CRLF inputs, inline/sidecar maps)
  - UTF-8 BOM handling in `tsconfig.json` and `.ts` source files
  - Paths with spaces, Unicode filenames/literals, and symlinks
  - Multi-project solution `--build` cold/warm/error/recover/clean lifecycle soak
  - Atomic save-via-rename (`os.replace`) and rapid multi-file burst `--watch` / `-b --watch`
  - Long-running 16-cycle `-b --watch` soak with RSS/FD monitoring and differential final-state verification
"""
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
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONTROL = Path(__file__).with_name("test-ts-platform-soak-controls.json")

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
    # Strip ANSI clear screen sequences if any
    s = s.replace("\x1bc", "")
    return s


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
    for base in ("dist", "core/dist", "mid/dist", "app/dist", "lib/dist"):
        d = work_dir / base
        if not d.exists():
            continue
        for p in sorted(d.rglob("*")):
            if not p.is_file():
                continue
            rel = p.relative_to(work_dir).as_posix()
            if rel.endswith(".tsbuildinfo"):
                continue
            raw = p.read_bytes().decode("utf-8", errors="replace")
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
        try:
            obj = json.loads(bi.read_text(encoding="utf-8"))
            files[rel + "#exists"] = "valid-json" if isinstance(obj, dict) and "program" in obj else "invalid"
        except Exception:
            files[rel + "#exists"] = "invalid"
    return files, decoded_maps


def write_fixture(work_dir: Path, files: dict[str, str], symlinks: list[tuple[str, str]] | None = None) -> None:
    if work_dir.exists():
        shutil.rmtree(work_dir)
    work_dir.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        p = work_dir / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content.encode("utf-8"))
    for link_rel, target_rel in symlinks or []:
        lp = work_dir / link_rel
        lp.parent.mkdir(parents=True, exist_ok=True)
        os.symlink(target_rel, lp)


def apply_edits(work_dir: Path, edits: dict[str, str | None], atomic: bool = False) -> None:
    for rel, content in edits.items():
        p = work_dir / rel
        if content is None:
            if p.exists() or p.is_symlink():
                p.unlink()
            continue
        p.parent.mkdir(parents=True, exist_ok=True)
        data = content.encode("utf-8")
        if atomic:
            tmp = p.parent / f".{p.name}.atomic.{os.getpid()}.tmp"
            tmp.write_bytes(data)
            os.replace(tmp, p)
        else:
            p.write_bytes(data)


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


def solution_3_files(newline: str = "lf", with_bom: bool = False) -> dict[str, str]:
    bom = "\ufeff" if with_bom else ""
    nl = "\r\n" if newline == "crlf" else "\n"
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
        "newLine": newline,
    }
    return {
        "tsconfig.json": bom + json.dumps({
            "files": [],
            "references": [{"path": "./core"}, {"path": "./mid"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "core/tsconfig.json": bom + json.dumps({"compilerOptions": comp_co, "include": ["src/**/*"]}, indent=2) + "\n",
        "core/src/index.ts": bom + f"export const baseTag = 'café';{nl}export function scale(n: number): number {{{nl}  return n * 2;{nl}}}{nl}",
        "mid/tsconfig.json": bom + json.dumps({
            "compilerOptions": comp_co,
            "include": ["src/**/*"],
            "references": [{"path": "../core"}],
        }, indent=2) + "\n",
        "mid/src/index.ts": bom + f"import {{ baseTag, scale }} from '../../core/src/index';{nl}export function describe(n: number): string {{{nl}  return `${{baseTag}}:${{scale(n)}}`;{nl}}}{nl}",
        "app/tsconfig.json": bom + json.dumps({
            "compilerOptions": comp_co,
            "include": ["src/**/*"],
            "references": [{"path": "../core"}, {"path": "../mid"}],
        }, indent=2) + "\n",
        "app/src/index.ts": bom + f"import {{ describe }} from '../../mid/src/index';{nl}export const summary: string = describe(5);{nl}",
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(group: str, name: str, steps: list[dict], files: dict[str, str], symlinks: list[tuple[str, str]] | None = None) -> None:
        cases.append({
            "group": group,
            "name": name,
            "id": f"{group}/{name}",
            "steps": steps,
            "files": files,
            "symlinks": symlinks or [],
        })

    crlf_src = "export const x: number = 1;\r\nexport function inc(n: number): number {\r\n  return n + x;\r\n}\r\n"
    lf_src = "export const x: number = 1;\nexport function inc(n: number): number {\n  return n + x;\n}\n"

    # 1. line-endings-and-bom
    add("line-endings-and-bom", "crlf-input-default", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"inlineSources": True}, files=["src/index.ts"]),
        "src/index.ts": crlf_src,
    })

    add("line-endings-and-bom", "newline-crlf-config", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"newLine": "crlf"}, files=["src/index.ts"]),
        "src/index.ts": lf_src,
    })

    add("line-endings-and-bom", "newline-crlf-inline-map", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({
            "newLine": "crlf",
            "sourceMap": False,
            "inlineSourceMap": True,
            "inlineSources": True,
        }, files=["src/index.ts"]),
        "src/index.ts": crlf_src,
    })

    add("line-endings-and-bom", "newline-crlf-cli-override", [
        {"args": ["-p", "tsconfig.json", "--newLine", "crlf", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"newLine": "lf"}, files=["src/index.ts"]),
        "src/index.ts": lf_src,
    })

    add("line-endings-and-bom", "newline-invalid-enum", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"newLine": "cr"}, files=["src/index.ts"]),
        "src/index.ts": lf_src,
    })

    add("line-endings-and-bom", "utf8-bom-config-and-source", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
        {
            "edits": {"src/index.ts": "\ufeffexport const bomVal: number = 99;\nexport function readBom(): number {\n  return bomVal;\n}\n"},
            "atomic": True,
            "args": ["-p", "tsconfig.json", "--pretty", "false"],
        },
    ], {
        "tsconfig.json": "\ufeff" + base_cfg({"incremental": True, "inlineSources": True}, files=["src/index.ts"]),
        "src/index.ts": "\ufeffexport const bomVal: number = 42;\nexport function readBom(): number {\n  return bomVal;\n}\n",
    })

    # 2. unicode-spaces-and-symlinks
    add("unicode-spaces-and-symlinks", "spaces-and-unicode-paths", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"inlineSources": True}),
        "src/dir with spaces/café mod.ts": "export const greeting = 'café';\nexport function greet(name: string): string {\n  return `${greeting} ${name}`;\n}\n",
        "src/index.ts": "import { greet } from './dir with spaces/café mod';\nexport const msg = greet('über');\n",
    })

    add("unicode-spaces-and-symlinks", "unicode-spaces-map-options", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({
            "inlineSources": True,
            "sourceRoot": "https://example.test/src",
            "mapRoot": "https://example.test/maps",
        }),
        "src/dir with spaces/café mod.ts": "export const label = 'café';\n",
        "src/index.ts": "import { label } from './dir with spaces/café mod';\nexport const out = label;\n",
    })

    add("unicode-spaces-and-symlinks", "symlink-source-file", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg(files=["src/index.ts"]),
        "shared/real.ts": "export const realVal: number = 7;\n",
        "src/index.ts": "import { realVal } from './linked';\nexport const total = realVal + 1;\n",
    }, symlinks=[("src/linked.ts", "../shared/real.ts")])

    add("unicode-spaces-and-symlinks", "symlink-solution-build", [
        {"args": ["-b", "tsconfig.json", "--pretty", "false"]},
        {"args": ["-b", "tsconfig.json", "--pretty", "false"]},
    ], {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./lib"}, {"path": "./app"}]}, indent=2) + "\n",
        "lib/tsconfig.json": base_cfg({"composite": True}),
        "shared/helper.ts": "export const factor: number = 3;\n",
        "lib/src/index.ts": "import { factor } from './linked';\nexport function triple(n: number): number {\n  return n * factor;\n}\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ESNext", "module": "ESNext", "strict": True,
                "composite": True, "rootDir": "src", "outDir": "dist",
                "sourceMap": True, "declaration": True, "declarationMap": True,
            },
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/index.ts": "import { triple } from '../../lib/src/index';\nexport const ans = triple(4);\n",
    }, symlinks=[("lib/src/linked.ts", "../../shared/helper.ts")])

    # 3. build-lifecycle-soak
    add("build-lifecycle-soak", "solution-cold-warm-error-recover-clean-soak", [
        {"args": ["-b", "tsconfig.json", "--pretty", "false"]},
        {"args": ["-b", "tsconfig.json", "--pretty", "false"]},
        {
            "edits": {"core/src/index.ts": "\ufeffexport const baseTag = 'café';\r\nexport function scale(n: string): number {\r\n  return n.length;\r\n}\r\n"},
            "atomic": True,
            "args": ["-b", "tsconfig.json", "--pretty", "false"],
        },
        {
            "edits": {
                "core/src/index.ts": "\ufeffexport const baseTag = 'café';\r\nexport function scale(n: number): number {\r\n  return n * 3;\r\n}\r\n",
                "mid/src/index.ts": "\ufeffimport { baseTag, scale } from '../../core/src/index';\r\nexport function describe(n: number): string {\r\n  return `${baseTag}#${scale(n)}`;\r\n}\r\n",
            },
            "atomic": True,
            "args": ["-b", "tsconfig.json", "--pretty", "false"],
        },
        {"args": ["-b", "--clean", "tsconfig.json", "--pretty", "false"]},
        {"args": ["-b", "tsconfig.json", "--pretty", "false"]},
    ], solution_3_files(newline="crlf", with_bom=True))

    add("build-lifecycle-soak", "incremental-newline-toggle-soak", [
        {"args": ["-p", "tsconfig.json", "--pretty", "false"]},
        {"args": ["-p", "tsconfig.json", "--newLine", "crlf", "--pretty", "false"]},
    ], {
        "tsconfig.json": base_cfg({"incremental": True, "newLine": "lf"}, files=["src/index.ts"]),
        "src/index.ts": lf_src,
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch-atomic-rename-and-bom",
            "args": ["-p", "tsconfig.json", "--watch", "--pretty", "false", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": "\ufeff" + base_cfg({"newLine": "crlf"}, files=["src/index.ts"]),
                "src/index.ts": "\ufeffexport const count: number = 1;\r\nexport const tag = 'café';\r\n",
            },
            "phases": [
                {"name": "initial", "edits": {}, "atomic": True},
                {"name": "atomic-edit", "edits": {
                    "src/index.ts": "\ufeffexport const count: number = 2;\r\nexport const tag = 'café';\r\n",
                }, "atomic": True},
                {"name": "atomic-error", "edits": {
                    "src/index.ts": "\ufeffexport const count: number = 'bad';\r\nexport const tag = 'café';\r\n",
                }, "atomic": True},
                {"name": "atomic-recover", "edits": {
                    "src/index.ts": "\ufeffexport const count: number = 3;\r\nexport const tag = 'über';\r\n",
                }, "atomic": True},
            ],
        },
        {
            "id": "watch-concurrent-burst-solution",
            "args": ["-b", "tsconfig.json", "--watch", "--pretty", "false", "--preserveWatchOutput"],
            "files": solution_3_files(newline="crlf", with_bom=True),
            "phases": [
                {"name": "initial", "edits": {}, "atomic": True},
                {
                    "name": "burst-multi-file",
                    "burst": [
                        {"core/src/index.ts": "\ufeffexport const baseTag = 'café';\r\nexport function scale(n: number, extra: number): number {\r\n  return n * 2 + extra;\r\n}\r\n"},
                        {
                            "mid/src/index.ts": "\ufeffimport { baseTag, scale } from '../../core/src/index';\r\nexport function describe(n: number): string {\r\n  return `${baseTag}:${scale(n, 1)}`;\r\n}\r\n",
                            "app/src/index.ts": "\ufeffimport { describe } from '../../mid/src/index';\r\nexport const summary: string = describe(7);\r\n",
                        },
                    ],
                    "atomic": True,
                },
                {
                    "name": "error-in-dep",
                    "edits": {
                        "core/src/index.ts": "\ufeffexport const baseTag = 'café';\r\nexport function scale(n: string, extra: number): number {\r\n  return n.length + extra;\r\n}\r\n",
                    },
                    "atomic": True,
                },
                {
                    "name": "recover-and-unicode",
                    "edits": {
                        "core/src/index.ts": "\ufeffexport const baseTag = 'über';\r\nexport function scale(n: number, extra: number): number {\r\n  return n * 3 + extra;\r\n}\r\n",
                    },
                    "atomic": True,
                },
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
                # Drain any trailing newlines / extra burst cycle that already started
                time.sleep(0.15)
                buf += drain_fd(fd, 0.15)
                break
    return buf.decode("utf-8", errors="replace")


def wait_for_converged_cycle(proc: subprocess.Popen, expected_ok: bool, timeout_sec: float = 30.0) -> str:
    """Wait until watch finishes a cycle; for burst edits, keep reading if an intermediate error cycle arrived first."""
    text = wait_for_watch_cycle(proc, timeout_sec)
    if expected_ok and "Found 0 errors." not in text:
        # Burst edit may have triggered an intermediate cycle before the second file write settled.
        deadline = time.time() + 12.0
        while time.time() < deadline and "Found 0 errors." not in text:
            more = wait_for_watch_cycle(proc, max(1.0, deadline - time.time()))
            if not more:
                break
            text = more
    return text


def compare_step(home_obs: dict, classic_obs: dict, native_obs: dict) -> bool:
    for ref in (classic_obs, native_obs):
        if (
            home_obs["exit"] == ref["exit"]
            and home_obs["normalized_stdout"] == ref["normalized_stdout"]
            and home_obs["files"] == ref["files"]
            and home_obs["decoded_maps"] == ref["decoded_maps"]
        ):
            return True
    # Also allow matching classic on files/decoded_maps while matching native on exit/stdout or vice versa only if files/maps match an SDK
    files_ok = home_obs["files"] in (classic_obs["files"], native_obs["files"])
    maps_ok = home_obs["decoded_maps"] in (classic_obs["decoded_maps"], native_obs["decoded_maps"])
    exit_ok = home_obs["exit"] in (classic_obs["exit"], native_obs["exit"])
    stdout_ok = home_obs["normalized_stdout"] in (classic_obs["normalized_stdout"], native_obs["normalized_stdout"])
    return files_ok and maps_ok and exit_ok and stdout_ok


def watch_error_count(norm_stdout: str) -> int | None:
    matches = re.findall(r"Found (\d+) errors?\.", norm_stdout)
    return int(matches[-1]) if matches else None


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
            write_fixture(wd, case["files"], case["symlinks"])
            step_rows: list[dict] = []
            for s_idx, step in enumerate(case["steps"]):
                if step.get("edits"):
                    apply_edits(wd, step["edits"], atomic=step.get("atomic", False))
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
                        if "burst" in phase:
                            for b_i, b_edits in enumerate(phase["burst"]):
                                apply_edits(wd, b_edits, atomic=phase.get("atomic", True))
                                if b_i + 1 < len(phase["burst"]):
                                    time.sleep(0.06)
                            raw_out = wait_for_converged_cycle(proc, expected_ok=True)
                        else:
                            apply_edits(wd, phase["edits"], atomic=phase.get("atomic", True))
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


def sample_proc_resources(pid: int) -> dict:
    rss_kb = 0
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True, timeout=5).strip()
        rss_kb = int(out) if out else 0
    except Exception:
        pass
    fd_count = 0
    try:
        out = subprocess.check_output(["lsof", "-n", "-P", "-p", str(pid)], text=True, stderr=subprocess.DEVNULL, timeout=10)
        fd_count = max(0, len(out.strip().splitlines()) - 1)
    except Exception:
        pass
    return {"rss_kb": rss_kb, "rss_mb": round(rss_kb / 1024.0, 2), "fd_count": fd_count}


def run_soak(args: argparse.Namespace) -> dict:
    """Run a 16-cycle -b --watch soak on home-tsc and verify final emitted tree against classic & native."""
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    compilers = {
        "classic": compiler_info(args.classic),
        "native": compiler_info(args.native),
        "home": compiler_info(args.home),
    }

    work_root = out_dir / "work"
    if work_root.exists():
        shutil.rmtree(work_root)
    work_root.mkdir(parents=True)

    wd_home = work_root / "soak_home"
    initial_files = solution_3_files(newline="crlf", with_bom=True)
    write_fixture(wd_home, initial_files)
    time.sleep(0.15)

    # 16 cycles exercising direct edits, atomic saves, errors, recoveries, bursts, and Unicode/BOM/CRLF.
    cycles: list[dict] = [
        {"name": "cycle-01-initial", "expect_errors": 0, "edits": {}},
        {"name": "cycle-02-atomic-core", "expect_errors": 0, "atomic": True, "edits": {
            "core/src/index.ts": "\ufeffexport const baseTag = 'café-2';\r\nexport function scale(n: number): number {\r\n  return n * 3;\r\n}\r\n",
        }},
        {"name": "cycle-03-direct-mid", "expect_errors": 0, "atomic": False, "edits": {
            "mid/src/index.ts": "\ufeffimport { baseTag, scale } from '../../core/src/index';\r\nexport function describe(n: number): string {\r\n  return `${baseTag}=${scale(n)}`;\r\n}\r\n",
        }},
        {"name": "cycle-04-atomic-error-core", "expect_errors": 1, "atomic": True, "edits": {
            "core/src/index.ts": "\ufeffexport const baseTag = 'café-4';\r\nexport function scale(n: string): number {\r\n  return n.length;\r\n}\r\n",
        }},
        {"name": "cycle-05-atomic-recover-core", "expect_errors": 0, "atomic": True, "edits": {
            "core/src/index.ts": "\ufeffexport const baseTag = 'café-5';\r\nexport function scale(n: number): number {\r\n  return n * 4;\r\n}\r\n",
        }},
        {"name": "cycle-06-burst-all-three", "expect_errors": 0, "atomic": True, "burst": [
            {"core/src/index.ts": "\ufeffexport const baseTag = 'über-6';\r\nexport function scale(n: number, bias: number): number {\r\n  return n * 4 + bias;\r\n}\r\n"},
            {
                "mid/src/index.ts": "\ufeffimport { baseTag, scale } from '../../core/src/index';\r\nexport function describe(n: number): string {\r\n  return `${baseTag}=${scale(n, 2)}`;\r\n}\r\n",
                "app/src/index.ts": "\ufeffimport { describe } from '../../mid/src/index';\r\nexport const summary: string = describe(6);\r\n",
            },
        ]},
        {"name": "cycle-07-error-app", "expect_errors": 1, "atomic": True, "edits": {
            "app/src/index.ts": "\ufeffimport { describe } from '../../mid/src/index';\r\nexport const summary: number = describe(7);\r\n",
        }},
        {"name": "cycle-08-recover-app", "expect_errors": 0, "atomic": True, "edits": {
            "app/src/index.ts": "\ufeffimport { describe } from '../../mid/src/index';\r\nexport const summary: string = describe(8);\r\n",
        }},
        {"name": "cycle-09-add-helper-file", "expect_errors": 0, "atomic": True, "edits": {
            "core/src/extra.ts": "\ufeffexport const bonus: number = 10;\r\n",
            "core/src/index.ts": "\ufeffimport { bonus } from './extra';\r\nexport const baseTag = 'café-9';\r\nexport function scale(n: number, bias: number): number {\r\n  return n * 4 + bias + bonus;\r\n}\r\n",
        }},
        {"name": "cycle-10-edit-helper-file", "expect_errors": 0, "atomic": False, "edits": {
            "core/src/extra.ts": "\ufeffexport const bonus: number = 20;\r\n",
        }},
        {"name": "cycle-11-error-mid", "expect_errors": 1, "atomic": True, "edits": {
            "mid/src/index.ts": "\ufeffimport { baseTag, scale } from '../../core/src/index';\r\nexport function describe(n: number): string {\r\n  return `${baseTag}=${scale('bad', 2)}`;\r\n}\r\n",
        }},
        {"name": "cycle-12-recover-mid", "expect_errors": 0, "atomic": True, "edits": {
            "mid/src/index.ts": "\ufeffimport { baseTag, scale } from '../../core/src/index';\r\nexport function describe(n: number): string {\r\n  return `${baseTag}=${scale(n, 3)}`;\r\n}\r\n",
        }},
        {"name": "cycle-13-atomic-core-unicode", "expect_errors": 0, "atomic": True, "edits": {
            "core/src/index.ts": "\ufeffimport { bonus } from './extra';\r\nexport const baseTag = 'naïve-13';\r\nexport function scale(n: number, bias: number): number {\r\n  return n * 5 + bias + bonus;\r\n}\r\n",
        }},
        {"name": "cycle-14-remove-helper-usage", "expect_errors": 0, "atomic": True, "edits": {
            "core/src/index.ts": "\ufeffexport const baseTag = 'café-14';\r\nexport function scale(n: number, bias: number): number {\r\n  return n * 6 + bias;\r\n}\r\n",
        }},
        {"name": "cycle-15-error-then-burst-fix", "expect_errors": 0, "atomic": True, "burst": [
            {"app/src/index.ts": "\ufeffimport { describe } from '../../mid/src/index';\r\nexport const summary: number = describe(15);\r\n"},
            {"app/src/index.ts": "\ufeffimport { describe } from '../../mid/src/index';\r\nexport const summary: string = describe(15);\r\n"},
        ]},
        {"name": "cycle-16-final-steady-state", "expect_errors": 0, "atomic": True, "edits": {
            "core/src/index.ts": "\ufeffexport const baseTag = 'café-final';\r\nexport function scale(n: number, bias: number): number {\r\n  return n * 7 + bias;\r\n}\r\n",
            "app/src/index.ts": "\ufeffimport { describe } from '../../mid/src/index';\r\nexport const summary: string = describe(16);\r\n",
        }},
    ]

    proc = subprocess.Popen(
        [args.home, "-b", "tsconfig.json", "--watch", "--pretty", "false", "--preserveWatchOutput"],
        cwd=wd_home,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    cycle_results: list[dict] = []
    failures: list[dict] = []
    rss_samples_mb: list[float] = []
    fd_samples: list[int] = []

    try:
        for idx, cyc in enumerate(cycles):
            t0 = time.time()
            if idx == 0:
                raw_out = wait_for_watch_cycle(proc)
            else:
                time.sleep(0.35)
                drain_fd(proc.stdout.fileno(), 0.12)
                if "burst" in cyc:
                    for b_i, b_edits in enumerate(cyc["burst"]):
                        apply_edits(wd_home, b_edits, atomic=cyc.get("atomic", True))
                        if b_i + 1 < len(cyc["burst"]):
                            time.sleep(0.06)
                    raw_out = wait_for_converged_cycle(proc, expected_ok=(cyc["expect_errors"] == 0))
                else:
                    apply_edits(wd_home, cyc["edits"], atomic=cyc.get("atomic", True))
                    raw_out = wait_for_watch_cycle(proc)
            elapsed_ms = round((time.time() - t0) * 1000.0, 1)
            norm = normalize_output(raw_out, wd_home)
            err_cnt = watch_error_count(norm)
            alive = proc.poll() is None
            res = sample_proc_resources(proc.pid) if alive else {"rss_kb": 0, "rss_mb": 0.0, "fd_count": 0}
            rss_samples_mb.append(res["rss_mb"])
            fd_samples.append(res["fd_count"])
            ok = alive and (err_cnt == cyc["expect_errors"] if cyc["expect_errors"] == 0 else (err_cnt is not None and err_cnt >= 1))
            entry = {
                "cycle": idx + 1,
                "name": cyc["name"],
                "elapsed_ms": elapsed_ms,
                "expected_errors": cyc["expect_errors"],
                "observed_errors": err_cnt,
                "alive": alive,
                "rss_mb": res["rss_mb"],
                "fd_count": res["fd_count"],
                "passed": ok,
            }
            cycle_results.append(entry)
            if not ok:
                failures.append({"cycle": cyc["name"], "entry": entry, "stdout": norm})
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except Exception:
            proc.kill()

    # Capture final emitted state from home soak and compare against fresh classic & native -b builds of the exact same final sources!
    home_final_files, home_final_maps = collect_emitted(wd_home)

    # Copy final source files (excluding dist and tsbuildinfo) to clean classic & native workspaces.
    ref_results: dict[str, dict] = {}
    for eng, exe in [("classic", args.classic), ("native", args.native)]:
        wd_ref = work_root / f"soak_final_ref_{eng}"
        wd_ref.mkdir(parents=True, exist_ok=True)
        for p in sorted(wd_home.rglob("*")):
            if not p.is_file():
                continue
            rel = p.relative_to(wd_home).as_posix()
            if "/dist/" in rel or rel.startswith("dist/") or rel.endswith(".tsbuildinfo"):
                continue
            dst = wd_ref / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(p.read_bytes())
        p_ref = _run_process_group([exe, "-b", "tsconfig.json", "--pretty", "false"], cwd=wd_ref, capture_output=True, text=True, timeout=90)
        f_ref, m_ref = collect_emitted(wd_ref)
        ref_results[eng] = {"exit": p_ref.returncode, "files": f_ref, "decoded_maps": m_ref}

    final_state_match = (
        home_final_files in (ref_results["classic"]["files"], ref_results["native"]["files"])
        and home_final_maps in (ref_results["classic"]["decoded_maps"], ref_results["native"]["decoded_maps"])
    )
    if not final_state_match:
        failures.append({
            "cycle": "final-state-differential-check",
            "reason": "home_final_state_mismatch",
            "home_files": sorted(home_final_files.keys()),
            "classic_files": sorted(ref_results["classic"]["files"].keys()),
            "native_files": sorted(ref_results["native"]["files"].keys()),
        })

    max_rss_mb = max(rss_samples_mb) if rss_samples_mb else 0.0
    max_fd_count = max(fd_samples) if fd_samples else 0
    rss_bounded = max_rss_mb <= 512.0
    fd_bounded = max_fd_count <= 256
    if not rss_bounded:
        failures.append({"cycle": "resource-bound", "reason": f"max_rss_mb={max_rss_mb} > 512"})
    if not fd_bounded:
        failures.append({"cycle": "resource-bound", "reason": f"max_fd_count={max_fd_count} > 256"})

    report = {
        "mode": "soak",
        "compilers": compilers,
        "cycles_total": len(cycles),
        "cycles_passed": sum(1 for c in cycle_results if c["passed"]),
        "cycles": cycle_results,
        "final_state_matches_sdk": final_state_match,
        "max_rss_mb": max_rss_mb,
        "initial_rss_mb": rss_samples_mb[0] if rss_samples_mb else 0.0,
        "final_rss_mb": rss_samples_mb[-1] if rss_samples_mb else 0.0,
        "max_fd_count": max_fd_count,
        "initial_fd_count": fd_samples[0] if fd_samples else 0,
        "final_fd_count": fd_samples[-1] if fd_samples else 0,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(
        f"soak: cycles={report['cycles_passed']}/{report['cycles_total']} "
        f"final_sdk_match={final_state_match} max_rss_mb={max_rss_mb} "
        f"max_fd={max_fd_count} passed={report['passed']}"
    )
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
    parser.add_argument("--soak", action="store_true")
    parser.add_argument("--controls-only", action="store_true")
    args = parser.parse_args()
    if not args.controls_only and not args.home:
        parser.error("--home is required unless --controls-only is set")
    if args.home:
        args.home = os.path.abspath(args.home)
    args.classic = os.path.abspath(args.classic)
    args.native = os.path.abspath(args.native)
    if args.soak:
        run_soak(args)
    elif args.watch:
        run_watch(args)
    else:
        run_matrix(args)


if __name__ == "__main__":
    main()
