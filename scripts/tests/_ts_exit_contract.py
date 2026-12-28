"""Shared exit-status contract for TypeScript CLI compatibility suites.

TypeScript 5.x/6.x (classic tsc) exits 2
(`DiagnosticsPresent_OutputsGenerated`) when whole-program `--noEmit`
reports diagnostics without `--listFilesOnly` or blocked emit. TypeScript
7.x (`tsgo`) and `home-tsc`, which follows it since 06655455c, exit 1
(`DiagnosticsPresent_OutputsSkipped`).

Every diagnostic position, code, message, and emitted artifact still has
to match identically between the reference compiler and `home-tsc`.
"""
from __future__ import annotations

from functools import lru_cache
from pathlib import Path
import re
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group


@lru_cache(maxsize=16)
def compiler_major(executable: str | Path) -> int | None:
    """Detect the major version reported by `<tsc> --version`."""
    try:
        proc = _run_process_group(
            [str(executable), "--version"],
            capture_output=True,
            text=True,
            timeout=15,
        )
    except Exception:
        return None
    match = re.search(r"Version\s+(\d+)\.", proc.stdout + proc.stderr)
    return int(match.group(1)) if match else None


def no_emit_error_exit(engine: str, *, ref_major: int | None = None) -> int:
    """Exact expected exit code for `--noEmit` runs that report diagnostics."""
    if engine == "classic":
        return 2
    if engine in ("home", "native"):
        return 1
    if ref_major is not None and ref_major >= 7:
        return 1
    return 2


def no_emit_exit(engine: str, has_errors: bool, *, ref_major: int | None = None) -> int:
    """Exact expected exit code for `--noEmit` runs."""
    return no_emit_error_exit(engine, ref_major=ref_major) if has_errors else 0
