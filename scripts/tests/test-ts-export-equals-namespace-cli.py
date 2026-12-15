#!/usr/bin/env python3
"""Differential regression test for #406: `export = namespace` display rendering.

Verifies against `tsc` that importing a CommonJS `export = N` namespace via
`import M = require("./mod")` renders `typeof N` for direct missing-property
diagnostics (`M.missing`), chained aliases (`const A = M; A.missing`), and
assignability mismatches (`const x: number = M`), while preserving TS2540 on
readonly `const` exports, writable `let` exports, and structural rendering for
plain object `export = O` modules.
"""

from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
HOME_TSC = REPO_ROOT / "zig-out" / "bin" / "home-tsc"
HOME_BIN = REPO_ROOT / "zig-out" / "bin" / "home"
_TSC_FOUND = shutil.which("tsc") or str(REPO_ROOT / "node_modules" / ".bin" / "tsc")
TSC_BIN = str(Path(_TSC_FOUND).resolve()) if Path(_TSC_FOUND).exists() else ""


def run_bounded(cmd: list[str], cwd: Path, timeout: float = 15.0) -> tuple[int, str, str]:
    proc = subprocess.Popen(
        cmd,
        cwd=str(cwd),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        out, err = proc.communicate(timeout=timeout)
        return proc.returncode, out, err
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def home_tsc_cmd() -> list[str]:
    if HOME_TSC.is_file():
        return [str(HOME_TSC)]
    return [str(HOME_BIN), "tsc"]


def normalize_diags(output: str) -> list[str]:
    lines: list[str] = []
    for raw in output.splitlines():
        line = raw.strip()
        if not line:
            continue
        if "error TS" in line:
            idx = line.find("use.ts(")
            if idx != -1:
                lines.append(line[idx:])
            else:
                lines.append(line)
    return lines


class ExportEqualsNamespaceDisplayTests(unittest.TestCase):
    def setUp(self) -> None:
        if not HOME_TSC.is_file() and not HOME_BIN.is_file():
            self.fail("Neither zig-out/bin/home-tsc nor zig-out/bin/home is built")
        self.tmp = Path(tempfile.mkdtemp(prefix="home_ts_406_"))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_export_equals_namespace_typeof_rendering_matches_tsc(self) -> None:
        (self.tmp / "tsconfig.json").write_text(
            json.dumps(
                {
                    "compilerOptions": {
                        "target": "ES2022",
                        "module": "CommonJS",
                        "strict": True,
                        "noEmit": True,
                        "skipLibCheck": True,
                        "types": [],
                        "pretty": False,
                    },
                    "include": ["*.ts"],
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
        (self.tmp / "mod.ts").write_text(
            "namespace N {\n"
            "  export const fixed = 1;\n"
            "  export let mutable = 2;\n"
            "}\n"
            "export = N;\n",
            encoding="utf-8",
        )
        (self.tmp / "obj.ts").write_text(
            "const O = { fixed: 1 };\n"
            "export = O;\n",
            encoding="utf-8",
        )
        (self.tmp / "use.ts").write_text(
            'import M = require("./mod");\n'
            'import O = require("./obj");\n'
            "const A = M;\n"
            "M.fixed = 2;\n"
            "M.mutable = 3;\n"
            "M.missing;\n"
            "A.missing;\n"
            "const x: number = M;\n"
            "O.missing;\n"
            "export { x };\n",
            encoding="utf-8",
        )
        rc_h, out_h, err_h = run_bounded(
            [*home_tsc_cmd(), "--project", str(self.tmp / "tsconfig.json"), "--pretty", "false"],
            self.tmp,
        )
        self.assertNotEqual(rc_h, 0, f"expected diagnostics from home-tsc: {out_h}{err_h}")
        home_diags = normalize_diags(out_h + err_h)
        expected = [
            "use.ts(4,3): error TS2540: Cannot assign to 'fixed' because it is a read-only property.",
            "use.ts(6,3): error TS2339: Property 'missing' does not exist on type 'typeof N'.",
            "use.ts(7,3): error TS2339: Property 'missing' does not exist on type 'typeof N'.",
            "use.ts(8,7): error TS2322: Type 'typeof N' is not assignable to type 'number'.",
            "use.ts(9,3): error TS2339: Property 'missing' does not exist on type '{ fixed: number; }'.",
        ]
        self.assertEqual(home_diags, expected, f"home-tsc mismatch:\n{out_h}{err_h}")

        if Path(TSC_BIN).is_file():
            rc_r, out_r, err_r = run_bounded(
                [TSC_BIN, "--project", str(self.tmp / "tsconfig.json"), "--pretty", "false"],
                self.tmp,
            )
            self.assertNotEqual(rc_r, 0)
            self.assertEqual(normalize_diags(out_r + err_r), expected)


if __name__ == "__main__":
    unittest.main(verbosity=2)
