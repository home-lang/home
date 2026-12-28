#!/usr/bin/env python3
"""Compare incremental noEmitOnError lifecycles with both installed TypeScript SDKs."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group


WRONG = 'export const x: number = "wrong";\n'
CORRECT = 'export const x: number = 1;\n'
SYNTAX = 'export const x = ;\n'
OPTIONS = {"strict": True, "noEmitOnError": True, "target": "ESNext", "module": "ESNext"}


def diagnostic_records(info: dict) -> list[dict]:
    return [diagnostic
            for entry in info.get("semanticDiagnosticsPerFile", [])
            if isinstance(entry, list) and len(entry) > 1
            for diagnostic in entry[1]]


def artifacts(directory: Path) -> list[str]:
    return sorted(str(path.relative_to(directory)) for path in directory.rglob("*")
                  if path.is_file() and path.name not in {"main.ts", "tsconfig.json"})


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def file_state(directory: Path) -> dict:
    return {str(path.relative_to(directory)): {
        "sha256": digest(path), "mtime_ns": path.stat().st_mtime_ns}
        for path in directory.rglob("*") if path.is_file()}


def write_json(path: Path, value: object) -> None:
    path.write_text(json.dumps(value, indent=2) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", required=True, type=Path)
    parser.add_argument("--classic", required=True, type=Path)
    parser.add_argument("--native", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--mode", choices=("build", "project"), default="build")
    parser.add_argument("--profile", choices=("composite", "incremental", "both"), default="both")
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    compilers = {"home": args.home.resolve(), "classic": args.classic.resolve(),
                 "native": args.native.resolve()}
    identities = {}
    for name, command in compilers.items():
        result = _run_process_group([str(command), "--version"], capture_output=True,
                                text=True, timeout=15)
        identities[name] = {"path": str(command), "sha256": digest(command),
                            "exit": result.returncode, "stdout": result.stdout,
                            "stderr": result.stderr}
        write_json(root / "compilers.json", identities)
        assert result.returncode == 0, (name, result)
        if name != "home":
            prefix = "Version 5." if name == "classic" else "Version 7."
            assert result.stdout.strip().startswith(prefix), (name, result)
    classic_library = compilers["classic"].parent.parent / "lib" / "_tsc.js"
    if classic_library.exists():
        identities["classic"]["implementation_sha256"] = digest(classic_library)
        write_json(root / "compilers.json", identities)

    observations = []
    profiles = ("composite", "incremental") if args.profile == "both" else (args.profile,)
    for profile in profiles:
        for case, source in (("semantic", WRONG), ("syntax", SYNTAX)):
            for engine in compilers:
                directory = root / profile / case / engine
                directory.mkdir(parents=True)
                (directory / "main.ts").write_text(source)
                write_json(directory / "tsconfig.json", {
                    "compilerOptions": {**OPTIONS, profile: True}, "files": ["main.ts"]})

            phases = ["initial-error", "unchanged-error", "corrected", "unchanged-clean"]
            if args.mode == "project":
                # Rewriting a source while retaining its timestamp must still
                # invalidate the cache. Existing outputs remain on an error.
                phases += ["changed-error", "recovered"]
            for phase in phases:
                streams = {}
                emitted = {}
                for engine, command in compilers.items():
                    directory = root / profile / case / engine
                    if phase in ("corrected", "recovered"):
                        (directory / "main.ts").write_text(CORRECT)
                    elif phase == "changed-error":
                        source_path = directory / "main.ts"
                        stat = source_path.stat()
                        source_path.write_text(source)
                        os.utime(source_path, ns=(stat.st_atime_ns, stat.st_mtime_ns))
                    before = file_state(directory)
                    previous_info = json.loads((directory / "tsconfig.tsbuildinfo").read_text()) if "tsconfig.tsbuildinfo" in before else None
                    mode_args = ["--build", "tsconfig.json"] if args.mode == "build" else ["-p", "tsconfig.json"]
                    invocation = [str(command), *mode_args, "--pretty", "false"]
                    result = _run_process_group(invocation, cwd=directory, capture_output=True,
                                            text=True, timeout=45)
                    streams[engine] = (result.returncode, result.stdout, result.stderr)
                    after = file_state(directory)
                    capture = root / "captures" / profile / case / phase / engine
                    capture.mkdir(parents=True)
                    (capture / "stdout.txt").write_text(result.stdout)
                    (capture / "stderr.txt").write_text(result.stderr)
                    write_json(capture / "run.json", {"command": invocation, "cwd": str(directory),
                                                     "exit": result.returncode, "before": before,
                                                     "after": after})
                    for name in artifacts(directory):
                        target = capture / name
                        target.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(directory / name, target)
                    # Record evidence before assertions, including failed runs.
                    observation = {"mode": args.mode, "profile": profile, "case": case,
                                   "phase": phase, "engine": engine, "exit": result.returncode,
                                   "stdout": result.stdout, "stderr": result.stderr,
                                   "capture": str(capture.relative_to(root))}
                    observations.append(observation)
                    write_json(root / "summary.json", observations)
                    for name in ("main.ts", "tsconfig.json"):
                        assert before[name] == after[name], (case, phase, engine, "modified input", name)
                    info_path = directory / "tsconfig.tsbuildinfo"
                    assert info_path.exists(), (profile, case, phase, engine, "missing build info", streams[engine])
                    info = json.loads(info_path.read_text())
                    found = artifacts(directory)
                    error_phase = phase.endswith("error")
                    outputs = ["main.d.ts", "main.js"] if profile == "composite" else ["main.js"]
                    expected_files = ["tsconfig.tsbuildinfo"]
                    if not error_phase or phase == "changed-error":
                        expected_files = sorted([*outputs, *expected_files])
                    assert found == expected_files, (profile, case, phase, engine, found)
                    records = diagnostic_records(info)
                    pending = bool(info.get("affectedFilesPendingEmit"))
                    signatures = bool(info.get("emitSignatures"))
                    # Following a clean build, native 7 leaves no pending-emit
                    # list for a syntax failure. Classic 5.7 keeps it, with an
                    # old declaration signature distinct from its new inferred
                    # signature. Home conservatively keeps suppressed outputs
                    # pending and retains the last actual declaration shape.
                    # This explicit schema difference does not waive any
                    # diagnostic, exit, output-content or timestamp check.
                    changed_syntax = phase == "changed-error" and case == "syntax"
                    expected_pending = error_phase and not (changed_syntax and engine == "native")
                    expected_signatures = error_phase and profile == "composite" and (
                        phase != "changed-error" or (case == "syntax" and engine == "classic"))
                    assert pending == expected_pending, (profile, case, phase, engine, "pending", info)
                    assert signatures == expected_signatures, (profile, case, phase, engine, "signatures", info)
                    if profile == "composite" and phase == "changed-error":
                        def main_signature(state: dict) -> str | None:
                            index = next(i for i, name in enumerate(state["fileNames"])
                                         if Path(name).name == "main.ts")
                            entry = state["fileInfos"][str(index)] if isinstance(state["fileInfos"], dict) else state["fileInfos"][index]
                            return entry.get("signature") if isinstance(entry, dict) else entry
                        prior_signature = main_signature(previous_info)
                        assert isinstance(prior_signature, str) and prior_signature, (engine, previous_info)
                        if changed_syntax and engine == "classic":
                            assert any(isinstance(entry, list) and entry[1] == prior_signature
                                       for entry in info["emitSignatures"]), info
                        else:
                            assert main_signature(info) == prior_signature, (engine, info)
                    if case == "semantic" and error_phase:
                        assert len(records) == 1 and records[0]["code"] == 2322, (engine, records)
                        assert records[0]["category"] == 1, (engine, records)
                        if engine == "native":
                            assert (records[0]["pos"], records[0]["end"]) == (13, 14), records
                            assert records[0]["messageKey"] == "Type_0_is_not_assignable_to_type_1_2322", records
                            assert records[0]["messageArgs"] == ["string", "number"], records
                        else:
                            assert (records[0]["start"], records[0]["length"]) == (13, 1), records
                            assert records[0]["messageText"] == "Type 'string' is not assignable to type 'number'.", records
                    else:
                        assert not records, (profile, case, phase, engine, records)
                    if case == "syntax" and error_phase:
                        assert info.get("errors") is True, (engine, info)
                    if not error_phase:
                        assert not info.get("errors") and not info.get("hasErrors"), (engine, info)
                        emitted[engine] = {name: (directory / name).read_bytes() for name in outputs}
                    if phase in ("unchanged-clean", "changed-error"):
                        assert all(after[name] == before[name] for name in outputs), (engine, phase, before, after)
                    observation.update({"artifacts": found, "pending": pending,
                                        "emit_signatures": signatures, "diagnostics": records})
                    write_json(root / "summary.json", observations)
                assert streams["home"] == streams["classic"] == streams["native"], (profile, case, phase, streams)
                assert streams["home"][0] == (1 if phase.endswith("error") else 0), (profile, case, phase, streams)
                if emitted:
                    assert emitted["home"] == emitted["classic"] == emitted["native"], (profile, case, phase, emitted)

    print(f"{len(observations)} {args.mode} build-info lifecycle observations matched")


if __name__ == "__main__":
    main()
