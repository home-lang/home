#!/usr/bin/env python3
"""Differential regression test for #921: terminating expanding structural inference.

Verifies against `tsc` that recursive generic schema graphs (matching Zod's
`Schema<Out, In>` / `Optional<this>` / `Pipe<this, Next>` pattern), nested
subtype instantiations (`Sub<Sub<T>>` against `Base<Base<U>>`), and
namespace/const-symbol lookups terminate quickly while preserving strict
type-parameter inference and negative diagnostics.
"""

from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import sys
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


class RecursiveInferenceRegressionTests(unittest.TestCase):
    def setUp(self) -> None:
        if not HOME_TSC.is_file() and not HOME_BIN.is_file():
            self.fail("Neither zig-out/bin/home-tsc nor zig-out/bin/home is built")
        self.tmp = Path(tempfile.mkdtemp(prefix="home_ts_921_"))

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
                        "module": "NodeNext",
                        "moduleResolution": "NodeNext",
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
        return tsconfig

    def test_recursive_schema_positive_and_negative_parity(self) -> None:
        schema_ts = """
export interface Schema<Out, In = Out> {
  readonly _out: Out;
  readonly _in: In;
  parse(input: In): Out;
  optional(): OptionalSchema<this>;
  array(): ArraySchema<this>;
  pipe<Next extends Schema<any, Out>>(next: Next): PipeSchema<this, Next>;
  transform<U>(fn: (val: Out) => U): PipeSchema<this, Schema<U, Out>>;
}

export interface OptionalSchema<Inner extends Schema<any, any>>
  extends Schema<Inner["_out"] | undefined, Inner["_in"] | undefined> {
  readonly inner: Inner;
}

export interface ArraySchema<El extends Schema<any, any>>
  extends Schema<El["_out"][], El["_in"][]> {
  readonly element: El;
}

export interface PipeSchema<A extends Schema<any, any>, B extends Schema<any, any>>
  extends Schema<B["_out"], A["_in"]> {
  readonly first: A;
  readonly second: B;
}

export function inferOut<T>(s: Schema<T, any>): T {
  return s._out;
}

export function inferUnwrapped<T>(s: Schema<T, any> | undefined): T {
  if (!s) throw new Error("missing");
  return s._out;
}
"""
        pos_tsconfig = self.write_project(
            "pos",
            {
                "schema.ts": schema_ts,
                "main.ts": """
import type { Schema } from "./schema.js";
import { inferOut, inferUnwrapped } from "./schema.js";

declare const strSchema: Schema<string>;
declare const maybeNum: Schema<number> | undefined;

const s: string = inferOut(strSchema);
const n: number = inferUnwrapped(maybeNum);
const opt = strSchema.optional();
const arr = strSchema.array();
export { s, n, opt, arr };
""",
            },
        )
        rc_h, out_h, err_h, dt_h = run_bounded(
            [*home_tsc_cmd(), "--project", str(pos_tsconfig), "--noEmit", "--pretty", "false"],
            pos_tsconfig.parent,
            timeout=10.0,
        )
        self.assertEqual(rc_h, 0, f"positive home-tsc failed ({dt_h:.2f}s): {out_h}{err_h}")
        self.assertLess(dt_h, 5.0, f"positive case took too long: {dt_h:.2f}s")
        if Path(TSC_BIN).is_file():
            rc_r, out_r, err_r, _ = run_bounded(
                [TSC_BIN, "--project", str(pos_tsconfig), "--noEmit", "--pretty", "false"],
                pos_tsconfig.parent,
            )
            self.assertEqual(rc_r, 0, f"positive reference tsc failed: {out_r}{err_r}")

        neg_tsconfig = self.write_project(
            "neg",
            {
                "schema.ts": schema_ts,
                "main.ts": """
import type { Schema } from "./schema.js";
import { inferOut, inferUnwrapped } from "./schema.js";

declare const strSchema: Schema<string>;
declare const maybeNum: Schema<number> | undefined;

const wrong1: number = inferOut(strSchema);
const wrong2: string = inferUnwrapped(maybeNum);
export { wrong1, wrong2 };
""",
            },
        )
        rc_h, out_h, err_h, dt_h = run_bounded(
            [*home_tsc_cmd(), "--project", str(neg_tsconfig), "--noEmit", "--pretty", "false"],
            neg_tsconfig.parent,
            timeout=10.0,
        )
        combined_h = out_h + err_h
        self.assertNotEqual(rc_h, 0, f"negative home-tsc unexpectedly passed: {combined_h}")
        self.assertIn("TS2322", combined_h)
        self.assertGreaterEqual(combined_h.count("TS2322"), 2, combined_h)
        self.assertLess(dt_h, 5.0, f"negative case took too long: {dt_h:.2f}s")
        if Path(TSC_BIN).is_file():
            rc_r, out_r, err_r, _ = run_bounded(
                [TSC_BIN, "--project", str(neg_tsconfig), "--noEmit", "--pretty", "false"],
                neg_tsconfig.parent,
            )
            self.assertNotEqual(rc_r, 0)
            self.assertIn("TS2322", out_r + err_r)

    def test_nested_different_origin_subtypes_preserve_inference(self) -> None:
        tsconfig = self.write_project(
            "nested_sub",
            {
                "main.ts": """
interface Base<T> {
  value: T;
  wrap(): Base<Base<T>>;
}
interface Sub<T> extends Base<T> {
  extra: boolean;
  wrap(): Sub<Sub<T>>;
}
function extractDouble<U>(x: Base<Base<U>>): U {
  return x.value.value;
}
declare const nested: Sub<Sub<number>>;
const ok: number = extractDouble(nested);
const bad: string = extractDouble(nested);
export { ok, bad };
""",
            },
        )
        rc_h, out_h, err_h, dt_h = run_bounded(
            [*home_tsc_cmd(), "--project", str(tsconfig), "--noEmit", "--pretty", "false"],
            tsconfig.parent,
            timeout=10.0,
        )
        combined = out_h + err_h
        self.assertNotEqual(rc_h, 0, f"expected TS2322 on bad assignment: {combined}")
        self.assertIn("TS2322", combined)
        self.assertIn("main.ts(15,", combined)
        self.assertNotIn("main.ts(14,", combined)
        self.assertLess(dt_h, 5.0)

    def test_distributive_conditional_narrowing_local_and_cross_file(self) -> None:
        tsconfig = self.write_project(
            "distributive_narrow",
            {
                "util.ts": """
export type Identity<T> = T;
export type Flatten<T> = Identity<{ [k in keyof T]: T[k] }>;
export type MakePartial<T, K extends keyof T> = Omit<T, K> & Partial<Pick<T, K>>;
""",
                "errors.ts": """
import type * as util from "./util.js";
export interface IssueBase { readonly code?: string; readonly message: string; readonly path?: PropertyKey[]; }
export interface IssueInvalidValue extends IssueBase { readonly code: "invalid_value"; readonly values: string[]; }
export interface IssueTooBig extends IssueBase { readonly code: "too_big"; readonly maximum: number; }
export type Issue = IssueInvalidValue | IssueTooBig;
export type InternalIssue<T extends IssueBase = Issue> = T extends any ? RawIssue<T> : never;
type RawIssue<T extends IssueBase> = T extends any
  ? util.Flatten<util.MakePartial<T, "message" | "path"> & { readonly input: unknown } & Record<string, unknown>>
  : never;
export type RawIssuePublic<T extends IssueBase = Issue> = InternalIssue<T>;
export interface ErrorMap<T extends IssueBase = Issue> {
  (issue: RawIssuePublic<T>): string | undefined;
}
""",
                "local_and_cross.ts": """
import type * as errors from "./errors.js";

interface LocalA { readonly code: "a"; readonly items: string[]; }
interface LocalB { readonly code: "b"; readonly limit: number; }
type LocalU = LocalA | LocalB;
type LocalFlatten<T> = { [K in keyof T]: T[K] } & {};
type LocalRaw<T extends { code: string }> = T extends any ? LocalFlatten<T & Record<string, unknown>> : never;

export function checkLocal(issue: LocalRaw<LocalU>): number {
  if (issue.code === "a") {
    return issue.items.length;
  }
  return issue.limit;
}

export const crossErrorMap: () => errors.ErrorMap = () => {
  return (issue) => {
    switch (issue.code) {
      case "invalid_value": {
        const n: number = issue.values.length;
        return String(n);
      }
      case "too_big": {
        const s: string = issue.maximum.toString();
        return s;
      }
    }
    return undefined;
  };
};
""",
            },
        )
        rc_h, out_h, err_h, dt_h = run_bounded(
            [
                *home_tsc_cmd(),
                "--project",
                str(tsconfig),
                "--noEmit",
                "--pretty",
                "false",
                "--home-list-unmodeled-any",
            ],
            tsconfig.parent,
            timeout=15.0,
        )
        combined_h = out_h + err_h
        self.assertEqual(rc_h, 0, f"positive distributive narrowing failed ({dt_h:.2f}s): {combined_h}")
        self.assertNotIn("HM9002", combined_h)
        if Path(TSC_BIN).is_file():
            rc_r, out_r, err_r, _ = run_bounded(
                [TSC_BIN, "--project", str(tsconfig), "--noEmit", "--pretty", "false"],
                tsconfig.parent,
            )
            self.assertEqual(rc_r, 0, f"positive reference tsc failed: {out_r}{err_r}")

        neg_tsconfig = self.write_project(
            "distributive_narrow_neg",
            {
                "main.ts": """
interface LocalA { readonly code: "a"; readonly items: string[]; }
interface LocalB { readonly code: "b"; readonly limit: number; }
type LocalU = LocalA | LocalB;
type LocalFlatten<T> = { [K in keyof T]: T[K] } & {};
type LocalRaw<T extends { code: string }> = T extends any ? LocalFlatten<T & Record<string, unknown>> : never;

export function badNarrow(issue: LocalRaw<LocalU>): number {
  if (issue.code === "a") {
    const wrong: number = issue.items;
    return wrong;
  }
  const wrong2: string = issue.limit;
  return wrong2.length;
}
""",
            },
        )
        rc_n, out_n, err_n, _ = run_bounded(
            [*home_tsc_cmd(), "--project", str(neg_tsconfig), "--noEmit", "--pretty", "false"],
            neg_tsconfig.parent,
            timeout=15.0,
        )
        combined_n = out_n + err_n
        self.assertNotEqual(rc_n, 0, f"negative distributive narrowing unexpectedly passed: {combined_n}")
        self.assertGreaterEqual(combined_n.count("TS2322"), 2, combined_n)
        if Path(TSC_BIN).is_file():
            rc_rn, out_rn, err_rn, _ = run_bounded(
                [TSC_BIN, "--project", str(neg_tsconfig), "--noEmit", "--pretty", "false"],
                neg_tsconfig.parent,
            )
            self.assertNotEqual(rc_rn, 0)
            self.assertGreaterEqual((out_rn + err_rn).count("TS2322"), 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
