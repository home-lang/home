#!/usr/bin/env python3
"""Goal 39 differential matrix and watch runner for allowArbitraryExtensions,
noUncheckedSideEffectImports, and preserveSymlinks parity."""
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

CONTROL = Path(__file__).with_name("test-ts-resolution-flags-2-controls.json")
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
        if not p.is_file() or p.is_symlink():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if "node_modules/" in rel or rel.startswith("external/"):
            continue
        if rel.endswith((".js", ".mjs", ".cjs", ".d.ts", ".d.mts", ".d.cts", ".map", ".tsbuildinfo")):
            emitted.append(rel)
    return emitted


def write_fixture(work_dir: Path, files: dict[str, str], symlinks: dict[str, str] | None = None) -> None:
    if work_dir.exists():
        shutil.rmtree(work_dir)
    work_dir.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        p = work_dir / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content.encode("utf-8"))
    if symlinks:
        for link_rel, target_rel in symlinks.items():
            lp = work_dir / link_rel
            lp.parent.mkdir(parents=True, exist_ok=True)
            os.symlink(target_rel, lp)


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


def arbitrary_files() -> dict[str, str]:
    return {
        "package.json": json.dumps({"name": "arb", "type": "module"}) + "\n",
        "src/app.d.css.ts": "declare const styles: { readonly btn: string };\nexport default styles;\n",
        "src/index.ts": "import styles from './app.css';\nexport const cls: string = styles.btn;\n",
    }


def side_effect_files() -> dict[str, str]:
    return {
        "package.json": json.dumps({"name": "se", "type": "module"}) + "\n",
        "src/index.ts": "import './missing.css';\nimport 'missing-pkg';\nexport const ok: number = 1;\n",
    }


def symlink_files(extra_cfg: dict | None = None) -> tuple[dict[str, str], dict[str, str]]:
    files = {
        "app/package.json": json.dumps({"name": "app", "type": "module"}) + "\n",
        "app/tsconfig.json": cfg(extra_cfg or {}, ["src/**/*"]),
        "app/node_modules/shared-dep/package.json": json.dumps({"name": "shared-dep", "types": "index.d.ts"}) + "\n",
        "app/node_modules/shared-dep/index.d.ts": "export declare const origin: 'app-logical';\n",
        "app/src/index.ts": "import { origin } from 'linked-pkg';\nexport const o: 'app-logical' = origin;\n",
        "external/linked-pkg/package.json": json.dumps({"name": "linked-pkg", "types": "index.d.ts"}) + "\n",
        "external/linked-pkg/index.d.ts": "import { origin } from 'shared-dep';\nexport { origin };\n",
        "external/node_modules/shared-dep/package.json": json.dumps({"name": "shared-dep", "types": "index.d.ts"}) + "\n",
        "external/node_modules/shared-dep/index.d.ts": "export declare const origin: 'external-real';\n",
    }
    symlinks = {"app/node_modules/linked-pkg": "../../external/linked-pkg"}
    return files, symlinks


def solution_files() -> dict[str, str]:
    return {
        "package.json": json.dumps({"name": "sol", "type": "module"}) + "\n",
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": cfg({
            "composite": True,
            "declaration": True,
            "allowArbitraryExtensions": True,
            "noUncheckedSideEffectImports": False,
        }, ["src/**/*"]),
        "lib/src/theme.d.css.ts": "declare const theme: { readonly primary: string };\nexport default theme;\n",
        "lib/src/index.ts": (
            "import './side-effect.css';\n"
            "import theme from './theme.css';\n"
            "export const primaryColor: string = theme.primary;\n"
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
                "noUncheckedSideEffectImports": False,
            },
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/main.ts": (
            "import 'uninstalled-polyfill';\n"
            "import { primaryColor } from '../../lib/dist/index.js';\n"
            "export const color: string = primaryColor;\n"
        ),
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(
        group: str,
        name: str,
        steps: list[dict],
        files: dict[str, str],
        symlinks: dict[str, str] | None = None,
        cwd_sub: str | None = None,
    ) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
            "symlinks": symlinks,
            "cwd_sub": cwd_sub,
        })

    # 1. allowArbitraryExtensions default (false) -> TS6263 with leading /
    add("arbitrary", "default-ts6263", [{
        "args": ["--noEmit"],
    }], {
        **arbitrary_files(),
        "tsconfig.json": cfg({}, ["src/**/*"]),
    })

    # 2. allowArbitraryExtensions: true in tsconfig -> clean emit + declaration
    add("arbitrary", "tsconfig-enabled-and-emit", [{
        "args": [],
    }], {
        **arbitrary_files(),
        "tsconfig.json": cfg({"allowArbitraryExtensions": True, "declaration": True}, ["src/**/*"]),
    })

    # 3. CLI --allowArbitraryExtensions overrides tsconfig false + --showConfig
    add("arbitrary", "cli-override-and-showconfig", [
        {
            "args": ["--allowArbitraryExtensions", "--showConfig"],
            "show_config_keys": ["allowArbitraryExtensions"],
        },
        {
            "args": ["--allowArbitraryExtensions", "--noEmit"],
        },
    ], {
        **arbitrary_files(),
        "tsconfig.json": cfg({"allowArbitraryExtensions": False}, ["src/**/*"]),
    })

    # 4. noUncheckedSideEffectImports: false silences unresolved side-effect imports
    add("side-effect", "tsconfig-false-silences", [{
        "args": [],
    }], {
        **side_effect_files(),
        "tsconfig.json": cfg({"noUncheckedSideEffectImports": False}, ["src/**/*"]),
    })

    # 5. noUncheckedSideEffectImports: true reports unresolved side-effect imports
    add("side-effect", "tsconfig-true-reports", [{
        "args": ["--noEmit"],
    }], {
        **side_effect_files(),
        "tsconfig.json": cfg({"noUncheckedSideEffectImports": True}, ["src/**/*"]),
    })

    # 6. CLI --noUncheckedSideEffectImports false overrides tsconfig true + --showConfig
    add("side-effect", "cli-false-overrides-and-showconfig", [
        {
            "args": ["--noUncheckedSideEffectImports", "false", "--showConfig"],
            "show_config_keys": ["noUncheckedSideEffectImports"],
        },
        {
            "args": ["--noUncheckedSideEffectImports", "false", "--noEmit"],
        },
    ], {
        **side_effect_files(),
        "tsconfig.json": cfg({"noUncheckedSideEffectImports": True}, ["src/**/*"]),
    })

    # 7. preserveSymlinks default (false) follows realpath -> external/node_modules/shared-dep
    sfiles_def, slinks_def = symlink_files({})
    add("symlinks", "default-follows-realpath", [{
        "args": ["--noEmit"],
    }], sfiles_def, symlinks=slinks_def, cwd_sub="app")

    # 8. preserveSymlinks: true in tsconfig keeps logical path -> app/node_modules/shared-dep
    sfiles_true, slinks_true = symlink_files({"preserveSymlinks": True})
    add("symlinks", "tsconfig-preserve-true", [{
        "args": ["--noEmit"],
    }], sfiles_true, symlinks=slinks_true, cwd_sub="app")

    # 9. CLI --preserveSymlinks overrides tsconfig false + --showConfig
    sfiles_cli, slinks_cli = symlink_files({"preserveSymlinks": False})
    add("symlinks", "cli-preserve-and-showconfig", [
        {
            "args": ["--preserveSymlinks", "--showConfig"],
            "show_config_keys": ["preserveSymlinks"],
        },
        {
            "args": ["--preserveSymlinks", "--noEmit"],
        },
    ], sfiles_cli, symlinks=slinks_cli, cwd_sub="app")

    # 10. --listFiles reflects real path vs logical symlink path
    sfiles_lf, slinks_lf = symlink_files({})
    add("symlinks", "list-files-real-vs-preserved", [
        {
            "args": ["--listFiles", "--noEmit"],
            "list_files_needle": "<ROOT>/external/linked-pkg/index.d.ts",
        },
        {
            "args": ["--preserveSymlinks", "--listFiles", "--noEmit"],
            "list_files_needle": "<ROOT>/app/node_modules/linked-pkg/index.d.ts",
        },
    ], sfiles_lf, symlinks=slinks_lf, cwd_sub="app")

    # 11. Incremental cold -> toggle noUncheckedSideEffectImports false -> true -> warm invalidates cleanly
    add("incremental", "side-effect-toggle-invalidates", [
        {"args": []},
        {
            "args": [],
            "edits": {
                "tsconfig.json": cfg({"incremental": True, "noUncheckedSideEffectImports": True}, ["src/**/*"]),
            },
        },
    ], {
        **side_effect_files(),
        "tsconfig.json": cfg({"incremental": True, "noUncheckedSideEffectImports": False}, ["src/**/*"]),
    })

    # 12. Solution -b composite using allowArbitraryExtensions + noUncheckedSideEffectImports: false
    add("build", "solution-composite-flags", [
        {"args": ["-b"]},
        {"args": ["-b", "--force"]},
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    sfiles_w, slinks_w = symlink_files({"preserveSymlinks": False})
    return [
        {
            "id": "watch/arbitrary-ext-edit-and-recover",
            "args": ["--watch", "--preserveWatchOutput", "--noEmit"],
            "files": {
                **arbitrary_files(),
                "tsconfig.json": cfg({"allowArbitraryExtensions": True}, ["src/**/*"]),
            },
            "symlinks": None,
            "cwd_sub": None,
            "phases": [
                {"name": "initial_clean", "edits": None},
                {
                    "name": "break_css_dts_type",
                    "edits": {"src/app.d.css.ts": "declare const styles: { readonly btn: number };\nexport default styles;\n"},
                },
                {
                    "name": "recover_css_dts_type",
                    "edits": {"src/app.d.css.ts": "declare const styles: { readonly btn: string };\nexport default styles;\n"},
                },
            ],
        },
        {
            "id": "watch/toggle-no-unchecked-side-effect",
            "args": ["--watch", "--preserveWatchOutput", "--noEmit"],
            "files": {
                **side_effect_files(),
                "tsconfig.json": cfg({"noUncheckedSideEffectImports": True}, ["src/**/*"]),
            },
            "symlinks": None,
            "cwd_sub": None,
            "phases": [
                {"name": "initial_error", "edits": None},
                {
                    "name": "disable_clean",
                    "edits": {"tsconfig.json": cfg({"noUncheckedSideEffectImports": False}, ["src/**/*"])},
                },
                {
                    "name": "reenable_error",
                    "edits": {"tsconfig.json": cfg({"noUncheckedSideEffectImports": True}, ["src/**/*"])},
                },
            ],
        },
        {
            "id": "watch/toggle-preserve-symlinks",
            "args": ["--watch", "--preserveWatchOutput", "--noEmit"],
            "files": sfiles_w,
            "symlinks": slinks_w,
            "cwd_sub": "app",
            "phases": [
                {"name": "initial_real_error", "edits": None},
                {
                    "name": "enable_preserve_clean",
                    "edits": {"app/tsconfig.json": cfg({"preserveSymlinks": True}, ["src/**/*"])},
                },
                {
                    "name": "disable_preserve_error",
                    "edits": {"app/tsconfig.json": cfg({"preserveSymlinks": False}, ["src/**/*"])},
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g39-{name}-{case['name']}-"))
            try:
                write_fixture(work_dir, case["files"], case.get("symlinks"))
                cwd = (work_dir / case["cwd_sub"]) if case.get("cwd_sub") else work_dir
                for idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        apply_edits(work_dir, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=cwd,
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
                    list_files_hit = None
                    if step.get("list_files_needle"):
                        list_files_hit = step["list_files_needle"] in norm_out.splitlines()
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "emitted": emitted,
                        "show_config_subset": show_cfg_subset,
                        "list_files_hit": list_files_hit,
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
                    "classic_list_files_hit": c["list_files_hit"],
                    "native_list_files_hit": n["list_files_hit"],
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
                if step.get("list_files_needle"):
                    if h["list_files_hit"] != c["list_files_hit"] and h["list_files_hit"] != n["list_files_hit"]:
                        reasons.append(
                            f"list_files_hit mismatch: home={h['list_files_hit']} classic={c['list_files_hit']} native={n['list_files_hit']}"
                        )
                    if not h["list_files_hit"]:
                        reasons.append(f"listFiles missing expected line: {step['list_files_needle']}")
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
    print(f"resolution-flags-2 matrix: {len(observations)} observations, {len(failures)} failures")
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
            work_dir = Path(tempfile.mkdtemp(prefix=f"g39-watch-{name}-"))
            proc: subprocess.Popen | None = None
            try:
                write_fixture(work_dir, case["files"], case.get("symlinks"))
                cwd = (work_dir / case["cwd_sub"]) if case.get("cwd_sub") else work_dir
                proc = subprocess.Popen(
                    [exe, *case["args"]],
                    cwd=cwd,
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
    print(f"resolution-flags-2 watch: {len(observations)} observations, {len(failures)} failures")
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
