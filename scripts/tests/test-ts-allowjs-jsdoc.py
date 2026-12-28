#!/usr/bin/env python3
"""Goal 46 differential matrix and watch runner for allowJs/checkJs JSDoc @typedef/@param/@returns/@type and .js -> .d.ts emission parity."""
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

CONTROL = Path(__file__).with_name("test-ts-allowjs-jsdoc-controls.json")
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


def collect_emitted_contents(work_dir: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.endswith((".js", ".mjs", ".cjs", ".d.ts", ".d.mts", ".d.cts")) and (
            rel.startswith("dist/") or "/dist/" in rel
        ):
            out[rel] = p.read_text(encoding="utf-8").replace("\r\n", "\n")
    return out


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
        "moduleResolution": "Bundler",
        "strict": True,
        "allowJs": True,
        "checkJs": True,
        "declaration": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        for k, v in extra.items():
            if v is None:
                co.pop(k, None)
            else:
                co[k] = v
    return co


def solution_files() -> dict[str, str]:
    return {
        "package.json": jdump({"name": "sol-js", "type": "module"}),
        "tsconfig.json": jdump({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }),
        "lib/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True}),
            "include": ["src/**/*"],
        }),
        "lib/src/lib.js": (
            "/** @typedef {{ id: number, name: string }} User */\n"
            "/** @param {User} u\n"
            " * @returns {string} */\n"
            "export function fmt(u) { return u.name + ':' + u.id; }\n"
        ),
        "app/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "allowJs": False, "checkJs": False}),
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }),
        "app/src/main.ts": (
            "import { fmt, type User } from '../../lib/dist/lib.js';\n"
            "export const sample: User = { id: 42, name: 'home' };\n"
            "export const label: string = fmt(sample);\n"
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

    # 1. @typedef inline object + @param + @returns valid + .d.ts + live Node check
    add("typedef", "object-param-and-returns-valid", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/app.js');"
            "console.log(JSON.stringify({ ok: m.ok }));"
        ),
    }], {
        "package.json": jdump({"name": "p1", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/lib.js": (
            "/** @typedef {{ id: number, name: string }} User */\n"
            "/** @param {User} u\n"
            " * @returns {string} */\n"
            "export function fmt(u) { return u.name + u.id; }\n"
        ),
        "src/app.ts": (
            "import { fmt } from './lib.js';\n"
            "export const ok: string = fmt({ id: 42, name: 'u' });\n"
        ),
    })

    # 2. @typedef inline object catches TS2322 across .js -> .ts
    add("typedef", "object-param-type-error", [{
        "args": [],
    }], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/lib.js": (
            "/** @typedef {{ id: number, name: string }} User */\n"
            "/** @param {User} u\n"
            " * @returns {string} */\n"
            "export function fmt(u) { return u.name + u.id; }\n"
        ),
        "src/app.ts": (
            "import { fmt } from './lib.js';\n"
            "export const ok: string = fmt({ id: 1, name: 'a' });\n"
            "export const bad: string = fmt({ id: 'oops', name: 'a' });\n"
        ),
    })

    # 3. @typedef with @property tags (required + optional) catches TS2322 + exact .d.ts
    add("typedef", "property-tags-valid-and-error", [{
        "args": [],
    }], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/lib.js": (
            "/**\n"
            " * @typedef {object} Point\n"
            " * @property {number} x\n"
            " * @property {number} y\n"
            " */\n"
            "/** @param {Point} p\n"
            " * @returns {number} */\n"
            "export function mag(p) { return p.x + p.y; }\n"
        ),
        "src/app.ts": (
            "import { mag } from './lib.js';\n"
            "export const ok = mag({ x: 1, y: 2 });\n"
            "export const bad = mag({ x: 'no', y: 2 });\n"
        ),
    })

    # 4. @typedef union exported as type + imported via `import { isOk, type Status }`
    add("typedef", "union-exported-type-import", [{
        "args": [],
    }], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/lib.js": (
            "/** @typedef {\"ok\" | \"err\"} Status */\n"
            "/** @param {Status} s\n"
            " * @returns {boolean} */\n"
            "export function isOk(s) { return s === \"ok\"; }\n"
        ),
        "src/app.ts": (
            "import { isOk, type Status } from './lib.js';\n"
            "export const a: Status = 'ok';\n"
            "export const b: boolean = isOk('nope');\n"
        ),
    })

    # 5. Re-exporting @typedef through `export * from './lib.js'` barrel + live Node check
    add("typedef", "reexport-star-from-js", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/app.js');"
            "console.log(JSON.stringify({ a: m.a, ok: m.ok }));"
        ),
    }], {
        "package.json": jdump({"name": "p5", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/lib.js": (
            "/** @typedef {\"ok\" | \"err\"} Status */\n"
            "/** @param {Status} s\n"
            " * @returns {boolean} */\n"
            "export function isOk(s) { return s === 'ok'; }\n"
        ),
        "src/barrel.js": "export * from './lib.js';\n",
        "src/app.ts": (
            "import { isOk, type Status } from './barrel.js';\n"
            "export const a: Status = 'ok';\n"
            "export const ok: boolean = isOk(a);\n"
        ),
    })

    # 6. @type on exported const in .js catches TS2322 and emits widened `: type` in .d.ts
    add("jsdoc", "type-tag-on-const-and-error", [{
        "args": [],
    }], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/lib.js": (
            "/** @type {number} */\n"
            "export const count = 42;\n"
            "/** @type {string} */\n"
            "export const bad = 99;\n"
        ),
        "src/app.ts": (
            "import { count } from './lib.js';\n"
            "export const n: number = count;\n"
        ),
    })

    # 7. @param optional [b] with default initializer b = 1 -> 0 errors + exact .d.ts + live Node check
    add("jsdoc", "optional-param-with-default", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/app.js');"
            "console.log(JSON.stringify({ x: m.x, y: m.y }));"
        ),
    }], {
        "package.json": jdump({"name": "p7", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/lib.js": (
            "/** @param {number} a\n"
            " * @param {number} [b]\n"
            " * @returns {number} */\n"
            "export function add(a, b = 1) { return a + b; }\n"
        ),
        "src/app.ts": (
            "import { add } from './lib.js';\n"
            "export const x: number = add(41);\n"
            "export const y: number = add(40, 2);\n"
        ),
    })

    # 8. allowJs: true, checkJs: false + per-file // @ts-check
    add("directives", "allowjs-without-checkjs-and-ts-check", [{
        "args": [],
    }], {
        "tsconfig.json": jdump({"compilerOptions": base_co({"checkJs": False}), "include": ["src/**/*"]}),
        "src/unchecked.js": "/** @type {number} */\nexport const x = 'ignored';\n",
        "src/checked.js": "// @ts-check\n/** @type {number} */\nexport const y = 'flagged';\n",
    })

    # 9. checkJs: true + // @ts-nocheck opt-out
    add("directives", "checkjs-with-ts-nocheck-optout", [{
        "args": [],
    }], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "src/skip.js": "// @ts-nocheck\n/** @type {number} */\nexport const x = 'ignored';\n",
        "src/active.js": "/** @type {number} */\nexport const y = 'flagged';\n",
    })

    # 10. CLI --allowJs --checkJs override + --showConfig
    add("cli", "allowjs-checkjs-override-and-showconfig", [
        {
            "args": ["--allowJs", "--checkJs", "--showConfig"],
            "show_config_keys": ["allowJs", "checkJs"],
        },
        {
            "args": ["--allowJs", "--checkJs"],
        },
    ], {
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"allowJs": None, "checkJs": None, "declaration": None}),
            "include": ["src/**/*"],
        }),
        "src/lib.js": "/** @type {number} */\nexport const x = 'oops';\n",
        "src/app.ts": "export const a: number = 1;\n",
    })

    # 11. Incremental cold build + warm @typedef edit catches TS2322 in TS consumer
    add("incremental", "jsdoc-typedef-edit-and-rebuild", [
        {
            "args": [],
            "node_check": (
                "const m = await import('./dist/app.js');"
                "console.log(JSON.stringify({ ok: m.ok }));"
            ),
        },
        {
            "args": [],
            "edits": {
                "src/lib.js": (
                    "/** @typedef {{ id: string, name: string }} User */\n"
                    "/** @param {User} u\n"
                    " * @returns {string} */\n"
                    "export function fmt(u) { return u.name + u.id; }\n"
                ),
            },
        },
    ], {
        "package.json": jdump({"name": "p11", "type": "module"}),
        "tsconfig.json": jdump({"compilerOptions": base_co({"incremental": True}), "include": ["src/**/*"]}),
        "src/lib.js": (
            "/** @typedef {{ id: number, name: string }} User */\n"
            "/** @param {User} u\n"
            " * @returns {string} */\n"
            "export function fmt(u) { return u.name + u.id; }\n"
        ),
        "src/app.ts": (
            "import { fmt } from './lib.js';\n"
            "export const ok: string = fmt({ id: 42, name: 'u' });\n"
        ),
    })

    # 12. Solution -b composite where JS lib emits .d.ts consumed by TS app + live Node check
    add("build", "solution-js-lib-consumed-by-ts-app", [
        {
            "args": ["-b"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ label: m.label }));"
            ),
        },
        {
            "args": ["-b", "--force"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ label: m.label }));"
            ),
        },
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/edit-js-typedef-breaks-then-fixes-ts",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w1", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "src/lib.js": (
                    "/** @typedef {{ id: string, name: string }} User */\n"
                    "/** @param {User} u\n"
                    " * @returns {string} */\n"
                    "export function fmt(u) { return u.name + u.id; }\n"
                ),
                "src/app.ts": (
                    "import { fmt } from './lib.js';\n"
                    "export const ok: string = fmt({ id: 42, name: 'u' });\n"
                ),
            },
            "phases": [
                {"name": "initial_type_error", "edits": None, "node_check": None},
                {
                    "name": "fix_js_typedef",
                    "edits": {
                        "src/lib.js": (
                            "/** @typedef {{ id: number, name: string }} User */\n"
                            "/** @param {User} u\n"
                            " * @returns {string} */\n"
                            "export function fmt(u) { return u.name + u.id; }\n"
                        ),
                    },
                    "node_check": (
                        "const m = await import('./dist/app.js');"
                        "console.log(JSON.stringify({ ok: m.ok }));"
                    ),
                },
            ],
        },
        {
            "id": "watch/toggle-ts-check-in-js",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": jdump({"compilerOptions": base_co({"checkJs": False, "noEmit": True}), "include": ["src/**/*"]}),
                "src/lib.js": "/** @type {number} */\nexport const x = 'oops';\n",
            },
            "phases": [
                {"name": "initial_unchecked", "edits": None, "node_check": None},
                {
                    "name": "enable_ts_check",
                    "edits": {
                        "src/lib.js": "// @ts-check\n/** @type {number} */\nexport const x = 'oops';\n",
                    },
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/build-solution-js-lib-edit",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {
                    "name": "initial_clean_build",
                    "edits": None,
                    "node_check": (
                        "const m = await import('./app/dist/main.js');"
                        "console.log(JSON.stringify({ label: m.label }));"
                    ),
                },
                {
                    "name": "break_lib_typedef",
                    "edits": {
                        "lib/src/lib.js": (
                            "/** @typedef {{ id: string, name: string }} User */\n"
                            "/** @param {User} u\n"
                            " * @returns {string} */\n"
                            "export function fmt(u) { return u.name + ':' + u.id; }\n"
                        ),
                    },
                    "node_check": None,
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g46-{name}-{case['name']}-"))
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
                    emitted = collect_emitted_contents(work_dir)
                    show_cfg_subset = None
                    if step.get("show_config_keys") and proc.returncode == 0:
                        parsed = json.loads(proc.stdout).get("compilerOptions", {})
                        show_cfg_subset = {k: parsed.get(k) for k in step["show_config_keys"]}
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "emitted": emitted,
                        "show_config_subset": show_cfg_subset,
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
    print(f"allowjs-jsdoc matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g46-watch-{name}-"))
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
                if h["emitted"] != c["emitted"] and h["emitted"] != n["emitted"]:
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
    print(f"allowjs-jsdoc watch: {len(observations)} observations, {len(failures)} failures")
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
