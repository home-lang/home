#!/usr/bin/env python3
"""Goal 45 differential matrix and watch runner for TS6059 rootDir spans, reason chains, CLI --rootDir, pretty, composite TS6307 chains, -b, and --watch."""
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

CONTROL = Path(__file__).with_name("test-ts-ts6059-rootdir-controls.json")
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


def extract_diagnostic_lines(norm_text: str) -> list[str]:
    """Extract diagnostic headers AND their indented continuation lines (`The file is in the program because:` etc.)."""
    out: list[str] = []
    in_diag = False
    for ln in norm_text.splitlines():
        if ": error TS" in ln or ln.startswith("error TS"):
            out.append(ln)
            in_diag = True
        elif in_diag and ln.startswith("  "):
            out.append(ln)
        else:
            in_diag = False
    return out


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

    # 1. Single relative import outside rootDir (anchored, no reason chain)
    add("import", "single-import-outside-rootdir", [
        {"args": []},
    ], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "shared/util.ts": "export const u: number = 42;\n",
        "src/app.ts": "import { u } from \"../shared/util\";\nexport const x: number = u;\n",
    })

    # 2. Multi-import + transitive import outside rootDir (sorted anchors + reason chain)
    add("import", "multi-import-and-transitive", [
        {"args": []},
    ], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "shared/leaf.ts": "export const leaf: number = 1;\n",
        "shared/mid.ts": "import { leaf } from \"./leaf\";\nexport const mid = leaf + 1;\n",
        "src/a.ts": "import { mid } from \"../shared/mid\";\nexport const a = mid;\n",
        "src/b.ts": "import { mid } from \"../shared/mid\";\nexport const b = mid;\n",
    })

    # 3. Triple-slash reference path outside rootDir
    add("import", "triple-slash-reference-path", [
        {"args": ["--noEmit"]},
    ], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "shared/ref.ts": "const REF_VAL = 42;\n",
        "src/app.ts": "/// <reference path=\"../shared/ref.ts\" />\nexport const a = REF_VAL;\n",
    })

    # 4. paths alias resolving outside rootDir
    add("import", "paths-alias-outside-rootdir", [
        {"args": []},
    ], {
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"paths": {"@shared/*": ["./shared/*"]}}),
            "include": ["src/**/*"],
        }),
        "shared/util.ts": "export const u: number = 42;\n",
        "src/app.ts": "import { u } from \"@shared/util\";\nexport const a = u;\n",
    })

    # 5. Root file matched by explicit include pattern outside rootDir
    add("root", "include-pattern-outside-rootdir", [
        {"args": []},
    ], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*", "extra/**/*"]}),
        "extra/outside.ts": "export const o = 1;\n",
        "src/app.ts": "export const a = 2;\n",
    })

    # 6. Root file matched by default include pattern '**/*' outside rootDir
    add("root", "default-include-outside-rootdir", [
        {"args": []},
    ], {
        "tsconfig.json": jdump({"compilerOptions": base_co()}),
        "extra/outside.ts": "export const o = 1;\n",
        "src/app.ts": "export const a = 2;\n",
    })

    # 7. Root file in 'files' list with -p sub
    add("root", "files-list-p-subdir", [
        {"args": ["-p", "sub"]},
    ], {
        "sub/tsconfig.json": jdump({
            "compilerOptions": base_co(),
            "files": ["../shared/util.ts", "src/app.ts"],
        }),
        "shared/util.ts": "export const u = 1;\n",
        "sub/src/app.ts": "export const a = 2;\n",
    })

    # 8. File in BOTH 'files' list AND imported -> anchored at import with 2-line chain
    add("root", "files-and-import-combined", [
        {"args": []},
    ], {
        "tsconfig.json": jdump({
            "compilerOptions": base_co(),
            "files": ["shared/util.ts", "src/app.ts"],
        }),
        "shared/util.ts": "export const u = 42;\n",
        "src/app.ts": "import { u } from \"../shared/util\";\nexport const a = u;\n",
    })

    # 9. CLI --rootDir with positional files (no tsconfig.json)
    add("cli", "rootdir-positional-files", [
        {"args": ["--rootDir", "src", "--outDir", "dist", "extra/outside.ts", "src/app.ts"]},
    ], {
        "extra/outside.ts": "export const o = 1;\n",
        "src/app.ts": "export const a = 2;\n",
    })

    # 10. --pretty true anchored single import + multi-import with related info
    add("pretty", "anchored-single-and-multi-import", [
        {"args": ["--pretty", "true"], "check_pretty": True},
        {
            "args": ["--pretty", "true"],
            "check_pretty": True,
            "edits": {
                "src/b.ts": "import { u } from \"../shared/util\";\nexport const b = u;\n",
            },
        },
    ], {
        "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
        "shared/util.ts": "export const u = 42;\n",
        "src/a.ts": "import { u } from \"../shared/util\";\nexport const a = u;\n",
    })

    # 11. Composite multi-import -> both TS6059 and TS6307 anchored with reason chains
    add("composite", "multi-import-ts6059-and-ts6307", [
        {"args": []},
    ], {
        "tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "include": ["src/**/*"],
        }),
        "shared/util.ts": "export const u = 42;\n",
        "src/a.ts": "import { u } from \"../shared/util\";\nexport const a = u;\n",
        "src/b.ts": "import { u } from \"../shared/util\";\nexport const b = u;\n",
    })

    # 12. Solution -b rootDir violation -> fix inside rootDir -> clean build + live Node check
    add("build", "solution-rootdir-violation-and-fix", [
        {"args": ["-b"]},
        {
            "args": ["-b"],
            "edits": {
                "app/src/util.ts": "export const u: number = 42;\n",
                "app/src/main.ts": "import { u } from \"./util.js\";\nexport const total: number = u;\n",
            },
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "console.log(JSON.stringify({ total: m.total }));"
            ),
        },
    ], {
        "package.json": jdump({"name": "sol6059", "type": "module"}),
        "tsconfig.json": jdump({"files": [], "references": [{"path": "./app"}]}),
        "shared/util.ts": "export const u: number = 42;\n",
        "app/tsconfig.json": jdump({
            "compilerOptions": base_co({"composite": True, "declaration": True}),
            "include": ["src/**/*"],
        }),
        "app/src/main.ts": "import { u } from \"../../shared/util\";\nexport const total: number = u;\n",
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/import-outside-rootdir-then-fix",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": jdump({"name": "w1", "type": "module"}),
                "tsconfig.json": jdump({"compilerOptions": base_co(), "include": ["src/**/*"]}),
                "shared/util.ts": "export const u: number = 42;\n",
                "src/local.ts": "export const u: number = 42;\n",
                "src/app.ts": "import { u } from \"../shared/util\";\nexport const x: number = u;\n",
            },
            "phases": [
                {"name": "initial_ts6059", "edits": None, "node_check": None},
                {
                    "name": "switch_to_local",
                    "edits": {
                        "src/app.ts": "import { u } from \"./local.js\";\nexport const x: number = u;\n",
                    },
                    "node_check": (
                        "const m = await import('./dist/app.js');"
                        "console.log(JSON.stringify({ x: m.x }));"
                    ),
                },
            ],
        },
        {
            "id": "watch/multi-import-drop-first-importer",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": jdump({"compilerOptions": base_co({"noEmit": True}), "include": ["src/**/*"]}),
                "shared/util.ts": "export const u: number = 42;\n",
                "src/a.ts": "import { u } from \"../shared/util\";\nexport const a: number = u;\n",
                "src/b.ts": "import { u } from \"../shared/util\";\nexport const b: number = u;\n",
            },
            "phases": [
                {"name": "initial_two_importers", "edits": None, "node_check": None},
                {
                    "name": "drop_first_importer",
                    "edits": {
                        "src/a.ts": "export const a: number = 1;\n",
                    },
                    "node_check": None,
                },
            ],
        },
        {
            "id": "watch/config-rootdir-relax",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "tsconfig.json": jdump({"compilerOptions": base_co({"noEmit": True}), "include": ["src/**/*"]}),
                "shared/util.ts": "export const u: number = 42;\n",
                "src/app.ts": "import { u } from \"../shared/util\";\nexport const x: number = u;\n",
            },
            "phases": [
                {"name": "initial_ts6059", "edits": None, "node_check": None},
                {
                    "name": "relax_rootdir",
                    "edits": {
                        "tsconfig.json": jdump({
                            "compilerOptions": base_co({"noEmit": True, "rootDir": "."}),
                            "include": ["src/**/*"],
                        }),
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
    return extract_diagnostic_lines(tail)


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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g45-{name}-{case['name']}-"))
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
                    diags = extract_diagnostic_lines(combined)
                    pretty_out = norm_out.strip() if step.get("check_pretty") else None
                    emitted = collect_emitted_contents(work_dir)
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "pretty_output": pretty_out,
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
                    "classic_pretty": c["pretty_output"],
                    "native_pretty": n["pretty_output"],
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
                if step.get("check_pretty"):
                    if h["pretty_output"] != c["pretty_output"] and h["pretty_output"] != n["pretty_output"]:
                        reasons.append(
                            f"pretty mismatch: home={h['pretty_output']!r} classic={c['pretty_output']!r} native={n['pretty_output']!r}"
                        )
                else:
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
        "mode": "matrix",
        "controls_only": args.controls_only,
        "compilers": compilers,
        "passed": len(failures) == 0,
        "observations": observations,
        "failures": failures,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"ts6059-rootdir matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g45-watch-{name}-"))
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
    print(f"ts6059-rootdir watch: {len(observations)} observations, {len(failures)} failures")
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
