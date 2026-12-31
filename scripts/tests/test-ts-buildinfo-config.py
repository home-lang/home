#!/usr/bin/env python3
"""Differential build-info configuration lifecycles (installed tsc 5.7.3 / TSgo 7.0.2).

Run from outside every fixture project. Capture streams, exact artifacts, saved
state and timestamps before asserting; no SDK downloads or external delegation.
Home's pending IDs mean full re-emit. Reference partial-emit masks and signature
algorithms are intentionally not equated with Home's simplified cache schema.
"""
from __future__ import annotations

import argparse
import copy
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from _ts_exit_contract import no_emit_error_exit
from proc import run_process_group as _run_process_group

WRONG = 'export const x: number = "wrong";\n'
CORRECT = 'export const x: number = 1;\n'
COMMON = {"composite": True, "strict": True, "target": "ESNext",
          "module": "ESNext", "noEmitOnError": True}
CASES = {
    "named-config": {"config": "project/config.build.json", "info": "project/config.build.tsbuildinfo"},
    "custom-relative": {"options": {"tsBuildInfoFile": ".cache/state.tsbuildinfo"}, "info": "project/.cache/state.tsbuildinfo"},
    "custom-absolute": {"options": {"tsBuildInfoFile": "$ROOT/cache/state.tsbuildinfo"}, "info": "cache/state.tsbuildinfo"},
    "named-outdir": {"config": "project/config.build.json", "options": {"outDir": "dist"}, "info": "project/dist/config.build.tsbuildinfo"},
    "rootdir-outdir": {"config": "project/config.build.json", "options": {"rootDir": "src", "outDir": "dist"}, "source": "src/main.ts", "info": "project/config.build.tsbuildinfo"},
    "inherited-path": {"base": {"tsBuildInfoFile": "cache/base.tsbuildinfo"}, "info": "settings/cache/base.tsbuildinfo"},
    "inherited-output": {"base": {"outDir": "../artifacts", "rootDir": "../project"}, "source": "src/main.ts", "info": "artifacts/tsconfig.tsbuildinfo"},
    "absolute-output": {"options": {"outDir": "$ROOT/artifacts", "declarationDir": "$ROOT/types"}, "source": "src/main.ts", "info": "artifacts/tsconfig.tsbuildinfo"},
    "cli-output": {"options": {"outDir": "dist"}, "cli_output": True, "info": "override/tsconfig.tsbuildinfo"},
    "noemit-composite": {"options": {"noEmit": True}, "noemit": True},
    "noemit-incremental": {"options": {"noEmit": True, "composite": False, "incremental": True}, "noemit": True},
    "multi-file": {"second": True},
    "multi-output": {"second": True, "source": "src/main.ts", "second_path": "src/nested/other.ts", "options": {"outDir": "dist"}, "info": "project/dist/tsconfig.tsbuildinfo"},
    "incremental-output": {"second": True, "source": "src/main.ts", "second_path": "src/nested/other.ts", "options": {"composite": False, "incremental": True, "declaration": True, "outDir": "dist"}, "info": "project/dist/tsconfig.tsbuildinfo"},
    "buildinfo-change": {"options": {"tsBuildInfoFile": ".cache/state.tsbuildinfo"}, "move_info": True, "info": "project/.cache/state.tsbuildinfo"},
    "output-change": {"options": {"outDir": "dist", "tsBuildInfoFile": ".cache/state.tsbuildinfo"}, "move_output": True, "info": "project/.cache/state.tsbuildinfo"},
    "root-change": {"options": {"rootDir": "src", "outDir": "dist", "tsBuildInfoFile": ".cache/state.tsbuildinfo"}, "source": "src/main.ts", "move_root": True, "info": "project/.cache/state.tsbuildinfo"},
    "config-change": {"options": {"strictNullChecks": False}, "config_change": True},
    "inherited-change": {"base": {"strictNullChecks": False}, "config_change": True},
}


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_json(path: Path, data: object) -> None:
    path.write_text(json.dumps(data, indent=2) + "\n")


def file_state(directory: Path) -> dict:
    return {str(p.relative_to(directory)): {"sha256": digest(p), "mtime_ns": p.stat().st_mtime_ns}
            for p in directory.rglob("*") if p.is_file()}


def saved_state(info: dict, info_path: Path, directory: Path, engine: str) -> dict:
    def name(file_id: int) -> str:
        path = Path(info["fileNames"][file_id - 1])
        origin = directory if engine == "home" else info_path.parent
        return str((origin / path).resolve().relative_to(directory))

    def owned(file_id: int) -> bool:
        path = Path(info["fileNames"][file_id - 1])
        origin = directory if engine == "home" else info_path.parent
        return (origin / path).resolve().is_relative_to(directory)

    diagnostics = []
    for entry in info.get("semanticDiagnosticsPerFile", []):
        if not isinstance(entry, list):
            continue
        for d in entry[1]:
            start = d["pos"] if engine == "native" else d["start"]
            length = d["end"] - start if engine == "native" else d["length"]
            if engine == "native":
                assert d["messageKey"] == "Type_0_is_not_assignable_to_type_1_2322", d
                message = "Type '%s' is not assignable to type '%s'." % tuple(d["messageArgs"])
            else:
                message = d["messageText"]
            diagnostics.append([name(entry[0]), d["code"], d["category"], start, length, message])
    pending = [name(v[0] if isinstance(v, list) else v)
               for v in info.get("affectedFilesPendingEmit", [])]
    emit_signatures = [name(v[0] if isinstance(v, list) else v) for v in info.get("emitSignatures", [])]
    roots = []
    for v in info.get("root", []):
        ids = range(v[0], v[1] + 1) if isinstance(v, list) else [v]
        roots.extend(name(i) for i in ids if owned(i))
    return {"diagnostics": sorted(diagnostics), "pending": sorted(pending), "emit_signatures": sorted(emit_signatures), "roots": sorted(roots)}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("home", "classic", "native", "output"):
        parser.add_argument("--" + name, required=True, type=Path)
    parser.add_argument("--case", choices=tuple(CASES), action="append")
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(Path(__file__), root / "runner.py")
    compilers = {name: getattr(args, name).resolve() for name in ("home", "classic", "native")}
    identities = {}
    for name, command in compilers.items():
        result = _run_process_group([str(command), "--version"], capture_output=True, text=True, timeout=15)
        identities[name] = {"path": str(command), "sha256": digest(command), "version": result.stdout}
        assert result.returncode == 0 and not result.stderr, result
        if name != "home":
            assert result.stdout.strip() == ("Version 5.7.3" if name == "classic" else "Version 7.0.2"), identities
    identities["classic"]["implementation_sha256"] = digest(compilers["classic"].parent.parent / "lib/_tsc.js")
    write_json(root / "compilers.json", identities)
    rows = []
    for case in args.case or CASES:
        spec = CASES[case]
        for mode in (("project",) if spec.get("cli_output") else ("project", "build")):
            results = {}
            for engine, exe in compilers.items():
                directory = root / case / mode / engine
                directory.mkdir(parents=True)
                config = directory / spec.get("config", "project/tsconfig.json")
                config.parent.mkdir(parents=True)
                source = config.parent / spec.get("source", "main.ts")
                source.parent.mkdir(parents=True, exist_ok=True)
                settings = {**COMMON, **copy.deepcopy(spec.get("options", {}))}
                for key, value in settings.items():
                    if isinstance(value, str):
                        settings[key] = value.replace("$ROOT", str(directory))
                config_value = {"compilerOptions": settings, "files": [str(source.relative_to(config.parent))]}
                sources = [str(source.relative_to(directory))]
                if spec.get("second"):
                    second = config.parent / spec.get("second_path", "other.ts")
                    second.parent.mkdir(parents=True, exist_ok=True)
                    second.write_text('export const other: number = 2;\n')
                    config_value["files"].append(str(second.relative_to(config.parent)))
                    sources.append(str(second.relative_to(directory)))
                base_settings = copy.deepcopy(spec.get("base", {}))
                if "base" in spec:
                    base = directory / "settings/base.json"
                    base.parent.mkdir()
                    write_json(base, {"compilerOptions": base_settings})
                    config_value["extends"] = "../settings/base.json"
                phases = ["error", "unchanged-error", "corrected", "unchanged"]
                if spec.get("noemit"):
                    phases = ["noemit-error", "noemit-corrected", "noemit-unchanged", "enable-emit", "unchanged", "disable-emit", "reenable-emit", "unchanged-again"]
                if spec.get("config_change"):
                    phases = ["loose", "strict", "unchanged-error", "recovered", "unchanged"]
                if spec.get("move_output") or spec.get("move_root") or spec.get("move_info"):
                    phases = ["initial", "move", "unchanged"]
                if case == "incremental-output":
                    phases += ["explicit-root", "unchanged-explicit"]
                results[engine] = {}
                expected_outputs = {}
                previous_signatures = {}
                expected_info_files = set()
                for phase in phases:
                    if phase in ("error", "noemit-error"):
                        source.write_text(WRONG)
                    elif phase in ("corrected", "noemit-corrected", "recovered", "initial"):
                        source.write_text(CORRECT)
                    elif phase == "loose":
                        source.write_text('export const x: number = null;\n')
                    if phase in ("enable-emit", "reenable-emit"):
                        settings["noEmit"] = False
                    if phase == "disable-emit":
                        settings["noEmit"] = True
                        source.write_text('export const x: number = 3;\n')
                    if phase == "explicit-root":
                        settings["rootDir"] = "src"
                    if phase == "move":
                        if spec.get("move_info"):
                            settings["tsBuildInfoFile"] = ".cache/moved.tsbuildinfo"
                        else:
                            settings["outDir" if spec.get("move_output") else "rootDir"] = "moved" if spec.get("move_output") else "."
                    if phase == "strict":
                        if case == "inherited-change":
                            base_settings["strictNullChecks"] = True
                            write_json(base, {"compilerOptions": base_settings})
                        else:
                            settings["strictNullChecks"] = True
                    if not ("unchanged" in phase or case == "inherited-change" and phase == "strict"):
                        write_json(config, config_value)
                    before = file_state(directory)
                    inputs = {str(config.relative_to(directory)), *sources}
                    if "base" in spec:
                        inputs.add("settings/base.json")
                    invocation = [str(exe), "-p" if mode == "project" else "--build", str(config.relative_to(directory)), "--pretty", "false"]
                    if spec.get("cli_output"):
                        invocation += ["--outDir", "override", "--declarationDir", "types-override"]
                    run = _run_process_group(invocation, cwd=directory, capture_output=True, text=True, timeout=45)
                    after = file_state(directory)
                    capture = root / "captures" / case / mode / engine / phase
                    capture.mkdir(parents=True)
                    row = {"case": case, "mode": mode, "engine": engine, "phase": phase, "command": invocation,
                           "cwd": str(directory), "exit": run.returncode, "stdout": run.stdout, "stderr": run.stderr,
                           "before": before, "after": after, "capture": str(capture.relative_to(root))}
                    rows.append(row)
                    write_json(capture / "run.json", row)
                    write_json(root / "summary.json", rows)
                    artifacts = sorted(set(after) - inputs)
                    for name in after:
                        target = capture / name
                        target.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(directory / name, target)
                    assert all(before[n] == after[n] for n in inputs), (case, mode, phase, engine, "modified input")
                    expected_info = spec.get("info", "project/tsconfig.tsbuildinfo")
                    if case == "incremental-output" and phase in ("explicit-root", "unchanged-explicit"):
                        expected_info = "project/tsconfig.tsbuildinfo"
                    if spec.get("move_info") and phase != "initial":
                        expected_info = "project/.cache/moved.tsbuildinfo"
                    expected_info_files.add(expected_info)
                    assert [n for n in artifacts if n.endswith(".tsbuildinfo")] == sorted(expected_info_files), (case, mode, phase, engine, artifacts)
                    info_path = directory / expected_info
                    info = json.loads(info_path.read_text())
                    state = saved_state(info, info_path, directory, engine)
                    signatures = {}
                    for i, name in enumerate(info["fileNames"]):
                        entry = info["fileInfos"][str(i)] if isinstance(info["fileInfos"], dict) else info["fileInfos"][i]
                        if isinstance(entry, dict) and entry.get("signature"):
                            signatures[name] = entry["signature"]
                    if phase == "disable-emit" and settings.get("composite"):
                        main_name = next(n for n in info["fileNames"] if n.endswith("main.ts"))
                        assert main_name in previous_signatures and signatures.get(main_name) == previous_signatures[main_name], (case, mode, engine, "lost retained declaration signature")
                    previous_signatures = signatures
                    row["state"] = state
                    outputs = {n: (directory / n).read_text() for n in artifacts if n not in expected_info_files}
                    row["outputs"] = outputs
                    native_layout_error = engine == "native" and case == "incremental-output" and phase not in ("explicit-root", "unchanged-explicit")
                    if not (phase in ("error", "unchanged-error", "noemit-error", "strict") or settings.get("noEmit", False) or native_layout_error):
                        effective = {**base_settings, **settings}
                        if spec.get("cli_output"):
                            effective["outDir"] = "override"
                            effective["declarationDir"] = "types-override"
                        root_dir = ((base.parent if "rootDir" in base_settings and "rootDir" not in settings else config.parent) / effective["rootDir"]).resolve() if "rootDir" in effective else (
                            config.parent if effective.get("composite") else source.parent)
                        for input_name in sources:
                            input_path = directory / input_name
                            for suffix in ([".js", ".d.ts"] if effective.get("composite") or effective.get("declaration") else [".js"]):
                                option = "declarationDir" if suffix == ".d.ts" and "declarationDir" in effective else "outDir"
                                if option in effective:
                                    # Inherited paths are relative to settings/base.json.
                                    origin = base.parent if option in base_settings and option not in settings else config.parent
                                    if spec.get("cli_output") and option in ("outDir", "declarationDir"):
                                        origin = directory
                                    target = (origin / effective[option] / input_path.relative_to(root_dir)).with_suffix(suffix)
                                else:
                                    target = input_path.with_suffix(suffix)
                                symbol = "other" if input_path != source else "x"
                                value = "2" if symbol == "other" else ("null" if phase == "loose" else "3" if phase in ("reenable-emit", "unchanged-again") else "1")
                                expected_outputs[str(target.resolve().relative_to(directory))] = (
                                    f"export declare const {symbol}: number;\n" if suffix == ".d.ts" else f"export const {symbol} = {value};\n")
                    assert outputs == expected_outputs, (case, mode, phase, engine, outputs, expected_outputs)
                    error_phase = phase in ("error", "unchanged-error", "noemit-error", "strict") or native_layout_error
                    noemit = settings.get("noEmit", False)
                    expected_exit = (no_emit_error_exit(engine) if mode == "project" and noemit else 1) if error_phase else 0
                    assert run.returncode == expected_exit and not run.stderr, (case, mode, phase, engine, run)
                    assert bool(run.stdout) == error_phase, (case, mode, phase, engine, run.stdout)
                    assert state["roots"] == sorted(sources), (case, mode, phase, engine, state)
                    assert bool(state["diagnostics"]) == (error_phase and not native_layout_error), (case, mode, phase, engine, state)
                    if native_layout_error:
                        row["reference_difference"] = "Native 7 requires explicit rootDir when the inferred source directory differs from the config directory (TS5011); classic 5.7 and Home infer it."
                        option_line = next(i for i, line in enumerate(config.read_text().splitlines(), 1) if '"outDir":' in line)
                        assert run.stdout == (
                            f"project/tsconfig.json({option_line},5): error TS5011: The common source directory of 'tsconfig.json' is './src'. The 'rootDir' setting must be explicitly set to this or another path to adjust your output's file layout.\n"
                            "  Visit https://aka.ms/ts6 for migration information.\n"), run.stdout
                        assert info.get("errors") is True and not outputs, info
                        assert state["pending"] == sorted(sources), state
                    elif error_phase:
                        message_type = "null" if spec.get("config_change") else "string"
                        assert state["diagnostics"] == [[sources[0], 2322, 1, 13, 1, f"Type '{message_type}' is not assignable to type 'number'."]], state
                    else:
                        assert not info.get("errors") and not info.get("hasErrors"), info
                    # Every source starts pending; later reference compilers may
                    # retain only changed sources. Compare source IDs below.
                    if phase in ("error", "noemit-error", "noemit-corrected", "noemit-unchanged"):
                        assert state["pending"] == sorted(sources), (case, mode, phase, engine, state)
                    if not error_phase and not noemit:
                        assert not state["emit_signatures"], (case, mode, phase, engine, state)
                        assert not state["pending"], (case, mode, phase, engine, state)
                    if phase in ("unchanged", "unchanged-again", "unchanged-explicit", "disable-emit", "strict", "unchanged-error"):
                        assert all(before.get(n) == after[n] for n in outputs), (case, mode, phase, engine, "rewrote retained output")
                    if phase in ("unchanged", "unchanged-again", "unchanged-explicit", "noemit-unchanged") and not native_layout_error:
                        assert before[expected_info] == after[expected_info], (case, mode, phase, engine, "rewrote clean state")
                    if phase in ("error", "noemit-error", "noemit-corrected", "noemit-unchanged"):
                        expected_signatures = sorted(sources) if settings.get("composite") else []
                        assert state["emit_signatures"] == expected_signatures, (case, mode, phase, engine, state)
                    results[engine][phase] = row
                    write_json(root / "summary.json", rows)
            for phase in phases:
                observed = [results[e][phase] for e in compilers]
                for key in ("stdout", "outputs", "state"):
                    if observed[2].get("reference_difference"):
                        # Native's exact TS5011 stream/state/output assertions
                        # above are its contract until rootDir is explicit.
                        assert observed[0][key] == observed[1][key], (case, mode, phase, key, observed)
                        continue
                    assert observed[0][key] == observed[1][key] == observed[2][key], (case, mode, phase, key, [o[key] for o in observed])
            print(f"{case} {mode}: {len(phases) * 3} observations verified", flush=True)
    print(f"{len(rows)} configuration lifecycle observations verified")


if __name__ == "__main__":
    main()
