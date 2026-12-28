#!/usr/bin/env python3
"""Goal 21 differential matrix runner for --showConfig parity and parent-relative include globs."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import tempfile
from pathlib import Path

CONTROL = Path(__file__).with_name("test-ts-show-config-controls.json")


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
    return s


def write_fixture(work_dir: Path, files: dict[str, str | bytes]) -> None:
    if work_dir.exists():
        shutil.rmtree(work_dir)
    work_dir.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        p = work_dir / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(content, bytes):
            p.write_bytes(content)
        else:
            p.write_bytes(content.encode("utf-8"))


def snapshot_files(work_dir: Path) -> set[str]:
    return {
        p.relative_to(work_dir).as_posix()
        for p in work_dir.rglob("*")
        if p.is_file()
    }


def is_four_space_json(text: str) -> bool:
    lines = [ln for ln in text.splitlines() if ln.strip()]
    if len(lines) < 2 or lines[0] != "{" or lines[-1] != "}":
        return False
    for ln in lines[1:-1]:
        lead = len(ln) - len(ln.lstrip(" "))
        if lead == 0 or (lead % 4) != 0:
            return False
    return True


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(group: str, name: str, args: list[str], files: dict[str, str | bytes]) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "args": args,
            "files": files,
        })

    # 1. Basic project: sorted files, relative paths, default exclude
    add("core", "basic-project", ["--showConfig"], {
        "tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ESNext",
                "module": "ESNext",
                "strict": True,
                "rootDir": "src",
                "outDir": "dist",
                "sourceMap": True,
                "declaration": True,
                "declarationMap": True,
            },
            "include": ["src/**/*"],
        }, indent=2) + "\n",
        "src/b.ts": "export const b = 2;\n",
        "src/a.ts": "export const a = 1;\n",
    })

    # 2. Extends inheritance + emit modifiers + implied TS7 defaults
    add("extends", "extends-and-emit-opts", ["--showConfig"], {
        "base.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "NodeNext",
                "moduleResolution": "NodeNext",
                "strict": True,
                "newLine": "crlf",
                "emitBOM": True,
                "stripInternal": True,
                "removeComments": True,
                "inlineSources": True,
                "sourceRoot": "https://example.test/src",
                "mapRoot": "https://example.test/maps",
                "verbatimModuleSyntax": True,
                "isolatedModules": True,
                "lib": ["ES2022", "DOM"],
            },
        }, indent=2) + "\n",
        "tsconfig.json": json.dumps({
            "extends": "./base.json",
            "compilerOptions": {
                "rootDir": "src",
                "outDir": "dist",
                "declaration": True,
                "sourceMap": True,
                "emitBOM": False,
            },
            "include": ["src/**/*"],
            "exclude": ["dist", "tmp"],
        }, indent=2) + "\n",
        "src/index.ts": "export const x: number = 1;\n",
    })

    # 3. CLI overrides merged over tsconfig.json
    add("cli", "cli-overrides", [
        "--showConfig",
        "--target", "ES2022",
        "--module", "commonjs",
        "--strict", "false",
        "--outDir", "custom-out",
        "--noEmit",
        "--newLine", "crlf",
        "--emitBOM",
        "--stripInternal",
    ], {
        "tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ESNext",
                "module": "ESNext",
                "strict": True,
                "outDir": "dist",
                "declaration": True,
            },
            "files": ["src/index.ts"],
        }, indent=2) + "\n",
        "src/index.ts": "export const x = 1;\n",
    })

    # 4. Empty-container solution config with project references
    add("references", "solution-references", ["--showConfig"], {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({
            "compilerOptions": {"composite": True, "rootDir": "src", "outDir": "dist"},
            "include": ["src/**/*"],
        }, indent=2) + "\n",
        "lib/src/index.ts": "export const v = 1;\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {"composite": True, "rootDir": "src", "outDir": "dist"},
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/index.ts": "export const w = 2;\n",
    })

    # 5. Composite + incremental + tsBuildInfoFile + declarationDir default excludes
    add("composite", "composite-incremental", ["--showConfig"], {
        "tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ESNext",
                "module": "ESNext",
                "composite": True,
                "incremental": True,
                "tsBuildInfoFile": "cache/app.tsbuildinfo",
                "rootDir": "src",
                "outDir": "dist",
                "declarationDir": "types",
                "emitDeclarationOnly": True,
                "noCheck": True,
                "noEmitOnError": True,
                "preserveWatchOutput": True,
            },
            "include": ["src/**/*"],
        }, indent=2) + "\n",
        "src/index.ts": "export const z = 3;\n",
    })

    # 6. JSX, paths, rootDirs, customConditions, strict sub-flags
    add("options", "jsx-and-paths", ["--showConfig"], {
        "tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "bundler",
                "jsx": "react-jsx",
                "jsxImportSource": "preact",
                "strict": True,
                "noImplicitAny": False,
                "noUnusedLocals": True,
                "exactOptionalPropertyTypes": True,
                "noUncheckedIndexedAccess": True,
                "paths": {"@/*": ["src/*"]},
                "rootDirs": ["src", "gen"],
                "customConditions": ["development"],
            },
            "files": ["src/index.tsx"],
        }, indent=2) + "\n",
        "src/index.tsx": "export const el = 1;\n",
    })

    # 7. TypeRoots, types, moduleSuffixes, allowJs, checkJs, maxNodeModuleJsDepth
    add("options", "js-and-resolution-arrays", ["--showConfig"], {
        "tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "bundler",
                "allowJs": True,
                "checkJs": True,
                "maxNodeModuleJsDepth": 2,
                "typeRoots": ["typings", "node_modules/@types"],
                "types": ["node"],
                "moduleSuffixes": [".ios", ""],
                "resolveJsonModule": True,
                "allowImportingTsExtensions": True,
                "noEmit": True,
            },
            "include": ["src/**/*"],
        }, indent=2) + "\n",
        "src/app.ts": "export const app = 1;\n",
        "src/util.js": "export const u = 2;\n",
    })

    # 8. Subdirectory config (-p configs/tsconfig.app.json) with ../ parent-relative include
    add("subdir", "subdir-parent-include", ["-p", "configs/tsconfig.app.json", "--showConfig"], {
        "configs/tsconfig.app.json": json.dumps({
            "compilerOptions": {
                "target": "ESNext",
                "module": "ESNext",
                "strict": True,
                "rootDir": "../src",
                "outDir": "../dist",
            },
            "include": ["../src/**/*"],
        }, indent=2) + "\n",
        "src/index.ts": "export const sub = 1;\n",
        "src/nested/helper.ts": "export const helper = 2;\n",
    })

    # 9. Subdirectory config extending parent base config
    add("subdir", "subdir-extends-parent", ["-p", "configs/tsconfig.app.json", "--showConfig"], {
        "tsconfig.base.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "strict": True,
                "declaration": True,
                "sourceMap": True,
            },
        }, indent=2) + "\n",
        "configs/tsconfig.app.json": json.dumps({
            "extends": "../tsconfig.base.json",
            "compilerOptions": {
                "rootDir": "../src",
                "outDir": "../dist",
                "stripInternal": True,
            },
            "include": ["../src/**/*"],
        }, indent=2) + "\n",
        "src/main.ts": "export const mainVal = 42;\n",
    })

    # 10. Response file (@args.rsp) passing --showConfig and overrides
    add("cli", "response-file-showConfig", ["@args.rsp"], {
        "args.rsp": "--showConfig\n--project tsconfig.json\n--declaration\n--sourceMap\n",
        "tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
        }, indent=2) + "\n",
        "src/index.ts": "export const rsp = true;\n",
    })

    # 11. UTF-8 BOM + JSONC comments & trailing commas in tsconfig.json
    add("jsonc", "bom-and-jsonc-showConfig", ["--showConfig"], {
        "tsconfig.json": (
            b"\xef\xbb\xbf"
            b"{\n"
            b"  // Line comment\n"
            b"  \"compilerOptions\": {\n"
            b"    /* Block comment */\n"
            b"    \"target\": \"ES2022\",\n"
            b"    \"module\": \"ESNext\",\n"
            b"    \"strict\": true,\n"
            b"    \"outDir\": \"dist\",\n"
            b"  },\n"
            b"  \"include\": [\"src/**/*\",],\n"
            b"}\n"
        ),
        "src/index.ts": "export const bomOk = 1;\n",
    })

    # 12. No tsconfig.json, positional CLI files + CLI options
    add("cli", "no-config-cli-files", ["--showConfig", "--target", "ES2022", "--strict", "src/index.ts"], {
        "src/index.ts": "export const solo = 1;\n",
    })

    # 13. No tsconfig.json and no positional files -> TS5081
    add("errors", "no-config-cwd", ["--showConfig"], {
        "src/index.ts": "export const orphan = 1;\n",
    })

    # 14. Missing -p config file -> TS5058
    add("errors", "missing-project", ["-p", "missing.json", "--showConfig"], {})

    # 15. --build with --showConfig -> TS5094
    add("errors", "build-with-showConfig", ["--build", "--showConfig"], {
        "tsconfig.json": json.dumps({"compilerOptions": {"composite": True}}, indent=2) + "\n",
    })

    # 16. No matched inputs (native exits 0 with JSON; classic exits 1 with TS18003)
    add("edge", "no-inputs", ["--showConfig"], {
        "tsconfig.json": json.dumps({
            "compilerOptions": {"strict": True},
            "include": ["none/**/*"],
        }, indent=2) + "\n",
    })

    return cases


def compare_row(h_row: dict, c_row: dict, n_row: dict) -> bool:
    for ref in (n_row, c_row):
        if h_row["exit"] != ref["exit"]:
            continue
        if h_row["normalized_stderr"] != ref["normalized_stderr"]:
            continue
        if h_row["emitted_count"] != ref["emitted_count"]:
            continue
        if ref["exit"] == 0:
            if (
                h_row["parsed_json"] is not None
                and ref["parsed_json"] is not None
                and h_row["parsed_json"] == ref["parsed_json"]
                and h_row["four_space_formatted"]
            ):
                return True
        else:
            if h_row["normalized_stdout"] == ref["normalized_stdout"]:
                return True
    return False


def run_matrix(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls: dict = {}
    observations: list[dict] = []
    failures: list[dict] = []

    with tempfile.TemporaryDirectory(prefix="home-show-config-") as tmp_root_str:
        work_root = Path(tmp_root_str)
        for case in matrix_cases():
            eng_rows: dict[str, dict] = {}
            for eng, exe in engines:
                wd = work_root / f"{case['id'].replace('/', '__')}__{eng}"
                write_fixture(wd, case["files"])
                before_files = snapshot_files(wd)
                proc = _run_process_group(
                    [exe, *case["args"]],
                    cwd=wd,
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                after_files = snapshot_files(wd)
                emitted = sorted(after_files - before_files)
                norm_out = normalize_output(proc.stdout, wd)
                norm_err = normalize_output(proc.stderr, wd)
                parsed = None
                four_space = False
                if proc.returncode == 0:
                    try:
                        parsed = json.loads(norm_out)
                        four_space = is_four_space_json(norm_out)
                    except Exception:
                        parsed = None
                row = {
                    "case": case["id"],
                    "step": 0,
                    "engine": eng,
                    "args": case["args"],
                    "exit": proc.returncode,
                    "normalized_stdout": norm_out,
                    "normalized_stderr": norm_err,
                    "parsed_json": parsed,
                    "four_space_formatted": four_space,
                    "emitted_count": len(emitted),
                }
                observations.append(row)
                eng_rows[eng] = row

            if args.controls_only:
                controls.setdefault("matrix", {})[case["id"]] = {
                    "classic": eng_rows["classic"],
                    "native": eng_rows["native"],
                }
            else:
                c_row = eng_rows["classic"]
                n_row = eng_rows["native"]
                h_row = eng_rows["home"]
                if not compare_row(h_row, c_row, n_row):
                    failures.append({
                        "case": case["id"],
                        "step": 0,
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


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--home")
    parser.add_argument("--classic", required=True)
    parser.add_argument("--native", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--controls-only", action="store_true")
    args = parser.parse_args()
    if not args.controls_only and not args.home:
        parser.error("--home is required unless --controls-only is set")
    if args.home:
        args.home = os.path.abspath(args.home)
    args.classic = os.path.abspath(args.classic)
    args.native = os.path.abspath(args.native)
    run_matrix(args)


if __name__ == "__main__":
    main()
