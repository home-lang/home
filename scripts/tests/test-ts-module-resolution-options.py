#!/usr/bin/env python3
"""Goal 38 differential matrix and watch runner for moduleSuffixes, customConditions,
resolvePackageJsonExports, and resolvePackageJsonImports parity."""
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

CONTROL = Path(__file__).with_name("test-ts-module-resolution-options-controls.json")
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


def collect_emitted(work_dir: Path) -> list[str]:
    emitted: list[str] = []
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.startswith("node_modules/"):
            continue
        if rel.endswith((".js", ".mjs", ".cjs", ".d.ts", ".d.mts", ".d.cts", ".map", ".tsbuildinfo")):
            emitted.append(rel)
    return emitted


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


def suffix_files() -> dict[str, str]:
    return {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "src/foo.ios.ts": "export const platform: 'ios' = 'ios';\n",
        "src/foo.native.ts": "export const platform: 'native' = 'native';\n",
        "src/foo.android.ts": "export const platform: 'android' = 'android';\n",
        "src/foo.ts": "export const platform: 'web' = 'web';\n",
        "src/bar.native.ts": "export const kind: 'native-bar' = 'native-bar';\n",
        "src/bar.ts": "export const kind: 'base-bar' = 'base-bar';\n",
        "src/baz.ts": "export const shared: number = 42;\n",
    }


def exports_imports_files() -> dict[str, str]:
    return {
        "package.json": json.dumps({
            "name": "app",
            "type": "module",
            "imports": {
                "#env": {
                    "my-custom": "./src/env-custom.ts",
                    "default": "./src/env-default.ts",
                }
            },
        }, indent=2) + "\n",
        "node_modules/pkg/package.json": json.dumps({
            "name": "pkg",
            "type": "module",
            "main": "./legacy.js",
            "types": "./legacy.d.ts",
            "exports": {
                ".": {
                    "my-custom": {
                        "types": "./custom.d.ts",
                        "default": "./custom.js",
                    },
                    "import": {
                        "types": "./import.d.ts",
                        "default": "./import.js",
                    },
                    "default": {
                        "types": "./default.d.ts",
                        "default": "./default.js",
                    },
                }
            },
        }, indent=2) + "\n",
        "node_modules/pkg/custom.d.ts": "export declare const tag: 'custom-pkg';\n",
        "node_modules/pkg/custom.js": "export const tag = 'custom-pkg';\n",
        "node_modules/pkg/import.d.ts": "export declare const tag: 'import-pkg';\n",
        "node_modules/pkg/import.js": "export const tag = 'import-pkg';\n",
        "node_modules/pkg/default.d.ts": "export declare const tag: 'default-pkg';\n",
        "node_modules/pkg/default.js": "export const tag = 'default-pkg';\n",
        "node_modules/pkg/legacy.d.ts": "export declare const tag: 'legacy-pkg';\n",
        "node_modules/pkg/legacy.js": "export const tag = 'legacy-pkg';\n",
        "node_modules/pkg/internal.d.ts": "export declare const secret: number;\n",
        "node_modules/pkg/internal.js": "export const secret = 99;\n",
        "src/env-custom.ts": "export const env: 'custom-env' = 'custom-env';\n",
        "src/env-default.ts": "export const env: 'default-env' = 'default-env';\n",
    }


def solution_files() -> dict[str, str]:
    return {
        "package.json": json.dumps({"name": "sol", "type": "module"}) + "\n",
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "node_modules/pkg/package.json": json.dumps({
            "name": "pkg",
            "exports": {
                ".": {
                    "my-custom": "./custom.d.ts",
                    "default": "./default.d.ts",
                }
            },
        }, indent=2) + "\n",
        "node_modules/pkg/custom.d.ts": "export declare const flavor: 'custom';\n",
        "node_modules/pkg/default.d.ts": "export declare const flavor: 'default';\n",
        "lib/tsconfig.json": cfg({
            "composite": True,
            "declaration": True,
            "moduleSuffixes": [".ios", ""],
            "customConditions": ["my-custom"],
        }, ["src/**/*"]),
        "lib/src/plat.ios.ts": "export const plat: 'ios' = 'ios';\n",
        "lib/src/plat.ts": "export const plat: 'web' = 'web';\n",
        "lib/src/index.ts": (
            "import { plat } from './plat';\n"
            "import type { flavor } from 'pkg';\n"
            "export const info: { plat: 'ios'; flavor: typeof flavor } = { plat, flavor: 'custom' };\n"
        ),
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
                "customConditions": ["my-custom"],
            },
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/main.ts": (
            "import { info } from '../../lib/dist/index.js';\n"
            "export const out: 'ios' = info.plat;\n"
            "export const flv: 'custom' = info.flavor;\n"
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

    # 1. moduleSuffixes priority order + empty fallback + emit + Node check
    add("suffixes", "priority-and-fallback", [{
        "args": [],
        "node_check": (
            "const f = await import('./dist/foo.ios.js');"
            "const b = await import('./dist/bar.native.js');"
            "const z = await import('./dist/baz.js');"
            "console.log(JSON.stringify({ platform: f.platform, kind: b.kind, shared: z.shared }));"
        ),
    }], {
        **suffix_files(),
        "tsconfig.json": cfg({"moduleSuffixes": [".ios", ".native", ""]}, ["src/index.ts"]),
        "src/index.ts": (
            "import { platform } from './foo';\n"
            "import { kind } from './bar';\n"
            "import { shared } from './baz';\n"
            "export const p: 'ios' = platform;\n"
            "export const k: 'native-bar' = kind;\n"
            "export const s: number = shared;\n"
        ),
    })

    # 2. moduleSuffixes without "" fallback -> unsuffixed bar.ts fails TS2307
    add("suffixes", "no-empty-fallback-ts2307", [{
        "args": ["--noEmit"],
    }], {
        **suffix_files(),
        "tsconfig.json": cfg({"moduleSuffixes": [".ios"]}, ["src/index.ts"]),
        "src/index.ts": (
            "import { platform } from './foo';\n"
            "import { shared } from './baz';\n"
            "export const p: 'ios' = platform;\n"
            "export const s: number = shared;\n"
        ),
    })

    # 3. moduleSuffixes extension-before-suffix precedence: foo.ts beats foo.ios.d.ts (matches both SDKs)
    add("suffixes", "ext-before-suffix-precedence", [{
        "args": ["--noEmit"],
    }], {
        "tsconfig.json": cfg({"moduleSuffixes": [".ios", ""]}, ["src/index.ts"]),
        "src/foo.ios.d.ts": "export declare const platform: 'ios-dts';\n",
        "src/foo.ts": "export const platform: 'web-ts' = 'web-ts';\n",
        "src/index.ts": "import { platform } from './foo';\nexport const p: 'web-ts' = platform;\n",
    })

    # 4. CLI --moduleSuffixes overrides tsconfig + --showConfig
    add("suffixes", "cli-override-and-showconfig", [
        {
            "args": ["--moduleSuffixes", ".ios,.native,", "--showConfig"],
            "show_config_keys": ["moduleSuffixes"],
        },
        {
            "args": ["--moduleSuffixes", ".ios,.native,", "--noEmit"],
        },
    ], {
        **suffix_files(),
        "tsconfig.json": cfg({"moduleSuffixes": [".android", ""]}, ["src/index.ts"]),
        "src/index.ts": (
            "import { platform } from './foo';\n"
            "import { shared } from './baz';\n"
            "export const p: 'ios' = platform;\n"
            "export const s: number = shared;\n"
        ),
    })

    # 5. customConditions resolves both package.json exports AND #imports
    add("conditions", "exports-and-imports", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/env-custom.js');"
            "console.log(JSON.stringify({ env: m.env }));"
        ),
    }], {
        **exports_imports_files(),
        "tsconfig.json": cfg({"customConditions": ["my-custom"]}, ["src/index.ts"]),
        "src/index.ts": (
            "import { tag } from 'pkg';\n"
            "import { env } from '#env';\n"
            "export const a: 'custom-pkg' = tag;\n"
            "export const b: 'custom-env' = env;\n"
        ),
    })

    # 6. CLI --customConditions + --traceResolution + --showConfig
    add("conditions", "cli-override-and-trace", [
        {
            "args": ["--customConditions", "my-custom", "--showConfig"],
            "show_config_keys": ["customConditions"],
        },
        {
            "args": ["--customConditions", "my-custom", "--traceResolution", "--noEmit"],
            "trace_contains": ["'my-custom'"],
        },
    ], {
        **exports_imports_files(),
        "tsconfig.json": cfg({}, ["src/index.ts"]),
        "src/index.ts": (
            "import { tag } from 'pkg';\n"
            "import { env } from '#env';\n"
            "export const a: 'custom-pkg' = tag;\n"
            "export const b: 'custom-env' = env;\n"
        ),
    })

    # 7. package.json key-order precedence: earlier matching condition wins
    add("conditions", "package-json-key-order", [{
        "args": ["--noEmit"],
    }], {
        "package.json": json.dumps({"name": "app", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"customConditions": ["my-custom"]}, ["src/index.ts"]),
        "node_modules/pkg-a/package.json": json.dumps({
            "name": "pkg-a",
            "exports": {".": {"my-custom": "./a-custom.d.ts", "import": "./a-import.d.ts"}},
        }) + "\n",
        "node_modules/pkg-a/a-custom.d.ts": "export declare const a: 'a-custom';\n",
        "node_modules/pkg-a/a-import.d.ts": "export declare const a: 'a-import';\n",
        "node_modules/pkg-b/package.json": json.dumps({
            "name": "pkg-b",
            "exports": {".": {"import": "./b-import.d.ts", "my-custom": "./b-custom.d.ts"}},
        }) + "\n",
        "node_modules/pkg-b/b-custom.d.ts": "export declare const b: 'b-custom';\n",
        "node_modules/pkg-b/b-import.d.ts": "export declare const b: 'b-import';\n",
        "src/index.ts": (
            "import { a } from 'pkg-a';\n"
            "import { b } from 'pkg-b';\n"
            "export const va: 'a-custom' = a;\n"
            "export const vb: 'b-import' = b;\n"
        ),
    })

    # 8. resolvePackageJsonExports: false bypasses exports (resolves types + internal subpath), #imports still works
    add("exports", "disable-exports-false", [{
        "args": ["--noEmit"],
    }], {
        **exports_imports_files(),
        "tsconfig.json": cfg({"resolvePackageJsonExports": False}, ["src/index.ts"]),
        "src/index.ts": (
            "import { tag } from 'pkg';\n"
            "import { secret } from 'pkg/internal';\n"
            "import { env } from '#env';\n"
            "export const t: 'legacy-pkg' = tag;\n"
            "export const s: number = secret;\n"
            "export const e: 'default-env' = env;\n"
        ),
    })

    # 9. CLI --resolvePackageJsonExports false overrides tsconfig + --showConfig
    add("exports", "cli-disable-exports", [
        {
            "args": ["--resolvePackageJsonExports", "false", "--showConfig"],
            "show_config_keys": ["resolvePackageJsonExports"],
        },
        {
            "args": ["--resolvePackageJsonExports", "false", "--noEmit"],
        },
    ], {
        **exports_imports_files(),
        "tsconfig.json": cfg({"resolvePackageJsonExports": True}, ["src/index.ts"]),
        "src/index.ts": (
            "import { tag } from 'pkg';\n"
            "import { secret } from 'pkg/internal';\n"
            "export const t: 'legacy-pkg' = tag;\n"
            "export const s: number = secret;\n"
        ),
    })

    # 10. resolvePackageJsonImports: false rejects #env (TS2307), while pkg exports still resolves
    add("imports", "disable-imports-false", [{
        "args": ["--noEmit"],
    }], {
        **exports_imports_files(),
        "tsconfig.json": cfg({"resolvePackageJsonImports": False}, ["src/index.ts"]),
        "src/index.ts": (
            "import { tag } from 'pkg';\n"
            "import { env } from '#env';\n"
            "export const t: 'import-pkg' = tag;\n"
            "export const e = env;\n"
        ),
    })

    # 11. CLI --resolvePackageJsonImports false overrides tsconfig + --showConfig
    add("imports", "cli-disable-imports", [
        {
            "args": ["--resolvePackageJsonImports", "false", "--showConfig"],
            "show_config_keys": ["resolvePackageJsonImports"],
        },
        {
            "args": ["--resolvePackageJsonImports", "false", "--noEmit"],
        },
    ], {
        **exports_imports_files(),
        "tsconfig.json": cfg({"resolvePackageJsonImports": True}, ["src/index.ts"]),
        "src/index.ts": "import { env } from '#env';\nexport const e = env;\n",
    })

    # 12. Incremental cold -> change moduleSuffixes in tsconfig -> warm rebuild invalidates cleanly
    add("incremental", "suffixes-change-invalidates", [
        {
            "args": [],
        },
        {
            "args": [],
            "edits": {
                "tsconfig.json": cfg({"incremental": True, "moduleSuffixes": [".android", ""]}, ["src/index.ts"]),
            },
        },
    ], {
        **suffix_files(),
        "tsconfig.json": cfg({"incremental": True, "moduleSuffixes": [".ios", ""]}, ["src/index.ts"]),
        "src/index.ts": "import { platform } from './foo';\nexport const p: 'ios' = platform;\n",
    })

    # 13. Solution -b composite with moduleSuffixes + customConditions (cold + --force)
    add("build", "solution-suffixes-and-conditions", [
        {"args": ["-b"]},
        {"args": ["-b", "--force"]},
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/tsconfig-switch-module-suffixes",
            "args": ["--watch", "--preserveWatchOutput", "--noEmit"],
            "files": {
                **suffix_files(),
                "tsconfig.json": cfg({"moduleSuffixes": [".ios", ""]}, ["src/index.ts"]),
                "src/index.ts": "import { platform } from './foo';\nexport const p: 'ios' = platform;\n",
            },
            "phases": [
                {"name": "initial_ios", "edits": None},
                {
                    "name": "switch_android_error",
                    "edits": {"tsconfig.json": cfg({"moduleSuffixes": [".android", ""]}, ["src/index.ts"])},
                },
                {
                    "name": "recover_android_type",
                    "edits": {"src/index.ts": "import { platform } from './foo';\nexport const p: 'android' = platform;\n"},
                },
            ],
        },
        {
            "id": "watch/tsconfig-toggle-custom-conditions",
            "args": ["--watch", "--preserveWatchOutput", "--noEmit"],
            "files": {
                **exports_imports_files(),
                "tsconfig.json": cfg({"customConditions": ["my-custom"]}, ["src/index.ts"]),
                "src/index.ts": (
                    "import { tag } from 'pkg';\n"
                    "import { env } from '#env';\n"
                    "export const a: 'custom-pkg' = tag;\n"
                    "export const b: 'custom-env' = env;\n"
                ),
            },
            "phases": [
                {"name": "initial_custom", "edits": None},
                {
                    "name": "remove_custom_error",
                    "edits": {"tsconfig.json": cfg({}, ["src/index.ts"])},
                },
                {
                    "name": "restore_custom_clean",
                    "edits": {"tsconfig.json": cfg({"customConditions": ["my-custom"]}, ["src/index.ts"])},
                },
            ],
        },
        {
            "id": "watch/tsconfig-toggle-package-json-imports",
            "args": ["--watch", "--preserveWatchOutput", "--noEmit"],
            "files": {
                **exports_imports_files(),
                "tsconfig.json": cfg({"resolvePackageJsonImports": True}, ["src/index.ts"]),
                "src/index.ts": "import { env } from '#env';\nexport const b: 'default-env' = env;\n",
            },
            "phases": [
                {"name": "initial_enabled", "edits": None},
                {
                    "name": "disable_imports_ts2307",
                    "edits": {"tsconfig.json": cfg({"resolvePackageJsonImports": False}, ["src/index.ts"])},
                },
                {
                    "name": "reenable_imports_clean",
                    "edits": {"tsconfig.json": cfg({"resolvePackageJsonImports": True}, ["src/index.ts"])},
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
    """Extract diagnostics from the last watch compilation cycle (handles TSgo multi-cycle bursts)."""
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g38-{name}-{case['name']}-"))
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
                    emitted = collect_emitted(work_dir)
                    show_cfg_subset = None
                    if step.get("show_config_keys") and proc.returncode == 0:
                        parsed = json.loads(proc.stdout).get("compilerOptions", {})
                        show_cfg_subset = {k: parsed.get(k) for k in step["show_config_keys"]}
                    trace_hits = None
                    if step.get("trace_contains"):
                        trace_hits = {needle: (needle in combined) for needle in step["trace_contains"]}
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "emitted": emitted,
                        "show_config_subset": show_cfg_subset,
                        "trace_hits": trace_hits,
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
                    "classic_trace_hits": c["trace_hits"],
                    "native_trace_hits": n["trace_hits"],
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
                if h["emitted"] != c["emitted"] and h["emitted"] != n["emitted"]:
                    reasons.append(f"emitted mismatch: home={h['emitted']} classic={c['emitted']} native={n['emitted']}")
                if step.get("show_config_keys"):
                    if h["show_config_subset"] != c["show_config_subset"] and h["show_config_subset"] != n["show_config_subset"]:
                        reasons.append(
                            f"showConfig mismatch: home={h['show_config_subset']} classic={c['show_config_subset']} native={n['show_config_subset']}"
                        )
                if step.get("trace_contains"):
                    if h["trace_hits"] != c["trace_hits"] and h["trace_hits"] != n["trace_hits"]:
                        reasons.append(f"trace_hits mismatch: home={h['trace_hits']} classic={c['trace_hits']} native={n['trace_hits']}")
                    if not all(h["trace_hits"].values()):
                        reasons.append(f"trace missing expected substring: {h['trace_hits']}")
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
    print(f"module-resolution-options matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g38-watch-{name}-"))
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
                    obs = {
                        "case": case["id"],
                        "phase": phase["name"],
                        "engine": name,
                        "watched_ready": "Watching for file changes." in norm,
                        "diagnostics": diags,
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
                }
            else:
                h = per_engine_phases["home"][idx]
                reasons: list[str] = []
                if not h["watched_ready"]:
                    reasons.append("watch did not reach ready state")
                if h["diagnostics"] != c["diagnostics"] and h["diagnostics"] != n["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h['diagnostics']} classic={c['diagnostics']} native={n['diagnostics']}")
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
    print(f"module-resolution-options watch: {len(observations)} observations, {len(failures)} failures")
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
