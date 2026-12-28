#!/usr/bin/env python3
"""Goal 56 differential matrix and watch runner for file-specification glob diagnostics (TS5010/TS5065/TS18002/TS18003/TS6053/TS18051) and emit layout (declarationDir/emitDeclarationOnly/listEmittedFiles)."""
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

CONTROL = Path(__file__).with_name("test-ts-filespec-emit-layout-controls.json")
WATCH_TS_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\s*-\s*", re.MULTILINE)
BUILD_TS_RE = re.compile(r"^\[\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\]\s*", re.MULTILINE)
ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")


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
    s = ANSI_RE.sub("", text).replace("\r\n", "\n")
    wd = str(work_dir.resolve())
    real_wd = os.path.realpath(wd)
    for prefix in sorted({wd, real_wd}, key=len, reverse=True):
        s = s.replace(prefix + "/", "<ROOT>/").replace(prefix, "<ROOT>")
    s = WATCH_TS_RE.sub("", s)
    s = BUILD_TS_RE.sub("", s)
    return s.replace("\x1bc", "")


def extract_diagnostics(norm_text: str) -> list[str]:
    lines = norm_text.splitlines()
    out: list[str] = []
    i = 0
    while i < len(lines):
        ln = lines[i]
        if ": error TS" in ln or " - error TS" in ln or ln.startswith("error TS"):
            entry = ln
            while i + 1 < len(lines) and lines[i + 1].startswith("  ") and not lines[i + 1].lstrip().startswith("~"):
                i += 1
                entry += "\n" + lines[i]
            out.append(entry)
        i += 1
    return out


def extract_tsfiles(norm_text: str) -> list[str]:
    return sorted(ln.strip() for ln in norm_text.splitlines() if ln.startswith("TSFILE: "))


def collect_emitted_contents(work_dir: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.endswith((".js", ".mjs", ".cjs", ".d.ts", ".d.mts", ".d.cts", ".d.ts.map", ".js.map")) and (
            rel.startswith(("dist/", "out_types/", "types/")) or "/dist/" in rel or "/types/" in rel
        ):
            out[rel] = p.read_text(encoding="utf-8").replace("\r\n", "\n")
    return out


def normalize_emitted(emitted: dict[str, str]) -> dict[str, str]:
    result: dict[str, str] = {}
    for k, v in emitted.items():
        if k.endswith(".map"):
            obj = json.loads(v)
            result[k] = json.dumps({
                "version": obj.get("version"),
                "file": obj.get("file"),
                "sources": obj.get("sources"),
            }, sort_keys=True)
        else:
            result[k] = re.sub(r";\s+", ";", re.sub(r"\{\s+\}", "{}", re.sub(r"\s+", " ", v))).strip()
    return result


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
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        co.update(extra)
    return co


def matrix_cases() -> list[dict]:
    return [
        # 1. TS5010 trailing recursive wildcard: solely invalid -> [TS18003, located TS5010]; mixed -> only located TS5010
        {
            "id": "filespec/ts5010-trailing-globstar-and-ts18003",
            "name": "fs-ts5010",
            "files": {
                "tsconfig.json": jdump({
                    "compilerOptions": {"noEmit": True},
                    "include": ["src/**"],
                }),
                "src/a.ts": "export const a: number = 1;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {
                    "args": ["-p", "tsconfig.json"],
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": {"noEmit": True},
                            "include": ["src/**/*", "bad/**"],
                        }),
                    },
                },
            ],
        },
        # 2. TS5065 parent dir after recursive wildcard in include ([TS18003, located TS5065]) and exclude (located TS5065)
        {
            "id": "filespec/ts5065-dotdot-after-globstar-include-and-exclude",
            "name": "fs-ts5065",
            "files": {
                "tsconfig.json": jdump({
                    "compilerOptions": {"noEmit": True},
                    "include": ["src/**/../src/a.ts"],
                }),
                "src/a.ts": "export const a: number = 1;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {
                    "args": ["-p", "tsconfig.json"],
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": {"noEmit": True},
                            "include": ["src/**/*"],
                            "exclude": ["src/**/../other"],
                        }),
                    },
                },
            ],
        },
        # 3. extends inherits invalid include -> unlocated [TS5010, TS18003]
        {
            "id": "filespec/extends-inherited-invalid-include-unlocated",
            "name": "fs-ext-ts5010",
            "files": {
                "tsconfig.base.json": jdump({
                    "compilerOptions": {"noEmit": True},
                    "include": ["src/**"],
                }),
                "tsconfig.json": jdump({
                    "extends": "./tsconfig.base.json",
                }),
                "src/a.ts": "export const a: number = 1;\n",
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 4. Directory-only include + dotfile skip + ? wildcard + files overriding exclude
        {
            "id": "filespec/glob-wildcards-dotfiles-and-files-override",
            "name": "fs-wildcards",
            "files": {
                "package.json": jdump({"name": "g56-4", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co(),
                    "include": ["src"],
                }),
                "src/a.ts": "export const a: number = 1;\n",
                "src/b1.ts": "export const b1: number = 2;\n",
                "src/b12.ts": "export const b12: number = 3;\n",
                "src/.hidden.ts": "export const h: number = 'broken';\n",
                "src/sub/c.ts": "export const c: number = 4;\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": "import { a } from './dist/a.js'; import { c } from './dist/sub/c.js'; console.log(JSON.stringify({ sum: a + c }));",
                },
                {
                    "args": ["-p", "tsconfig.json"],
                    "clean_dist": True,
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co(),
                            "files": ["src/a.ts"],
                            "include": ["src/b?.ts"],
                            "exclude": ["src/a.ts"],
                        }),
                    },
                    "node_check": "import { a } from './dist/a.js'; import { b1 } from './dist/b1.js'; console.log(JSON.stringify({ sum: a + b1 }));",
                },
            ],
        },
        # 5. Default excludes ignore declarationDir + TS18002 empty files list
        {
            "id": "filespec/default-excludes-declaration-dir-and-ts18002",
            "name": "fs-decldir-18002",
            "files": {
                "package.json": jdump({"name": "g56-5", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({
                        "declaration": True,
                        "declarationDir": "out_types",
                    }),
                }),
                "src/a.ts": "export const a: number = 5;\n",
                "out_types/old.d.ts": "interface Broken { x: number } interface Broken { x: string }\n",
            },
            "steps": [
                {
                    "args": ["-p", "tsconfig.json"],
                    "node_check": "import { a } from './dist/a.js'; console.log(JSON.stringify({ a }));",
                },
                {
                    "args": ["-p", "tsconfig.json"],
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": {"noEmit": True},
                            "files": [],
                        }),
                    },
                },
            ],
        },
        # 6. Missing files entry (TS6053 with inclusion reason) & empty extends (TS18051)
        {
            "id": "filespec/missing-files-ts6053-and-empty-extends-ts18051",
            "name": "fs-6053-18051",
            "files": {
                "tsconfig.json": jdump({
                    "compilerOptions": {"noEmit": True},
                    "files": ["src/missing.ts"],
                }),
                "src/a.ts": "export const a: number = 1;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"]},
                {
                    "args": ["-p", "tsconfig.json"],
                    "edits": {
                        "tsconfig.json": jdump({
                            "extends": "",
                            "compilerOptions": {"noEmit": True},
                            "include": ["src/**/*"],
                        }),
                    },
                },
            ],
        },
        # 7. emitDeclarationOnly + declarationDir + declarationMap + listEmittedFiles
        {
            "id": "emit_layout/declaration-dir-emit-decl-only-and-maps",
            "name": "el-declonly",
            "files": {
                "package.json": jdump({"name": "g56-7", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({
                        "outDir": "dist/js",
                        "declaration": True,
                        "declarationDir": "dist/types",
                        "declarationMap": True,
                        "emitDeclarationOnly": True,
                        "listEmittedFiles": True,
                    }),
                    "include": ["src/**/*"],
                }),
                "src/sub/util.ts": "export const u: number = 1;\n",
                "src/index.ts": "import { u } from './sub/util.js';\nexport const v: number = u + 1;\n",
            },
            "steps": [
                {"args": ["-p", "tsconfig.json"], "check_tsfiles": True},
            ],
        },
        # 8. CLI --declaration --declarationDir --sourceMap --listEmittedFiles + --noEmitOnError blocking TSFILE
        {
            "id": "emit_layout/cli-declaration-dir-list-emitted-and-no-emit-on-error",
            "name": "el-cli",
            "files": {
                "package.json": jdump({"name": "g56-8", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"outDir": "dist/js"}),
                    "include": ["src/**/*"],
                }),
                "src/a.ts": "export const a: number = 9;\n",
            },
            "steps": [
                {
                    "args": [
                        "-p", "tsconfig.json",
                        "--declaration",
                        "--declarationDir", "dist/types",
                        "--sourceMap",
                        "--listEmittedFiles",
                    ],
                    "check_tsfiles": True,
                    "node_check": "import { a } from './dist/js/a.js'; console.log(JSON.stringify({ a }));",
                },
                {
                    "args": ["-p", "tsconfig.json", "--noEmitOnError", "--listEmittedFiles"],
                    "clean_dist": True,
                    "edits": {
                        "src/a.ts": "export const a: number = 'bad';\n",
                    },
                    "check_tsfiles": True,
                },
            ],
        },
        # 9. Positional CLI --listEmittedFiles --outDir dist src/a.ts (no tsconfig.json)
        {
            "id": "emit_layout/positional-cli-list-emitted-files",
            "name": "el-pos",
            "files": {
                "package.json": jdump({"name": "g56-9", "type": "module"}),
                "src/a.ts": "export const a: number = 12;\n",
            },
            "steps": [
                {
                    "args": ["--listEmittedFiles", "--module", "ESNext", "--outDir", "dist", "src/a.ts"],
                    "check_tsfiles": True,
                    "node_check": "import { a } from './dist/a.js'; console.log(JSON.stringify({ a }));",
                },
            ],
        },
        # 10. declarationDir without declaration/composite reports anchored TS5069
        {
            "id": "emit_layout/ts5069-declaration-dir-without-declaration",
            "name": "el-5069",
            "files": {
                "tsconfig.json": jdump({
                    "compilerOptions": {
                        "declarationDir": "types",
                        "noEmit": True,
                    },
                    "include": ["src/**/*"],
                }),
                "src/a.ts": "export const a: number = 1;\n",
            },
            "steps": [{"args": ["-p", "tsconfig.json"]}],
        },
        # 11. -b composite solution with declarationDir + listEmittedFiles (initial emit + clean up-to-date second run)
        {
            "id": "build/composite-solution-declaration-dir-and-list-emitted-files",
            "name": "el-build",
            "files": {
                "package.json": jdump({"name": "g56-11", "type": "module"}),
                "tsconfig.json": jdump({
                    "files": [],
                    "references": [{"path": "./lib"}, {"path": "./app"}],
                }),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "composite": True,
                        "declaration": True,
                        "declarationDir": "dist/types",
                        "rootDir": "src",
                        "outDir": "dist",
                        "listEmittedFiles": True,
                    },
                    "include": ["src/**/*"],
                }),
                "lib/src/lib.ts": "export const base: number = 17;\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "composite": True,
                        "declaration": True,
                        "rootDir": "src",
                        "outDir": "dist",
                        "listEmittedFiles": True,
                    },
                    "include": ["src/**/*"],
                    "references": [{"path": "../lib"}],
                }),
                "app/src/main.ts": "import { base } from '../../lib/src/lib.js';\nexport const total: number = base + 3;\n",
            },
            "steps": [
                {
                    "args": ["-b"],
                    "check_tsfiles": True,
                },
                {
                    "args": ["-b"],
                    "check_tsfiles": True,
                },
            ],
        },
    ]


def watch_cases() -> list[dict]:
    return [
        # 1. Watch recovery from TS5010 + TS18003 invalid include to valid include
        {
            "id": "watch/ts5010-invalid-include-recovery",
            "args": ["-p", "tsconfig.json", "--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w56-1", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({"noEmitOnError": True}),
                    "include": ["src/**"],
                }),
                "src/main.ts": "export const ok: number = 1;\n",
            },
            "phases": [
                {"name": "initial_ts5010_ts18003", "edits": None, "node_check": None},
                {
                    "name": "fix_include_glob",
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({"noEmitOnError": True}),
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": "import { ok } from './dist/main.js'; console.log(JSON.stringify({ ok }));",
                },
            ],
        },
        # 2. Watch recovery from TS5065 invalid exclude + emit into declarationDir
        {
            "id": "watch/ts5065-exclude-recovery-and-declaration-dir",
            "args": ["-p", "tsconfig.json", "--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w56-2", "type": "module"}),
                "tsconfig.json": jdump({
                    "compilerOptions": base_co({
                        "outDir": "dist/js",
                        "declaration": True,
                        "declarationDir": "dist/types",
                        "noEmitOnError": True,
                    }),
                    "include": ["src/**/*"],
                    "exclude": ["src/**/../other"],
                }),
                "src/main.ts": "export const val: number = 2;\n",
                "src/skip.ts": "export const skipped: number = 99;\n",
            },
            "phases": [
                {"name": "initial_ts5065", "edits": None, "node_check": None},
                {
                    "name": "fix_exclude_clean",
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({
                                "outDir": "dist/js",
                                "declaration": True,
                                "declarationDir": "dist/types",
                                "noEmitOnError": True,
                            }),
                            "include": ["src/**/*"],
                            "exclude": ["src/skip.ts"],
                        }),
                    },
                    "node_check": "import { val } from './dist/js/main.js'; console.log(JSON.stringify({ val }));",
                },
            ],
        },
        # 3. -b --watch composite solution recovery from invalid include TS5010 + TS18003
        {
            "id": "watch/build-solution-invalid-include-recovery",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w56-3", "type": "module"}),
                "tsconfig.json": jdump({
                    "files": [],
                    "references": [{"path": "./lib"}, {"path": "./app"}],
                }),
                "lib/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "composite": True,
                        "declaration": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**"],
                }),
                "lib/src/lib.ts": "export const base: number = 11;\n",
                "app/tsconfig.json": jdump({
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "ESNext",
                        "moduleResolution": "bundler",
                        "strict": True,
                        "composite": True,
                        "declaration": True,
                        "rootDir": "src",
                        "outDir": "dist",
                    },
                    "include": ["src/**/*"],
                    "references": [{"path": "../lib"}],
                }),
                "app/src/main.ts": "import { base } from '../../lib/dist/lib.js';\nexport const out: number = base + 4;\n",
            },
            "phases": [
                {"name": "initial_lib_ts5010", "edits": None, "node_check": None},
                {
                    "name": "fix_lib_include",
                    "edits": {
                        "lib/tsconfig.json": jdump({
                            "compilerOptions": {
                                "target": "ES2022",
                                "module": "ESNext",
                                "moduleResolution": "bundler",
                                "strict": True,
                                "composite": True,
                                "declaration": True,
                                "rootDir": "src",
                                "outDir": "dist",
                            },
                            "include": ["src/**/*"],
                        }),
                    },
                    "node_check": "import { out } from './app/dist/main.js'; console.log(JSON.stringify({ out }));",
                },
            ],
        },
    ]


def wait_for_settled_watch_cycle(proc: subprocess.Popen, timeout: float = 25.0, quiet_s: float = 0.65) -> str:
    assert proc.stdout is not None
    fd = proc.stdout.fileno()
    os.set_blocking(fd, False)
    deadline = time.monotonic() + timeout
    buf = ""
    last_activity: float | None = None
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.08)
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g56-{name}-{case['name']}-"))
            try:
                write_fixture(work_dir, case["files"])
                for idx, step in enumerate(case["steps"]):
                    if step.get("clean_dist"):
                        shutil.rmtree(work_dir / "dist", ignore_errors=True)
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
                    tsfiles = extract_tsfiles(combined) if step.get("check_tsfiles") else None
                    emitted = collect_emitted_contents(work_dir)
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "tsfiles": tsfiles,
                        "emitted": emitted,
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
                    "classic_tsfiles": c["tsfiles"],
                    "native_tsfiles": n["tsfiles"],
                    "classic_emitted": c["emitted"],
                    "native_emitted": n["emitted"],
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
                if step.get("check_tsfiles"):
                    if h["tsfiles"] != c["tsfiles"] and h["tsfiles"] != n["tsfiles"]:
                        reasons.append(f"tsfiles mismatch: home={h['tsfiles']} classic={c['tsfiles']} native={n['tsfiles']}")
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
        "mode": "matrix",
        "controls_only": args.controls_only,
        "compilers": compilers,
        "passed": len(failures) == 0,
        "observations": observations,
        "failures": failures,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"filespec-emit-layout matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g56-watch-{name}-"))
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
    print(f"filespec-emit-layout watch: {len(observations)} observations, {len(failures)} failures")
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
