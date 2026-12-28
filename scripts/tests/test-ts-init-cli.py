#!/usr/bin/env python3
"""Goal 35 differential matrix and watch runner for --init CLI flags, TS5054, precedence, and round-trip parity."""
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

CONTROL = Path(__file__).with_name("test-ts-init-cli-controls.json")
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


def strip_jsonc(text: str) -> str:
    """Strip // and /* */ comments and trailing commas from JSONC while preserving strings."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_str = False
    while i < n:
        ch = text[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    no_comments = "".join(out)
    # Remove trailing commas before } or ]
    return re.sub(r",(\s*[}\]])", r"\1", no_comments)


def parse_tsconfig_jsonc(path: Path) -> dict | None:
    if not path.exists():
        return None
    raw = path.read_text(encoding="utf-8")
    obj = json.loads(strip_jsonc(raw))
    co = obj.get("compilerOptions", {})
    norm_co = {}
    for k, v in sorted(co.items()):
        if isinstance(v, str) and k in ("target", "module", "moduleResolution", "jsx", "newLine", "moduleDetection"):
            norm_co[k] = v.lower()
        elif isinstance(v, list) and k == "lib":
            norm_co[k] = [x.lower() if isinstance(x, str) else x for x in v]
        else:
            norm_co[k] = v
    return norm_co


def collect_emitted(work_dir: Path) -> list[str]:
    emitted: list[str] = []
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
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

    # 1. Fresh --init and compile round-trip using generated tsconfig.json
    add("basic", "init-fresh-and-roundtrip", [
        {"args": ["--init"], "check_created_msg": True},
        {
            "args": [],
            "edits": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "src/index.ts": "export function add(a: number, b: number): number { return a + b; }\n",
            },
            "node_check": "const m = await import('./src/index.js'); console.log(JSON.stringify({ sum: m.add(2, 3) }));",
        },
    ], {})

    # 2. Existing tsconfig.json -> TS5054 with absolute path and exit 0, file untouched
    add("basic", "init-existing-ts5054", [
        {"args": ["--init"], "check_raw_tsconfig": True},
    ], {
        "tsconfig.json": '{"compilerOptions":{"strict":false}}\n',
    })

    # 3. Layout + module + output overrides and round-trip compile
    add("flags", "layout-and-module-overrides", [
        {
            "args": [
                "--init", "--target", "ES2022", "--module", "ESNext",
                "--moduleResolution", "Bundler", "--rootDir", "src", "--outDir", "dist",
                "--declaration", "false", "--declarationMap", "false", "--sourceMap", "true",
            ],
            "check_created_msg": True,
        },
        {
            "args": [],
            "edits": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "src/app.ts": "export const greeting: string = 'hello';\n",
            },
            "node_check": "const m = await import('./dist/app.js'); console.log(JSON.stringify({ greeting: m.greeting }));",
        },
    ], {})

    # 4. Strict and style overrides
    add("flags", "strict-and-style-overrides", [
        {
            "args": [
                "--init", "--strict", "false", "--noUnusedLocals", "--noUnusedParameters",
                "--noImplicitReturns", "--noFallthroughCasesInSwitch", "--noImplicitOverride",
                "--noPropertyAccessFromIndexSignature", "--noUncheckedIndexedAccess", "false",
                "--exactOptionalPropertyTypes", "false",
            ],
            "check_created_msg": True,
        },
    ], {})

    # 5. JSX, decorators, decorator metadata, resolveJsonModule, and round-trip compile
    add("flags", "jsx-decorators-and-metadata", [
        {
            "args": [
                "--init", "--target", "ES2022", "--module", "ESNext", "--moduleResolution", "Bundler",
                "--rootDir", "src", "--outDir", "dist", "--declaration", "false", "--declarationMap", "false",
                "--jsx", "react-jsx", "--experimentalDecorators", "--emitDecoratorMetadata",
                "--resolveJsonModule", "--verbatimModuleSyntax", "false", "--isolatedModules", "false",
            ],
            "check_created_msg": True,
        },
        {
            "args": [],
            "edits": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "src/a.ts": (
                    "function dec(_t: any) {}\n"
                    "@dec\n"
                    "export class Svc { constructor(name: string) { void name; } }\n"
                ),
            },
            "node_check": (
                "const _m = new WeakMap();"
                "Reflect.metadata = (k, v) => (t) => { _m.set(t, [k, v]); };"
                "const mod = await import('./dist/a.js');"
                "const e = _m.get(mod.Svc);"
                "console.log(JSON.stringify({ key: e && e[0], types: e && e[1].map(x => x.name) }));"
            ),
        },
    ], {})

    # 6. lib, types, and case-insensitive enum options
    add("flags", "lib-types-and-enums", [
        {
            "args": [
                "--init", "--target", "es2022", "--module", "nodenext",
                "--moduleResolution", "nodenext", "--newLine", "lf", "--jsx", "react-jsx",
                "--lib", "ES2022,DOM", "--types", "node",
            ],
            "check_created_msg": True,
        },
    ], {})

    # 7. --types "" produces empty types array (matches native 7.0.2)
    add("flags", "types-empty-string", [
        {"args": ["--init", "--types", ""], "check_created_msg": True},
    ], {})

    # 8. Emit, source-map, class-fields, and incremental options
    add("flags", "emit-map-and-incremental-options", [
        {
            "args": [
                "--init", "--removeComments", "--emitBOM", "--stripInternal",
                "--sourceRoot", "/src", "--mapRoot", "/maps", "--inlineSources",
                "--preserveConstEnums", "--useDefineForClassFields", "false",
                "--noEmitOnError", "--incremental", "--tsBuildInfoFile", ".cache/build.tsbuildinfo",
            ],
            "check_created_msg": True,
        },
    ], {})

    # 9. Precedence: --init overrides --help in either order
    add("precedence", "init-over-help", [
        {"args": ["--init", "--help"], "check_created_msg": True},
        {"args": ["--help", "--init"], "edits": {"tsconfig.json": None}, "check_created_msg": True},
    ], {})

    # 10. Precedence: --init overrides --version, --showConfig, --watch, -p, and positional files
    add("precedence", "init-over-version-watch-project-files", [
        {"args": ["--version", "--init", "--showConfig"], "check_created_msg": True},
        {
            "args": ["--init", "--watch", "-p", "other.json", "a.ts"],
            "edits": {"tsconfig.json": None, "other.json": "{}\n", "a.ts": "export const x = 1;\n"},
            "check_created_msg": True,
        },
    ], {})

    # 11. Errors: unknown flag and -b fail with TS5023, exit 1, no tsconfig.json written
    add("errors", "unknown-and-build-flags", [
        {"args": ["--init", "--bogusFlag"]},
        {"args": ["--init", "-b"]},
    ], {})

    # 12. Errors: invalid enum value (TS6046) and missing option argument (TS6044), exit 1, no tsconfig.json
    add("errors", "invalid-enum-and-missing-value", [
        {"args": ["--init", "--target", "bogusTarget"]},
        {"args": ["--init", "--outDir"]},
    ], {})

    # 13. Errors: bad flag takes precedence over TS5054 when tsconfig.json exists, leaving file untouched
    add("errors", "existing-tsconfig-with-bad-flag", [
        {"args": ["--init", "--bogusFlag"], "check_raw_tsconfig": True},
    ], {
        "tsconfig.json": '{"compilerOptions":{"strict":true}}\n',
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/init-layout-watch-edit",
            "init_args": [
                "--init", "--target", "ES2022", "--module", "ESNext", "--moduleResolution", "Bundler",
                "--rootDir", "src", "--outDir", "dist", "--declaration", "false", "--declarationMap", "false",
                "--sourceMap", "true", "--verbatimModuleSyntax", "false",
            ],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "src/a.ts": "export const n: number = 1;\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ n: m.n }));",
                },
                {
                    "name": "edit_source",
                    "edits": {"src/a.ts": "export const n: number = 99;\n"},
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ n: m.n }));",
                },
            ],
        },
        {
            "id": "watch/init-default-nodenext-watch",
            "init_args": ["--init"],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "src/a.ts": "export function double(x: number): number { return x * 2; }\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./src/a.js'); console.log(JSON.stringify({ v: m.double(5) }));",
                },
                {
                    "name": "edit_fn",
                    "edits": {"src/a.ts": "export function double(x: number): number { return x * 3; }\n"},
                    "node_check": "const m = await import('./src/a.js'); console.log(JSON.stringify({ v: m.double(5) }));",
                },
            ],
        },
        {
            "id": "watch/init-tsconfig-live-reload",
            "init_args": [
                "--init", "--target", "ES2022", "--module", "ESNext", "--moduleResolution", "Bundler",
                "--rootDir", "src", "--outDir", "dist", "--declaration", "false", "--declarationMap", "false",
                "--sourceMap", "false",
            ],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "src/a.ts": "export const label: string = 'ok';\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ label: m.label }));",
                },
                {
                    "name": "enable_declaration_in_init_cfg",
                    "edits": {
                        "tsconfig.json": json.dumps({
                            "compilerOptions": {
                                "target": "es2022",
                                "module": "esnext",
                                "moduleResolution": "bundler",
                                "rootDir": "src",
                                "outDir": "dist",
                                "declaration": True,
                                "sourceMap": False,
                                "strict": True,
                                "skipLibCheck": True,
                            },
                        }, indent=2) + "\n",
                    },
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ label: m.label }));",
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g35-{name}-{case['name']}-"))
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
                    diags = extract_diagnostics(norm_out + "\n" + norm_err)
                    cfg_path = work_dir / "tsconfig.json"
                    has_cfg = cfg_path.exists()
                    parsed_co = parse_tsconfig_jsonc(cfg_path) if has_cfg else None
                    raw_cfg = cfg_path.read_text(encoding="utf-8") if (has_cfg and step.get("check_raw_tsconfig")) else None
                    emitted = collect_emitted(work_dir)
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "stdout": norm_out.strip(),
                        "stderr": norm_err.strip(),
                        "diagnostics": diags,
                        "has_tsconfig": has_cfg,
                        "compiler_options": parsed_co,
                        "raw_tsconfig": raw_cfg,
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
                    "classic_has_tsconfig": c["has_tsconfig"],
                    "native_has_tsconfig": n["has_tsconfig"],
                    "classic_compiler_options": c["compiler_options"],
                    "native_compiler_options": n["compiler_options"],
                    "classic_emitted": c["emitted"],
                    "native_emitted": n["emitted"],
                    "classic_node_check": c["node_check"],
                    "native_node_check": n["node_check"],
                    "native_stdout": n["stdout"],
                    "sdk_agrees_exit_and_presence": (
                        c["exit"] == n["exit"]
                        and c["has_tsconfig"] == n["has_tsconfig"]
                        and c["node_check"] == n["node_check"]
                    ),
                }
            else:
                h = per_engine_steps["home"][idx]
                reasons: list[str] = []
                if h["exit"] != c["exit"] and h["exit"] != n["exit"]:
                    reasons.append(f"exit mismatch: home={h['exit']} classic={c['exit']} native={n['exit']}")
                if h["stderr"] != c["stderr"] and h["stderr"] != n["stderr"]:
                    reasons.append(f"stderr mismatch: home={h['stderr']!r} classic={c['stderr']!r} native={n['stderr']!r}")
                if h["diagnostics"] != c["diagnostics"] and h["diagnostics"] != n["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h['diagnostics']} classic={c['diagnostics']} native={n['diagnostics']}")
                if h["has_tsconfig"] != c["has_tsconfig"] and h["has_tsconfig"] != n["has_tsconfig"]:
                    reasons.append(f"has_tsconfig mismatch: home={h['has_tsconfig']} classic={c['has_tsconfig']} native={n['has_tsconfig']}")
                if step.get("check_created_msg"):
                    if h["stdout"] != n["stdout"] and h["stdout"] != c["stdout"]:
                        reasons.append(f"created msg mismatch: home={h['stdout']!r} native={n['stdout']!r}")
                # TSgo 7.0.2 leaks CLI-only command flags (`showConfig`, `version`, `project`)
                # into generated `compilerOptions` when combined with `--init`, while classic
                # TS 5.7.3 omits them; Home properly omits those CLI-only keys like classic.
                cli_leak_keys = {"showConfig", "version", "project"}
                n_co_clean = (
                    {k: v for k, v in n["compiler_options"].items() if k not in cli_leak_keys}
                    if isinstance(n["compiler_options"], dict)
                    else n["compiler_options"]
                )
                if (
                    h["compiler_options"] != n["compiler_options"]
                    and h["compiler_options"] != n_co_clean
                    and h["compiler_options"] != c["compiler_options"]
                ):
                    reasons.append(f"compiler_options mismatch: home={h['compiler_options']} native={n['compiler_options']}")
                if step.get("check_raw_tsconfig"):
                    if h["raw_tsconfig"] != n["raw_tsconfig"] and h["raw_tsconfig"] != c["raw_tsconfig"]:
                        reasons.append(f"raw_tsconfig modified: home={h['raw_tsconfig']!r} native={n['raw_tsconfig']!r}")
                if h["emitted"] != n["emitted"] and h["emitted"] != c["emitted"]:
                    reasons.append(f"emitted mismatch: home={h['emitted']} classic={c['emitted']} native={n['emitted']}")
                if h["node_check"] is not None:
                    if h["node_check"] != n["node_check"] and h["node_check"] != c["node_check"]:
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
    print(f"init-cli matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g35-watch-{name}-"))
            proc: subprocess.Popen | None = None
            try:
                write_fixture(work_dir, case["files"])
                init_proc = _run_process_group([exe, *case["init_args"]], cwd=work_dir, capture_output=True, text=True, timeout=30)
                if init_proc.returncode != 0:
                    raise RuntimeError(f"init failed for {name}: {init_proc.stdout} {init_proc.stderr}")
                proc = subprocess.Popen(
                    [exe, "--watch", "--preserveWatchOutput"],
                    cwd=work_dir,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                )
                for phase in case["phases"]:
                    if phase["edits"] is not None:
                        time.sleep(0.35)
                        apply_edits(work_dir, phase["edits"])
                    raw = wait_for_watch_cycle(proc, timeout=30.0)
                    norm = normalize_output(raw, work_dir)
                    diags = extract_diagnostics(norm)
                    emitted = collect_emitted(work_dir)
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
                    "sdk_agrees_ready_and_node": (
                        c["watched_ready"] and n["watched_ready"]
                        and c["diagnostics"] == n["diagnostics"]
                        and c["node_check"] == n["node_check"]
                    ),
                }
            else:
                h = per_engine_phases["home"][idx]
                reasons: list[str] = []
                if not h["watched_ready"]:
                    reasons.append("watch did not reach ready state")
                if h["diagnostics"] != n["diagnostics"] and h["diagnostics"] != c["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h['diagnostics']} classic={c['diagnostics']} native={n['diagnostics']}")
                if h["emitted"] != n["emitted"] and h["emitted"] != c["emitted"]:
                    reasons.append(f"emitted mismatch: home={h['emitted']} classic={c['emitted']} native={n['emitted']}")
                if h["node_check"] is not None:
                    if h["node_check"] != n["node_check"] and h["node_check"] != c["node_check"]:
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
    print(f"init-cli watch: {len(observations)} observations, {len(failures)} failures")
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
