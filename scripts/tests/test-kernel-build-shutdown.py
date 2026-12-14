#!/usr/bin/env python3
"""Regression test for #1068: clean DebugAllocator shutdown on AArch64 kernel builds."""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HOME_BIN = ROOT / "zig-out" / "bin" / "home"


def run_home(args: list[str], cwd: Path, timeout: int = 30) -> tuple[int, str, str]:
    proc = subprocess.Popen(
        [str(HOME_BIN), *args],
        cwd=str(cwd),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
        return proc.returncode, stdout, stderr
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def main() -> int:
    if not HOME_BIN.is_file():
        print(f"SKIP: {HOME_BIN} not found", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="home-kernel-shutdown-") as tmp:
        workdir = Path(tmp)

        # Case 1: exact minimal AArch64 entry from #1068
        minimal = workdir / "minimal.home"
        minimal_out = workdir / "minimal.s"
        minimal.write_text("export fn kernel_main(dtb: u64): void {}\n", encoding="utf-8")

        rc, out, err = run_home(
            ["build", str(minimal), "--kernel", "--target=aarch64-freestanding", "-o", str(minimal_out)],
            cwd=workdir,
        )
        combined = out + "\n" + err
        if rc != 0:
            print(f"FAIL minimal: rc={rc}\nstdout:\n{out}\nstderr:\n{err}", file=sys.stderr)
            return 1
        if "Type check passed" not in combined:
            print(f"FAIL minimal: expected strict type check pass\n{combined}", file=sys.stderr)
            return 1
        if "DebugAllocator" in combined or "leaked" in combined.lower():
            print(f"FAIL minimal: allocator leak reported\n{combined}", file=sys.stderr)
            return 1
        asm = minimal_out.read_text(encoding="utf-8")
        if ".global kernel_main" not in asm or "kernel_main:" not in asm:
            print(f"FAIL minimal: unexpected assembly\n{asm}", file=sys.stderr)
            return 1

        # Case 2: extern declaration + struct + typed local in AArch64 kernel mode
        complex_src = workdir / "boot.home"
        complex_out = workdir / "boot.s"
        complex_src.write_text(
            "extern fn board_putc(ch: u8): void\n"
            "struct BootInfo { dtb: u64 }\n"
            "export fn kernel_main(dtb: u64): void {\n"
            "  let info = BootInfo { dtb: dtb }\n"
            "  let _x: u64 = info.dtb\n"
            "}\n",
            encoding="utf-8",
        )
        rc2, out2, err2 = run_home(
            ["build", str(complex_src), "--kernel", "--target=aarch64-freestanding", "-o", str(complex_out)],
            cwd=workdir,
        )
        combined2 = out2 + "\n" + err2
        if rc2 != 0:
            print(f"FAIL boot: rc={rc2}\nstdout:\n{out2}\nstderr:\n{err2}", file=sys.stderr)
            return 1
        if "DebugAllocator" in combined2 or "leaked" in combined2.lower():
            print(f"FAIL boot: allocator leak reported\n{combined2}", file=sys.stderr)
            return 1

    print("PASS: test-kernel-build-shutdown (2/2 cases, zero DebugAllocator leaks)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
