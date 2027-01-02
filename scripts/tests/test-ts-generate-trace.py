#!/usr/bin/env python3
"""Goal 36 differential matrix and watch runner for --generateTrace Chrome Trace Event & CLI parity."""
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

CONTROL = Path(__file__).with_name("test-ts-generate-trace-controls.json")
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


def validate_trace_dir(trace_dir: Path) -> dict:
    """Validate Chrome Trace Event JSON, types JSON, and legend JSON inside trace_dir."""
    if not trace_dir.exists() or not trace_dir.is_dir():
        return {"exists": False}
    files = sorted(p.name for p in trace_dir.iterdir() if p.is_file())
    trace_files = [f for f in files if f.startswith("trace") and f.endswith(".json")]
    types_files = [f for f in files if f.startswith("types") and f.endswith(".json")]
    has_legend = "legend.json" in files

    trace_valid = len(trace_files) > 0
    has_metadata = False
    has_create_program = False
    has_check_event = False
    has_emit_event = False
    balanced_stacks = True
    event_count = 0

    for tf in trace_files:
        try:
            data = json.loads((trace_dir / tf).read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            trace_valid = False
            continue
        if not isinstance(data, list) or len(data) == 0:
            trace_valid = False
            continue
        event_count += len(data)
        stacks: dict[tuple, int] = {}
        names = set()
        for ev in data:
            if not isinstance(ev, dict) or "ph" not in ev or "name" not in ev or "ts" not in ev:
                trace_valid = False
                break
            if not isinstance(ev["ts"], (int, float)) or ev["ts"] < 0:
                trace_valid = False
                break
            names.add(ev["name"])
            key = (ev.get("pid"), ev.get("tid"))
            if ev["ph"] == "B":
                stacks[key] = stacks.get(key, 0) + 1
            elif ev["ph"] == "E":
                stacks[key] = stacks.get(key, 0) - 1
                if stacks[key] < 0:
                    balanced_stacks = False
        if any(v != 0 for v in stacks.values()):
            balanced_stacks = False
        if {"process_name", "thread_name", "TracingStartedInBrowser"} <= names:
            has_metadata = True
        if "createProgram" in names:
            has_create_program = True
        if "checkSourceFile" in names:
            has_check_event = True
        if "emit" in names or "emitJsFileOrBundle" in names:
            has_emit_event = True

    types_valid = len(types_files) > 0
    type_count = 0
    for tyf in types_files:
        try:
            data = json.loads((trace_dir / tyf).read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            types_valid = False
            continue
        if not isinstance(data, list) or len(data) == 0:
            types_valid = False
            continue
        type_count += len(data)
        first = data[0]
        if not isinstance(first, dict) or not isinstance(first.get("id"), int) or not isinstance(first.get("flags"), list):
            types_valid = False

    legend_valid = False
    legend_count = 0
    if has_legend:
        try:
            ldata = json.loads((trace_dir / "legend.json").read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            ldata = None
        if isinstance(ldata, list) and len(ldata) > 0:
            legend_count = len(ldata)
            legend_valid = True
            for entry in ldata:
                if not isinstance(entry, dict) or "tracePath" not in entry or "configFilePath" not in entry:
                    legend_valid = False
                    break
                tp = Path(entry["tracePath"])
                if not tp.is_absolute():
                    tp = trace_dir.parent / tp
                if not tp.exists():
                    legend_valid = False
                    break

    return {
        "exists": True,
        "has_trace": len(trace_files) > 0,
        "trace_valid": trace_valid and balanced_stacks and has_metadata and has_create_program,
        "has_types": len(types_files) > 0,
        "types_valid": types_valid if len(types_files) > 0 else None,
        "has_legend": has_legend,
        "legend_valid": legend_valid if has_legend else None,
        "legend_count": legend_count,
        "has_check_event": has_check_event,
        "has_emit_event": has_emit_event,
        "event_count_gt_0": event_count > 0,
        "type_count_gt_0": type_count > 0,
    }


def collect_emitted_non_trace(work_dir: Path, trace_dirs: list[str]) -> list[str]:
    emitted: list[str] = []
    prefixes = tuple(d.rstrip("/") + "/" for d in trace_dirs)
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if prefixes and rel.startswith(prefixes):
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


def base_src() -> dict[str, str]:
    return {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "src/a.ts": "import { add } from './b.js';\nexport const y: number = add(20, 22);\n",
        "src/b.ts": "export function add(a: number, b: number): number { return a + b; }\n",
    }


def solution_files() -> dict[str, str]:
    return {
        "package.json": json.dumps({"name": "sol", "type": "module"}) + "\n",
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": cfg({"composite": True, "declaration": True}, ["src/**/*"]),
        "lib/src/index.ts": "export function inc(n: number): number { return n + 1; }\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/main.ts": (
            "import { inc } from '../../lib/dist/index.js';\n"
            "export const value: number = inc(41);\n"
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

    # 1. Ordinary compilation with nested --generateTrace dir and live Node.js execution
    add("ordinary", "nested-dir-and-emit", [{
        "args": ["--generateTrace", "out/traces"],
        "trace_dirs": ["out/traces"],
        "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
    }], {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()})

    # 2. --generateTrace with --noEmit
    add("ordinary", "no-emit", [{
        "args": ["--generateTrace", "trace", "--noEmit"],
        "trace_dirs": ["trace"],
    }], {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()})

    # 3. --generateTrace with --noCheck
    add("ordinary", "no-check", [{
        "args": ["--generateTrace", "trace", "--noCheck"],
        "trace_dirs": ["trace"],
        "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
    }], {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()})

    # 4. Type error still writes valid trace and exits 2
    add("ordinary", "type-error-still-traces", [{
        "args": ["--generateTrace", "trace"],
        "trace_dirs": ["trace"],
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const bad: number = 'oops';\n",
    })

    # 5. Positional file without tsconfig.json
    add("ordinary", "positional-file", [{
        "args": ["--generateTrace", "trace", "--noEmit", "a.ts"],
        "trace_dirs": ["trace"],
    }], {"a.ts": "export const ok: number = 7;\n"})

    # 6. --listFilesOnly writes trace.json without types.json
    add("ordinary", "list-files-only", [{
        "args": ["--generateTrace", "trace", "--listFilesOnly"],
        "trace_dirs": ["trace"],
    }], {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()})

    # 7. generateTrace configured in tsconfig.json
    add("config", "tsconfig-generate-trace", [{
        "args": [],
        "trace_dirs": ["trace"],
        "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
    }], {"tsconfig.json": cfg({"generateTrace": "trace"}, ["src/**/*"]), **base_src()})

    # 8. CLI --generateTrace overrides tsconfig.json generateTrace
    add("config", "cli-overrides-tsconfig", [{
        "args": ["--generateTrace", "cli_trace"],
        "trace_dirs": ["cli_trace", "cfg_trace"],
    }], {"tsconfig.json": cfg({"generateTrace": "cfg_trace"}, ["src/**/*"]), **base_src()})

    # 9. --showConfig prints generateTrace and writes NO trace files
    add("config", "show-config-no-trace", [{
        "args": ["--generateTrace", "trace", "--showConfig"],
        "trace_dirs": ["trace"],
        "check_show_config": True,
    }], {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()})

    # 10. Case-insensitive single-dash flag -GENERATETRACE
    add("flags", "case-insensitive-flag", [{
        "args": ["-GENERATETRACE", "trace", "--noEmit"],
        "trace_dirs": ["trace"],
    }], {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()})

    # 11. Missing argument -> TS6044, exit 1
    add("flags", "missing-arg-ts6044", [
        {"args": ["--generateTrace"], "trace_dirs": ["trace"]},
        {"args": ["-b", "--generateTrace"], "trace_dirs": ["trace"]},
    ], {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()})

    # 12. Incremental cold -> edit -> warm with --generateTrace
    add("incremental", "cold-edit-warm", [
        {
            "args": ["--generateTrace", "trace1"],
            "trace_dirs": ["trace1"],
            "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
        },
        {
            "args": ["--generateTrace", "trace2"],
            "trace_dirs": ["trace2"],
            "edits": {"src/a.ts": "import { add } from './b.js';\nexport const y: number = add(50, 50);\n"},
            "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
        },
        {
            "args": ["--generateTrace", "trace3"],
            "trace_dirs": ["trace3"],
            "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
        },
    ], {"tsconfig.json": cfg({"incremental": True}, ["src/**/*"]), **base_src()})

    # 13. Solution -b --generateTrace (cold + --force)
    add("build", "solution-composite-trace", [
        {
            "args": ["-b", "--generateTrace", "trace"],
            "trace_dirs": ["trace"],
            "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify({ value: m.value }));",
        },
        {
            "args": ["-b", "--force", "--generateTrace", "trace_force"],
            "trace_dirs": ["trace_force"],
            "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify({ value: m.value }));",
        },
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/ordinary-generate-trace-edit",
            "args": ["--watch", "--preserveWatchOutput", "--generateTrace", "trace"],
            "trace_dir": "trace",
            "files": {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()},
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
                },
                {
                    "name": "edit_source",
                    "edits": {"src/a.ts": "import { add } from './b.js';\nexport const y: number = add(100, 1);\n"},
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
                },
            ],
        },
        {
            "id": "watch/tsconfig-generate-trace-edit",
            "args": ["--watch", "--preserveWatchOutput"],
            "trace_dir": "trace",
            "files": {"tsconfig.json": cfg({"generateTrace": "trace"}, ["src/**/*"]), **base_src()},
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
                },
                {
                    "name": "edit_b",
                    "edits": {"src/b.ts": "export function add(a: number, b: number): number { return a + b + 10; }\n"},
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
                },
            ],
        },
        {
            "id": "watch/error-and-recover-trace",
            "args": ["--watch", "--preserveWatchOutput", "--generateTrace", "trace"],
            "trace_dir": "trace",
            "files": {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()},
            "phases": [
                # Without this, the edit can land during the first build.
                {"name": "initial", "edits": None, "node_check": None},
                {
                    "name": "introduce_error",
                    "edits": {"src/a.ts": "export const y: number = 'bad';\n"},
                    "node_check": None,
                },
                {
                    "name": "recover",
                    "edits": {"src/a.ts": "import { add } from './b.js';\nexport const y: number = add(3, 4);\n"},
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ y: m.y }));",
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


def trace_summary_matches(home_t: dict, ref_t: dict) -> bool:
    if home_t.get("exists") != ref_t.get("exists"):
        return False
    if not home_t.get("exists"):
        return True
    if home_t.get("has_trace") != ref_t.get("has_trace"):
        return False
    if home_t.get("trace_valid") != ref_t.get("trace_valid"):
        return False
    if home_t.get("has_types") != ref_t.get("has_types"):
        return False
    if home_t.get("has_types") and not home_t.get("types_valid"):
        return False
    if home_t.get("has_legend") and not home_t.get("legend_valid"):
        return False
    return True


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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g36-{name}-{case['name']}-"))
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
                    trace_dirs = step.get("trace_dirs", [])
                    traces = {td: validate_trace_dir(work_dir / td) for td in trace_dirs}
                    emitted = collect_emitted_non_trace(work_dir, trace_dirs)
                    show_cfg_trace = None
                    if step.get("check_show_config") and proc.returncode == 0:
                        show_cfg_trace = json.loads(proc.stdout).get("compilerOptions", {}).get("generateTrace")
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "traces": traces,
                        "emitted": emitted,
                        "show_config_generate_trace": show_cfg_trace,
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
                    "classic_traces": c["traces"],
                    "native_traces": n["traces"],
                    "classic_emitted": c["emitted"],
                    "native_emitted": n["emitted"],
                    "classic_show_config_generate_trace": c["show_config_generate_trace"],
                    "native_show_config_generate_trace": n["show_config_generate_trace"],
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
                if step.get("check_show_config"):
                    if h["show_config_generate_trace"] != c["show_config_generate_trace"] and h["show_config_generate_trace"] != n["show_config_generate_trace"]:
                        reasons.append(f"showConfig generateTrace mismatch: home={h['show_config_generate_trace']} classic={c['show_config_generate_trace']} native={n['show_config_generate_trace']}")
                for td in step.get("trace_dirs", []):
                    ht = h["traces"][td]
                    ct = c["traces"][td]
                    nt = n["traces"][td]
                    if not (trace_summary_matches(ht, ct) or trace_summary_matches(ht, nt)):
                        reasons.append(f"trace[{td}] mismatch: home={ht} classic={ct} native={nt}")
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
    print(f"generate-trace matrix: {len(observations)} observations, {len(failures)} failures")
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
        td_name = case["trace_dir"]
        for name, exe in engines:
            work_dir = Path(tempfile.mkdtemp(prefix=f"g36-watch-{name}-"))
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
                    raw = wait_for_watch_cycle(proc, timeout=30.0)
                    norm = normalize_output(raw, work_dir)
                    diags = extract_diagnostics(norm)
                    trace_info = validate_trace_dir(work_dir / td_name)
                    emitted = collect_emitted_non_trace(work_dir, [td_name])
                    node_res = run_node_check(work_dir, phase.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "phase": phase["name"],
                        "engine": name,
                        "watched_ready": "Watching for file changes." in norm,
                        "diagnostics": diags,
                        "trace": trace_info,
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
                    "classic_trace": c["trace"],
                    "native_trace": n["trace"],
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
                if not (trace_summary_matches(h["trace"], c["trace"]) or trace_summary_matches(h["trace"], n["trace"])):
                    reasons.append(f"trace mismatch: home={h['trace']} classic={c['trace']} native={n['trace']}")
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
    print(f"generate-trace watch: {len(observations)} observations, {len(failures)} failures")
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
