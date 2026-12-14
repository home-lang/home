#!/usr/bin/env python3
"""End-to-end regression suite for #1069: freestanding kernel intrinsics in `home check`.

Covers both `--kernel` and hosted modes with independent positive and negative
fixtures for single files and directories, plus CLI option validation and
agreement with `home build --kernel --target=aarch64-freestanding`.
"""

from __future__ import annotations

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
HOME_BIN = REPO_ROOT / "zig-out" / "bin" / "home"


def run_home(args: list[str], cwd: Path, timeout: int = 30) -> tuple[int, str, str]:
    env = os.environ.copy()
    env["NO_COLOR"] = "1"
    env["CLICOLOR"] = "0"
    proc = subprocess.Popen(
        [str(HOME_BIN), *args],
        cwd=str(cwd),
        env=env,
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


class HomeCheckKernelCliTests(unittest.TestCase):
    def setUp(self) -> None:
        if not HOME_BIN.is_file():
            self.fail(f"home binary not built at {HOME_BIN}")
        self.tmp = Path(tempfile.mkdtemp(prefix="home_check_kernel_"))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write(self, rel: str, content: str) -> Path:
        path = self.tmp / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        return path

    def test_issue_1069_uart_repro_kernel_vs_hosted_and_build_agreement(self) -> None:
        uart = self.write(
            "uart.home",
            "export fn read_uart(addr: u64): u32 {\n"
            "  return arch_mmio_read32(addr)\n"
            "}\n",
        )
        out_asm = self.tmp / "uart.s"

        # Kernel build passes strict type checking.
        rc, out, err = run_home(
            ["build", str(uart), "--kernel", "--target=aarch64-freestanding", "-o", str(out_asm)],
            self.tmp,
        )
        self.assertEqual(rc, 0, f"kernel build failed: out={out!r} err={err!r}")

        # Both flag orders pass in `home check`.
        for args in (
            ["check", str(uart), "--kernel"],
            ["check", "--kernel", str(uart)],
        ):
            rc, out, err = run_home(args, self.tmp)
            combined = out + err
            self.assertEqual(rc, 0, f"{args} failed: {combined}")
            self.assertIn("Type checking passed", combined)

        # Hosted mode (without --kernel) retains undefined-function diagnostic.
        rc, out, err = run_home(["check", str(uart)], self.tmp)
        combined = out + err
        self.assertNotEqual(rc, 0, f"hosted check unexpectedly passed: {combined}")
        self.assertIn("Undefined function 'arch_mmio_read32'", combined)

    def test_hosted_positive_and_negative_fixtures_unchanged(self) -> None:
        hosted_ok = self.write(
            "hosted_ok.home",
            "fn add(a: i32, b: i32): i32 {\n"
            "  return a + b\n"
            "}\n",
        )
        rc, out, err = run_home(["check", str(hosted_ok)], self.tmp)
        self.assertEqual(rc, 0, f"hosted positive failed: {out}{err}")

        hosted_bad = self.write(
            "hosted_bad.home",
            "fn bad(): bool {\n"
            "  return 123\n"
            "}\n",
        )
        rc, out, err = run_home(["check", str(hosted_bad)], self.tmp)
        self.assertNotEqual(rc, 0, f"hosted negative unexpectedly passed: {out}{err}")

    def test_directory_check_kernel_positive_and_hosted_negative(self) -> None:
        kdir = self.tmp / "kernel_ok"
        self.write(
            "kernel_ok/mmio.home",
            "export fn poke(addr: u64, val: u32): u32 {\n"
            "  arch_mmio_write32(addr, val)\n"
            "  barrier_full()\n"
            "  return arch_mmio_read32(addr)\n"
            "}\n",
        )
        self.write(
            "kernel_ok/sub/irq.home",
            "export fn critical_tick(counter_addr: u64): u64 {\n"
            "  let flags = arch_save_interrupts()\n"
            "  let prev = arch_atomic_add64(counter_addr, 1)\n"
            "  arch_restore_interrupts(flags)\n"
            "  return prev\n"
            "}\n",
        )

        # Directory check passes with `--kernel` in either position.
        for args in (
            ["check", str(kdir), "--kernel"],
            ["check", "--kernel", str(kdir)],
        ):
            rc, out, err = run_home(args, self.tmp)
            combined = out + err
            self.assertEqual(rc, 0, f"{args} failed: {combined}")
            self.assertIn("Checking 2 Home file(s)", combined)
            self.assertIn("Checked 2 file(s)", combined)

        # Same directory fails in normal hosted mode.
        rc, out, err = run_home(["check", str(kdir)], self.tmp)
        combined = out + err
        self.assertNotEqual(rc, 0, f"hosted dir check unexpectedly passed: {combined}")
        self.assertIn("Undefined function", combined)

    def test_kernel_negative_cases_file_and_directory(self) -> None:
        negative_cases = {
            "wrong_arg_type.home": (
                "export fn f(addr: u64): void {\n"
                "  arch_mmio_write32(addr, true)\n"
                "}\n"
            ),
            "wrong_return_type.home": (
                "export fn f(addr: u64): bool {\n"
                "  return arch_mmio_read32(addr)\n"
                "}\n"
            ),
            "wrong_arity_too_few.home": (
                "export fn f(addr: u64): void {\n"
                "  arch_mmio_write32(addr)\n"
                "}\n"
            ),
            "wrong_arity_too_many.home": (
                "export fn f(): void {\n"
                "  barrier_full(1)\n"
                "}\n"
            ),
            "named_args_disallowed.home": (
                "export fn f(addr: u64): void {\n"
                "  arch_mmio_write32(address: addr, value: 1)\n"
                "}\n"
            ),
            "unknown_intrinsic.home": (
                "export fn f(addr: u64): u32 {\n"
                "  return arch_nonexistent_mmio99(addr)\n"
                "}\n"
            ),
            "invalid_syntax.home": (
                "export fn broken(addr: u64 {\n"
                "  return arch_mmio_read32(addr)\n"
                "}\n"
            ),
        }

        for name, src in negative_cases.items():
            # Single-file check must reject with nonzero exit.
            f = self.write(f"neg_single/{name}", src)
            rc, out, err = run_home(["check", "--kernel", str(f)], self.tmp)
            self.assertNotEqual(
                rc,
                0,
                f"single-file kernel check unexpectedly passed for {name}: {out}{err}",
            )

            # Directory containing one valid kernel file + this invalid file must also fail.
            d = self.tmp / f"neg_dir_{name.removesuffix('.home')}"
            self.write(
                f"{d.name}/ok.home",
                "export fn ok(addr: u64): u32 { return arch_mmio_read32(addr) }\n",
            )
            self.write(f"{d.name}/{name}", src)
            rc, out, err = run_home(["check", str(d), "--kernel"], self.tmp)
            self.assertNotEqual(
                rc,
                0,
                f"directory kernel check unexpectedly passed for {name}: {out}{err}",
            )

    def test_cli_rejects_unknown_options_and_malformed_invocations(self) -> None:
        valid = self.write("ok.home", "fn ok(): i32 { return 1 }\n")
        bad_invocations = [
            ["check"],
            ["check", "--kernel"],
            ["check", str(valid), "--unknown"],
            ["check", "--bogus", str(valid)],
            ["check", str(valid), "-k"],
            ["check", str(valid), str(valid)],
            ["check", "--kernel", "--aot", str(valid)],
            ["check", "--explain=json", str(valid)],
            ["check", "--aot", "--explain=xml", str(valid)],
        ]
        for args in bad_invocations:
            rc, out, err = run_home(args, self.tmp)
            self.assertNotEqual(
                rc,
                0,
                f"malformed invocation unexpectedly succeeded: {args} -> out={out!r} err={err!r}",
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
