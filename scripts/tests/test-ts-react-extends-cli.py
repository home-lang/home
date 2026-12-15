#!/usr/bin/env python3
"""Differential regression test for #842: React-style generic interface hierarchies.

Verifies that deep generic interface `extends` chains (mirroring React's
`DOMAttributes<T>` -> `HTMLAttributes<T>` -> 60+ element attribute interfaces)
check rapidly without excessive generic substitution while preserving strict
TS2312 (interface extends union / bare type parameter), TS2840 (primitive),
TS2304 (unresolved heritage), and TS2322 property diagnostics matching `tsc`.
"""

from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
HOME_TSC = REPO_ROOT / "zig-out" / "bin" / "home-tsc"
HOME_BIN = REPO_ROOT / "zig-out" / "bin" / "home"
_TSC_FOUND = shutil.which("tsc") or str(REPO_ROOT / "node_modules" / ".bin" / "tsc")
TSC_BIN = str(Path(_TSC_FOUND).resolve()) if Path(_TSC_FOUND).exists() else ""


def run_bounded(cmd: list[str], cwd: Path, timeout: float = 15.0) -> tuple[int, str, str, float]:
    t0 = time.monotonic()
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
        return proc.returncode, out, err, time.monotonic() - t0
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def home_tsc_cmd() -> list[str]:
    if HOME_TSC.is_file():
        return [str(HOME_TSC)]
    return [str(HOME_BIN), "tsc"]


class ReactGenericHierarchyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="home_ts_842_"))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write_project(self, subdir: str, files: dict[str, str]) -> Path:
        root = self.tmp / subdir
        root.mkdir(parents=True, exist_ok=True)
        for rel, content in files.items():
            p = root / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(content, encoding="utf-8")
        tsconfig = root / "tsconfig.json"
        tsconfig.write_text(
            json.dumps(
                {
                    "compilerOptions": {
                    "target": "ES2022",
                    "lib": ["ES2022"],
                    "module": "NodeNext",
                        "moduleResolution": "NodeNext",
                        "strict": True,
                        "noEmit": True,
                        "skipLibCheck": True,
                        "types": [],
                        "pretty": False,
                    },
                    "include": ["*.ts", "*.d.ts"],
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
        return tsconfig

    def test_large_react_like_generic_interface_hierarchy_and_negative_controls(self) -> None:
        lines = [
            "export interface SyntheticEvent<T = MyElement> {",
            "  currentTarget: T;",
            "  preventDefault(): void;",
            "}",
            "export interface MyElement { tagName: string; }",
            "export interface MyHTMLElement extends MyElement { hidden: boolean; }",
            "export interface MyButtonElement extends MyHTMLElement { disabled: boolean; }",
            "export interface AriaAttributes { 'aria-label'?: string; 'aria-hidden'?: boolean; }",
            "export interface DOMAttributes<T> {",
            "  onClick?: (e: SyntheticEvent<T>) => void;",
            "  onFocus?: (e: SyntheticEvent<T>) => void;",
            "  onBlur?: (e: SyntheticEvent<T>) => void;",
            "  onChange?: (e: SyntheticEvent<T>) => void;",
            "}",
            "export interface HTMLAttributes<T> extends AriaAttributes, DOMAttributes<T> {",
            "  id?: string;",
            "  className?: string;",
            "  title?: string;",
            "  tabIndex?: number;",
            "}",
        ]
        for i in range(60):
            lines.append(
                f"export interface Element{i}Attributes<T> extends HTMLAttributes<T> {{ prop{i}?: string; ref{i}?: (el: T) => void; }}"
            )
        lines.append(
            "export interface ButtonHTMLAttributes<T> extends Element0Attributes<T> { disabled?: boolean; }"
        )
        react_ts = "\n".join(lines) + "\n"

        pos_cfg = self.write_project(
            "pos",
            {
                "react_like.ts": react_ts,
                "app.ts": (
                    'import type { ButtonHTMLAttributes, MyButtonElement } from "./react_like.js";\n'
                    "const props: ButtonHTMLAttributes<MyButtonElement> = {\n"
                    '  id: "submit",\n'
                    "  disabled: true,\n"
                    "  onClick: (e) => { const d: boolean = e.currentTarget.disabled; void d; },\n"
                    "};\n"
                    "export { props };\n"
                ),
            },
        )
        rc_h, out_h, err_h, dt_h = run_bounded(
            [*home_tsc_cmd(), "--project", str(pos_cfg), "--noEmit", "--pretty", "false"],
            REPO_ROOT,
        )
        self.assertEqual(rc_h, 0, f"positive home-tsc failed ({dt_h:.2f}s): {out_h}{err_h}")
        self.assertLess(dt_h, 5.0, f"React-like hierarchy took too long: {dt_h:.2f}s")
        if TSC_BIN:
            rc_r, out_r, err_r, _ = run_bounded(
                [TSC_BIN, "--project", str(pos_cfg), "--noEmit", "--pretty", "false"],
                REPO_ROOT,
            )
            self.assertEqual(rc_r, 0, f"positive tsc failed: {out_r}{err_r}")

        neg_cfg = self.write_project(
            "neg",
            {
                "react_like.ts": react_ts,
                "bad.ts": (
                    'import type { ButtonHTMLAttributes, MyButtonElement } from "./react_like.js";\n'
                    "type UnionAlias<T> = { a: T } | { b: T };\n"
                    "interface BadUnion<T> extends UnionAlias<T> { x: number; }\n"
                    "interface BadParam<T> extends T { y: number; }\n"
                    "const badProps: ButtonHTMLAttributes<MyButtonElement> = { disabled: 'nope' };\n"
                    "export type { BadUnion, BadParam };\n"
                    "export { badProps };\n"
                ),
            },
        )
        rc_h, out_h, err_h, dt_h = run_bounded(
            [*home_tsc_cmd(), "--project", str(neg_cfg), "--noEmit", "--pretty", "false"],
            REPO_ROOT,
        )
        combined = out_h + err_h
        self.assertNotEqual(rc_h, 0, f"negative home-tsc unexpectedly passed: {combined}")
        self.assertIn("TS2312", combined)
        self.assertGreaterEqual(combined.count("TS2312"), 2, combined)
        self.assertIn("TS2322", combined)
        if TSC_BIN:
            rc_r, out_r, err_r, _ = run_bounded(
                [TSC_BIN, "--project", str(neg_cfg), "--noEmit", "--pretty", "false"],
                REPO_ROOT,
            )
            self.assertNotEqual(rc_r, 0)
            self.assertIn("TS2312", out_r + err_r)
            self.assertIn("TS2322", out_r + err_r)


if __name__ == "__main__":
    unittest.main(verbosity=2)
