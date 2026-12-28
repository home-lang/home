#!/usr/bin/env python3
"""Goal 25 differential matrix and watch runner for --rewriteRelativeImportExtensions parity."""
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

CONTROL = Path(__file__).with_name("test-ts-rewrite-relative-import-extensions-controls.json")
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


def collect_emitted(work_dir: Path) -> dict[str, str]:
    emitted: dict[str, str] = {}
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.endswith(".tsbuildinfo"):
            continue
        if rel.startswith("dist/") or "/dist/" in rel:
            emitted[rel] = p.read_text(encoding="utf-8")
    return emitted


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
        "rewriteRelativeImportExtensions": True,
    }
    if extra:
        co.update(extra)
    obj: dict = {"compilerOptions": co}
    if include is not None:
        obj["include"] = include
    return json.dumps(obj, indent=2) + "\n"


def solution_files() -> dict[str, str]:
    lib_co = {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "Bundler",
        "strict": True,
        "composite": True,
        "rootDir": "src",
        "outDir": "dist",
        "rewriteRelativeImportExtensions": True,
    }
    app_co = dict(lib_co)
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": lib_co, "include": ["src/**/*"]}, indent=2) + "\n",
        "lib/src/u.ts": "export function getU(): number {\n    return 1;\n}\n",
        "lib/src/index.ts": "export { getU } from './u.ts';\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": app_co,
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/helper.ts": "export const bump: number = 10;\n",
        "app/src/main.ts": (
            "import { bump } from './helper.ts';\n"
            "import { getU } from '../../lib/src/index';\n"
            "export const out: number = getU() + bump;\n"
        ),
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(group: str, name: str, steps: list[dict], files: dict[str, str], is_json: bool = False) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
            "is_json": is_json,
        })

    # 1. Static ESM imports/re-exports/side-effect/type imports (JS + .js.map rewritten, .d.ts preserved)
    add("esm", "static-imports-and-reexports", [{"args": []}], {
        "tsconfig.json": cfg({"declaration": True, "sourceMap": True}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\nexport interface Foo { x: number; }\n",
        "src/side.ts": "export const side: number = 1;\n",
        "src/main.ts": (
            "import { a, type Foo } from './a.ts';\n"
            'import "./side.ts";\n'
            "export { a as a2 } from './a.ts';\n"
            "export * from './a.ts';\n"
            "export * as ns from './a.ts';\n"
            "export type Bar = import('./a.ts').Foo;\n"
            "export const f: Foo = { x: a };\n"
        ),
    })

    # 2. Double-quoted & parent-relative imports + verbatimModuleSyntax + declarationMap
    add("esm", "double-quote-and-parent-relative", [{"args": []}], {
        "tsconfig.json": cfg({"declaration": True, "declarationMap": True, "verbatimModuleSyntax": True}, ["src/**/*"]),
        "src/shared/u.ts": "export const u: number = 1;\nexport type U = number;\n",
        "src/app/m.ts": (
            'import { u } from "../shared/u.ts";\n'
            'import type { U } from "../shared/u.ts";\n'
            "export const val: U = u;\n"
        ),
    })

    # 3. Dynamic import string literal (rewritten, 0 TS2307, no helper) & no-sub template (untouched)
    add("esm", "dynamic-import-literal-and-template", [{"args": []}], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/main.ts": (
            "export const p1 = import('./a.ts');\n"
            "export const p2 = import(`./a.ts`);\n"
        ),
    })

    # 4. Dynamic import expression -> inline __rewriteRelativeImportExtension helper
    add("esm", "dynamic-import-runtime-helper", [{"args": []}], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/main.ts": (
            "declare const modPath: string;\n"
            "export const p1 = import(modPath);\n"
            "const name = 'a';\n"
            "export const p2 = import(`./${name}.ts`);\n"
        ),
    })

    # 5. Dynamic import expression with jsx: preserve -> __rewriteRelativeImportExtension(expr, true)
    add("esm", "dynamic-import-jsx-preserve-helper", [{"args": []}], {
        "tsconfig.json": cfg({"jsx": "preserve"}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/main.ts": (
            "declare const modPath: string;\n"
            "export const p1 = import(modPath);\n"
            "export const p2 = import('./a.ts');\n"
        ),
    })

    # 6. Dynamic import expression with noEmitHelpers: true -> omits inline helper definition
    add("esm", "dynamic-import-no-emit-helpers", [{"args": []}], {
        "tsconfig.json": cfg({"noEmitHelpers": True}, ["src/**/*"]),
        "src/main.ts": (
            "declare const modPath: string;\n"
            "export const p1 = import(modPath);\n"
        ),
    })

    # 7. Extension matrix: .tsx -> .js, .mts -> .mjs, .cts -> .cjs, .foo.ts -> .foo.js,
    #    uppercase .TS/.MTS/.CTS unchanged, .d.ts/.d.mts/.d.cts/.d.css.ts unchanged, bare pkg unchanged
    add("extensions", "tsx-mts-cts-case-and-non-relative", [{"args": []}], {
        "tsconfig.json": cfg({"noCheck": True, "jsx": "react-jsx"}, ["src/**/*"]),
        "src/main.ts": (
            "import { a } from './comp.tsx';\n"
            "import { b } from './m.mts';\n"
            "import { c } from './c.cts';\n"
            "import { d } from './qux.foo.ts';\n"
            "import { e } from './upper.TS';\n"
            "import { f } from './upper.MTS';\n"
            "import { g } from './upper.CTS';\n"
            "import { h } from './keep.d.ts';\n"
            "import { i } from './keep.d.mts';\n"
            "import { j } from './keep.d.cts';\n"
            "import { k } from './style.d.css.ts';\n"
            "import { l } from 'pkg/file.ts';\n"
            "export const all = [a, b, c, d, e, f, g, h, i, j, k, l];\n"
        ),
    })

    # 8. jsx: preserve rewrites .tsx specifier to .jsx
    add("extensions", "jsx-preserve-tsx-specifier", [{"args": []}], {
        "tsconfig.json": cfg({"noCheck": True, "jsx": "preserve"}, ["src/**/*"]),
        "src/app.ts": (
            "import { Comp } from './comp.tsx';\n"
            "export const c = Comp;\n"
        ),
    })

    # 9. Source map column parity when .tsx shrinks to .js
    add("sourcemap", "tsx-to-js-mapping", [{"args": []}], {
        "tsconfig.json": cfg({"sourceMap": True, "jsx": "react-jsx", "noCheck": True}, ["src/**/*"]),
        "src/comp.tsx": "export const c = 1;\n",
        "src/main.ts": "import { c } from './comp.tsx';\nexport const out = c + 1;\n",
    })

    # 10. `import b = require('./b.ts')` under module: Preserve rewritten to `require("./b.js")`
    add("cjs", "import-equals-require", [{"args": []}], {
        "tsconfig.json": cfg({"module": "Preserve", "moduleResolution": "Bundler"}, ["src/**/*"]),
        "src/b.ts": "const x = 2;\nexport = x;\n",
        "src/main.ts": (
            "import b = require('./b.ts');\n"
            "const y = b + 1;\n"
            "void y;\n"
        ),
    })

    # 11. CLI --rewriteRelativeImportExtensions false overrides tsconfig true
    add("config", "cli-override-false", [{
        "args": [
            "--rewriteRelativeImportExtensions", "false",
            "--noEmit", "false",
            "--allowImportingTsExtensions", "false",
        ],
    }], {
        "tsconfig.json": cfg({"declaration": True, "allowImportingTsExtensions": True, "noEmit": True}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a.ts';\nexport const b: number = a;\n",
    })

    # 12. CLI --rewriteRelativeImportExtensions on positional file without tsconfig
    add("config", "cli-override-true-positional", [{
        "args": [
            "--rewriteRelativeImportExtensions",
            "--module", "ESNext",
            "--target", "ES2022",
            "--outDir", "dist",
            "--rootDir", "src",
            "--declaration",
            "src/b.ts",
        ],
    }], {
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a.ts';\nexport const b: number = a;\n",
    })

    # 13. --showConfig includes rewriteRelativeImportExtensions: true
    add("config", "show-config", [{"args": ["--showConfig"]}], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    }, is_json=True)

    # 14. --incremental cold build + warm incremental edit rebuild preserving extension rewrites
    add("incremental", "edit-rebuild-preserves-rewrite", [
        {"args": ["--incremental"]},
        {
            "args": ["--incremental"],
            "edits": {
                "src/b.ts": (
                    "import { a } from './a.ts';\n"
                    "export const b: number = a + 2;\n"
                    "export const dyn = import('./a.ts');\n"
                ),
            },
        },
    ], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a.ts';\nexport const b: number = a;\n",
    })

    # 15. Solution -b cold + warm build with rewriteRelativeImportExtensions
    add("build", "solution-rewrite-ext", [
        {"args": ["-b"]},
        {"args": ["-b"]},
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/rewrite-static-and-dynamic",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": cfg({"declaration": True}, ["src/**/*"]),
                "src/a.ts": "export const a: number = 1;\n",
                "src/b.ts": "import { a } from './a.ts';\nexport const b: number = a;\n",
            },
            "phases": [
                {"name": "initial", "edits": {}},
                {
                    "name": "add-dynamic-expr",
                    "edits": {
                        "src/b.ts": (
                            "import { a } from './a.ts';\n"
                            "declare const dynPath: string;\n"
                            "export const b: number = a + 1;\n"
                            "export const loaded: Promise<unknown> = import(dynPath);\n"
                        ),
                    },
                },
                {
                    "name": "switch-to-static-dynamic",
                    "edits": {
                        "src/b.ts": (
                            "import { a } from './a.ts';\n"
                            "export const b: number = a + 2;\n"
                            "export const loaded: Promise<unknown> = import('./a.ts');\n"
                        ),
                    },
                },
            ],
        },
        {
            "id": "watch/solution-build-rewrite",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "edits": {}},
                {
                    "name": "edit-app",
                    "edits": {
                        "app/src/main.ts": (
                            "import { bump } from './helper.ts';\n"
                            "import { getU } from '../../lib/src/index';\n"
                            "export const out: number = getU() + bump + 1;\n"
                        ),
                    },
                },
                {
                    "name": "edit-lib-body",
                    "edits": {
                        "lib/src/u.ts": "export function getU(): number {\n    return 2;\n}\n",
                    },
                },
            ],
        },
    ]


def compare_step(h_row: dict, c_row: dict, n_row: dict, is_json: bool) -> bool:
    for ref in (c_row, n_row):
        if h_row["exit"] != ref["exit"]:
            continue
        if h_row["normalized_stderr"] != ref["normalized_stderr"]:
            continue
        if is_json:
            if h_row["parsed_json"] is not None and h_row["parsed_json"] == ref["parsed_json"]:
                return True
        else:
            if h_row["normalized_stdout"] == ref["normalized_stdout"] and h_row["emitted"] == ref["emitted"]:
                return True
    return False


def compare_watch_phase(h_row: dict, c_row: dict, n_row: dict) -> bool:
    for ref in (c_row, n_row):
        if h_row["has_errors"] == ref["has_errors"] and h_row["emitted"] == ref["emitted"]:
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

    for case in matrix_cases():
        case_id = case["id"]
        is_json = case["is_json"]
        by_step: dict[int, dict[str, dict]] = {}
        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g25-{case['name']}-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                for step_idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        apply_edits(work_dir, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=work_dir,
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    norm_out = normalize_output(proc.stdout, work_dir)
                    norm_err = normalize_output(proc.stderr, work_dir)
                    parsed_json = None
                    if is_json and proc.returncode == 0:
                        try:
                            parsed_json = json.loads(norm_out)
                        except json.JSONDecodeError:
                            parsed_json = None
                    emitted = collect_emitted(work_dir)
                    row = {
                        "case": case_id,
                        "group": case["group"],
                        "step": step_idx,
                        "engine": eng_name,
                        "args": step["args"],
                        "exit": proc.returncode,
                        "normalized_stdout": norm_out,
                        "parsed_json": parsed_json,
                        "normalized_stderr": norm_err,
                        "emitted": emitted,
                    }
                    observations.append(row)
                    by_step.setdefault(step_idx, {})[eng_name] = row

        for step_idx, step_rows in sorted(by_step.items()):
            c_row = step_rows["classic"]
            n_row = step_rows["native"]
            key = f"{case_id}#{step_idx}"
            if args.controls_only:
                same_exit = c_row["exit"] == n_row["exit"]
                same_err = c_row["normalized_stderr"] == n_row["normalized_stderr"]
                same_out = (
                    (c_row["parsed_json"] == n_row["parsed_json"])
                    if is_json
                    else (c_row["normalized_stdout"] == n_row["normalized_stdout"] and c_row["emitted"] == n_row["emitted"])
                )
                controls.setdefault("matrix", {})[key] = {
                    "classic_exit": c_row["exit"],
                    "native_exit": n_row["exit"],
                    "sdk_agrees_exactly": same_exit and same_err and same_out,
                }
            else:
                h_row = step_rows["home"]
                if not compare_step(h_row, c_row, n_row, is_json):
                    failures.append({
                        "case": case_id,
                        "step": step_idx,
                        "home": {
                            "exit": h_row["exit"],
                            "stdout": h_row["normalized_stdout"],
                            "stderr": h_row["normalized_stderr"],
                            "emitted": h_row["emitted"],
                            "parsed_json": h_row["parsed_json"],
                        },
                        "classic": {
                            "exit": c_row["exit"],
                            "stdout": c_row["normalized_stdout"],
                            "stderr": c_row["normalized_stderr"],
                            "emitted": c_row["emitted"],
                            "parsed_json": c_row["parsed_json"],
                        },
                        "native": {
                            "exit": n_row["exit"],
                            "stdout": n_row["normalized_stdout"],
                            "stderr": n_row["normalized_stderr"],
                            "emitted": n_row["emitted"],
                            "parsed_json": n_row["parsed_json"],
                        },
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
    print(f"rewrite-ext matrix: {len(observations)} observations, {len(failures)} failures")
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
            with tempfile.TemporaryDirectory(prefix=f"g25-w-{eng_name}-") as td:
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
                        emitted = collect_emitted(work_dir)
                        row = {
                            "case": case_id,
                            "phase": phase["name"],
                            "engine": eng_name,
                            "args": case["args"],
                            "normalized_stdout": norm_out,
                            "has_errors": has_errors,
                            "emitted": emitted,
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
                    "sdk_agrees_exactly": (
                        c_row["has_errors"] == n_row["has_errors"]
                        and c_row["emitted"] == n_row["emitted"]
                    ),
                }
            else:
                h_row = prows["home"]
                if not compare_watch_phase(h_row, c_row, n_row):
                    failures.append({
                        "case": case_id,
                        "phase": pname,
                        "home": {"has_errors": h_row["has_errors"], "emitted": h_row["emitted"], "stdout": h_row["normalized_stdout"]},
                        "classic": {"has_errors": c_row["has_errors"], "emitted": c_row["emitted"]},
                        "native": {"has_errors": n_row["has_errors"], "emitted": n_row["emitted"]},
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
    print(f"rewrite-ext watch: {len(observations)} observations, {len(failures)} failures")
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
