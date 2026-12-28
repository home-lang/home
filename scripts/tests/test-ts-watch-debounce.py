#!/usr/bin/env python3
"""Goal 37 differential watch runner for transient O_TRUNC, atomic-rename inode, and burst-edit debounce parity."""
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

CONTROL = Path(__file__).with_name("test-ts-watch-debounce-controls.json")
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
        "src/a.ts": "import { compute } from './b.js';\nexport const v: number = compute(41);\n",
        "src/b.ts": "export function compute(x: number): number { return x + 1; }\n",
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


def apply_action(work_dir: Path, action: dict) -> dict:
    kind = action["kind"]
    meta: dict = {"kind": kind}
    if kind == "otrunc_write":
        p = work_dir / action["path"]
        fd = os.open(str(p), os.O_WRONLY | os.O_TRUNC)
        os.close(fd)
        time.sleep(action["delay_s"])
        p.write_bytes(action["content"].encode("utf-8"))
        meta["delay_s"] = action["delay_s"]
    elif kind == "burst_writes":
        for idx, item in enumerate(action["writes"]):
            if idx > 0:
                time.sleep(action["delay_s"])
            p = work_dir / item["path"]
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(item["content"].encode("utf-8"))
        meta["delay_s"] = action["delay_s"]
    elif kind == "atomic_rename":
        p = work_dir / action["path"]
        old_stat = p.stat()
        tmp = p.with_name(p.name + ".tmp")
        tmp.write_bytes(action["content"].encode("utf-8"))
        if action.get("preserve_mtime", False):
            os.utime(tmp, ns=(old_stat.st_atime_ns, old_stat.st_mtime_ns))
        os.replace(tmp, p)
        new_stat = p.stat()
        meta["old_inode"] = old_stat.st_ino
        meta["new_inode"] = new_stat.st_ino
        meta["inode_changed"] = old_stat.st_ino != new_stat.st_ino
        meta["same_size"] = old_stat.st_size == new_stat.st_size
        meta["same_mtime_ns"] = old_stat.st_mtime_ns == new_stat.st_mtime_ns
    elif kind == "truncate_zero":
        p = work_dir / action["path"]
        fd = os.open(str(p), os.O_WRONLY | os.O_TRUNC)
        os.close(fd)
        meta["final_size"] = p.stat().st_size
    elif kind == "write":
        p = work_dir / action["path"]
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(action["content"].encode("utf-8"))
    else:
        raise ValueError(f"unknown action kind: {kind}")
    return meta


def wait_for_settled_watch_cycle(proc: subprocess.Popen, timeout: float = 25.0, quiet_s: float = 0.85) -> str:
    """Read watch output until 'Watching for file changes.' appears and stays quiet for quiet_s."""
    assert proc.stdout is not None
    fd = proc.stdout.fileno()
    buf = ""
    deadline = time.monotonic() + timeout
    last_activity: float | None = None
    while time.monotonic() < deadline:
        wait = 0.05
        r, _, _ = select.select([fd], [], [], wait)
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


def watch_cases() -> list[dict]:
    node_v = "const m = await import('./dist/a.js'); console.log(JSON.stringify({ v: m.v }));"
    node_sol = "const m = await import('./app/dist/main.js'); console.log(JSON.stringify({ value: m.value }));"
    return [
        {
            "id": "watch/otrunc-source-120ms",
            "category": "otrunc_single_cycle",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()},
            "phases": [
                {"name": "initial", "action": None, "node_check": node_v},
                {
                    "name": "otrunc_write_b",
                    "action": {
                        "kind": "otrunc_write",
                        "path": "src/b.ts",
                        "delay_s": 0.12,
                        "content": "export function compute(x: number): number { return x * 2; }\n",
                    },
                    "node_check": node_v,
                    "expect_home_single_clean_cycle": True,
                },
            ],
        },
        {
            "id": "watch/otrunc-tsconfig-120ms",
            "category": "otrunc_single_cycle",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()},
            "phases": [
                {"name": "initial", "action": None, "node_check": node_v},
                {
                    "name": "otrunc_tsconfig_decl",
                    "action": {
                        "kind": "otrunc_write",
                        "path": "tsconfig.json",
                        "delay_s": 0.12,
                        "content": cfg({"declaration": True}, ["src/**/*"]),
                    },
                    "node_check": node_v,
                    "expect_home_single_clean_cycle": True,
                },
            ],
        },
        {
            "id": "watch/burst-two-files-80ms",
            "category": "burst_coalesce",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()},
            "phases": [
                {"name": "initial", "action": None, "node_check": node_v},
                {
                    "name": "burst_rename_symbol",
                    "action": {
                        "kind": "burst_writes",
                        "delay_s": 0.08,
                        "writes": [
                            {"path": "src/b.ts", "content": "export function calc(x: number): number { return x + 10; }\n"},
                            {"path": "src/a.ts", "content": "import { calc } from './b.js';\nexport const v: number = calc(41);\n"},
                        ],
                    },
                    "node_check": node_v,
                    "expect_home_single_clean_cycle": True,
                },
            ],
        },
        {
            "id": "watch/atomic-rename-save",
            "category": "atomic_rename",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()},
            "phases": [
                {"name": "initial", "action": None, "node_check": node_v},
                {
                    "name": "atomic_rename_same_len",
                    "action": {
                        "kind": "atomic_rename",
                        "path": "src/b.ts",
                        "content": "export function compute(x: number): number { return x + 9; }\n",
                        "preserve_mtime": False,
                    },
                    "node_check": node_v,
                    "expect_home_single_clean_cycle": True,
                },
            ],
        },
        {
            "id": "watch/permanent-truncate-and-recover",
            "category": "permanent_truncate_recovery",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {"tsconfig.json": cfg({}, ["src/**/*"]), **base_src()},
            "phases": [
                {"name": "initial", "action": None, "node_check": node_v},
                {
                    "name": "permanent_truncate_a",
                    "action": {"kind": "truncate_zero", "path": "src/a.ts"},
                    "node_check": None,
                    "expect_home_single_clean_cycle": True,
                },
                {
                    "name": "recover_a",
                    "action": {
                        "kind": "write",
                        "path": "src/a.ts",
                        "content": "import { compute } from './b.js';\nexport const v: number = compute(99);\n",
                    },
                    "node_check": node_v,
                    "expect_home_single_clean_cycle": True,
                },
            ],
        },
        {
            "id": "watch/solution-otrunc-upstream-120ms",
            "category": "solution_watch_debounce",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "action": None, "node_check": node_sol},
                {
                    "name": "otrunc_lib_index",
                    "action": {
                        "kind": "otrunc_write",
                        "path": "lib/src/index.ts",
                        "delay_s": 0.12,
                        "content": "export function inc(n: number): number { return n + 10; }\n",
                    },
                    "node_check": node_sol,
                    "expect_home_single_clean_cycle": True,
                },
            ],
        },
        {
            "id": "watch/solution-burst-two-projects-80ms",
            "category": "solution_watch_debounce",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "action": None, "node_check": node_sol},
                {
                    "name": "burst_lib_and_app",
                    "action": {
                        "kind": "burst_writes",
                        "delay_s": 0.08,
                        "writes": [
                            {"path": "lib/src/index.ts", "content": "export function addTwo(n: number): number { return n + 2; }\n"},
                            {
                                "path": "app/src/main.ts",
                                "content": "import { addTwo } from '../../lib/dist/index.js';\nexport const value: number = addTwo(41);\n",
                            },
                        ],
                    },
                    "node_check": node_sol,
                    "expect_home_single_clean_cycle": True,
                },
            ],
        },
        {
            "id": "watch/solution-atomic-rename",
            "category": "solution_watch_debounce",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {"name": "initial", "action": None, "node_check": node_sol},
                {
                    "name": "atomic_rename_lib",
                    "action": {
                        "kind": "atomic_rename",
                        "path": "lib/src/index.ts",
                        "content": "export function inc(n: number): number { return n + 7; }\n",
                        "preserve_mtime": False,
                    },
                    "node_check": node_sol,
                    "expect_home_single_clean_cycle": True,
                },
            ],
        },
    ]


def load_controls() -> dict:
    if CONTROL.exists():
        return json.loads(CONTROL.read_text(encoding="utf-8"))
    return {"watch": {}}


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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g37-watch-{name}-"))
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
                    action_meta = None
                    if phase["action"] is not None:
                        time.sleep(0.35)
                        action_meta = apply_action(work_dir, phase["action"])
                    raw = wait_for_settled_watch_cycle(proc, timeout=25.0, quiet_s=0.85)
                    norm = normalize_output(raw, work_dir)
                    cycles = norm.count("Watching for file changes.")
                    diags = extract_diagnostics(norm)
                    final_found_zero = norm.rstrip().endswith("Found 0 errors. Watching for file changes.")
                    emitted = collect_emitted(work_dir)
                    node_res = run_node_check(work_dir, phase.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "category": case["category"],
                        "phase": phase["name"],
                        "engine": name,
                        "watched_ready": cycles >= 1,
                        "cycles": cycles,
                        "had_transient_error": len(diags) > 0,
                        "final_found_zero": final_found_zero,
                        "diagnostics": diags,
                        "emitted": emitted,
                        "node_check": node_res,
                        "action_meta": action_meta,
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
                    "classic_cycles": c["cycles"],
                    "native_cycles": n["cycles"],
                    "classic_had_transient_error": c["had_transient_error"],
                    "native_had_transient_error": n["had_transient_error"],
                    "classic_final_found_zero": c["final_found_zero"],
                    "native_final_found_zero": n["final_found_zero"],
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
                if not h["final_found_zero"]:
                    reasons.append(f"final watch output did not settle to 0 errors: diags={h['diagnostics']}")
                if h["final_found_zero"] != c["final_found_zero"] and h["final_found_zero"] != n["final_found_zero"]:
                    reasons.append(
                        f"final_found_zero mismatch: home={h['final_found_zero']} classic={c['final_found_zero']} native={n['final_found_zero']}"
                    )
                if h["emitted"] != c["emitted"] and h["emitted"] != n["emitted"]:
                    reasons.append(
                        f"emitted mismatch: home={h['emitted']} classic={c['emitted']} native={n['emitted']}"
                    )
                if phase.get("expect_home_single_clean_cycle"):
                    if h["cycles"] != 1:
                        reasons.append(f"home expected single coalesced cycle, got cycles={h['cycles']}")
                    if h["had_transient_error"]:
                        reasons.append(f"home emitted transient error during save: {h['diagnostics']}")
                if h["node_check"] is not None:
                    if h["node_check"] != c["node_check"] and h["node_check"] != n["node_check"]:
                        reasons.append(
                            f"node_check mismatch: home={h['node_check']} classic={c['node_check']} native={n['node_check']}"
                        )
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
    print(f"watch-debounce: {len(observations)} observations, {len(failures)} failures")
    if failures:
        for f in failures:
            print("FAIL:", f["case"], f["reasons"])
        raise SystemExit(1)
    return report


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--mode", choices=["watch"], default="watch")
    p.add_argument("--home", default="zig-out/bin/home-tsc")
    p.add_argument("--classic", required=True)
    p.add_argument("--native", required=True)
    p.add_argument("--output", required=True)
    p.add_argument("--controls-only", action="store_true")
    args = p.parse_args()
    run_watch(args)


if __name__ == "__main__":
    main()
