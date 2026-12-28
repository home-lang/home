#!/usr/bin/env python3
"""End-to-end verification suite for top-level parenthesised await (#1143)."""

from __future__ import annotations

import os
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HOME_BIN = Path(os.environ.get("HOME_BIN", str(ROOT / "zig-out" / "bin" / "home")))


def run_home(args: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
    proc = _run_process_group(
        [str(HOME_BIN), *args],
        cwd=str(cwd),
        text=True,
        capture_output=True,
        timeout=30,
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"home {' '.join(args)} failed (rc={proc.returncode})\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc


def assert_eq(actual: object, expected: object, label: str) -> None:
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def main() -> int:
    if not HOME_BIN.exists():
        print(f"error: home binary not found at {HOME_BIN}", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="home-tla-1143-") as td:
        d = Path(td)

        # 1. Exact #1143 reproducer in .ts and .js without import/export
        for ext in (".ts", ".js"):
            p = d / f"nested{ext}"
            p.write_text(
                "console.log(await (await Promise.resolve({ text: async () => 'hello-1143' })).text());\n",
                encoding="utf-8",
            )
            res = run_home(["run", str(p)], d)
            assert_eq(res.stdout.strip(), "hello-1143", f"nested parenthesised await ({ext})")

        # 2. Direct parenthesised await (with and without space before paren)
        for name, src, expected in [
            ("paren_space.ts", "console.log(await (Promise.resolve(42)));\n", "42"),
            ("paren_nospace.ts", "console.log(await(Promise.resolve(43)));\n", "43"),
            ("paren_iife.ts", "console.log(await (async () => 99)());\n", "99"),
            (
                "paren_nospace_chain.js",
                "console.log(await(await Promise.resolve({ text: async () => 'chain' })).text());\n",
                "chain",
            ),
            (
                "non_async_fn.cjs",
                "function await(x) { return x + 1; }\nconsole.log(await(41));\n",
                "42",
            ),
        ]:
            p = d / name
            p.write_text(src, encoding="utf-8")
            res = run_home(["run", str(p)], d)
            assert_eq(res.stdout.strip(), expected, name)

        # 3. home -e with nested parenthesised top-level await
        res_eval = run_home(
            [
                "-e",
                "console.log(await (await Promise.resolve({ text: async () => 'eval-ok' })).text())",
            ],
            d,
        )
        assert_eq(res_eval.stdout.strip(), "eval-ok", "home -e nested await")

        # 4. Checker (`home tsc`) preserves script-mode await(1) parsing without false syntax error
        script_ts = d / "script_await.ts"
        script_ts.write_text("declare function await(x: number): number;\nconst n: number = await(1);\n", encoding="utf-8")
        res_tsc = run_home(["tsc", "--noEmit", str(script_ts)], d)
        assert_eq(res_tsc.returncode, 0, "home tsc script-mode await(1)")

    print("All #1143 top-level parenthesised await tests passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
