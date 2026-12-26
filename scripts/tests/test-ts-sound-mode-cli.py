#!/usr/bin/env python3
"""End-to-end CLI regression controls for Home sound TypeScript mode (#784)."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[2]
HOME_TSC = Path(os.environ.get("HOME_TSC", ROOT / "zig-out/bin/home-tsc"))

MINIMAL_LIB = (
    "interface Object {}\n"
    "interface Function {}\n"
    "interface CallableFunction extends Function {}\n"
    "interface NewableFunction extends Function {}\n"
    "interface IArguments { readonly length: number; [index: number]: unknown; }\n"
    "interface String {}\n"
    "interface Number {}\n"
    "interface Boolean {}\n"
    "interface RegExp {}\n"
    "interface Array<T> { readonly length: number; [index: number]: T; }\n"
    "interface ReadonlyArray<T> { readonly length: number; readonly [index: number]: T; }\n"
)


def run_home_tsc(home_tsc: Path, project: Path, *, sound: bool) -> tuple[int, str]:
    cmd = [
        str(home_tsc),
        "--project",
        str(project / "tsconfig.json"),
        "--noEmit",
        "--pretty",
        "false",
    ]
    if sound:
        cmd.append("--home-sound")
    proc = subprocess.Popen(
        cmd,
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    try:
        out, _ = proc.communicate(timeout=30)
        return proc.returncode, out
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass


def diagnostic_codes(output: str) -> list[str]:
    return re.findall(r"\b(?:error|warning) ((?:TS|HM)\d+):", output)


def check_fixture(
    home_tsc: Path,
    name: str,
    source: str,
    expected_sound_codes: list[str],
    expected_default_codes: list[str] | None = None,
) -> None:
    expected_default = expected_default_codes or []
    with tempfile.TemporaryDirectory(prefix=f"home-sound-{name}-") as tmp:
        project = Path(tmp)
        (project / "src").mkdir()
        (project / "src/lib.d.ts").write_text(MINIMAL_LIB, encoding="utf-8")
        (project / "src/index.ts").write_text(source, encoding="utf-8")
        (project / "tsconfig.json").write_text(
            json.dumps(
                {
                    "compilerOptions": {
                        "strict": True,
                        "noEmit": True,
                        "noLib": True,
                        "types": [],
                        "pretty": False,
                    },
                    "include": ["src/**/*.ts"],
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
        default_rc, default_out = run_home_tsc(home_tsc, project, sound=False)
        default_codes = diagnostic_codes(default_out)
        if default_codes != expected_default:
            raise AssertionError(
                f"{name} (default mode): expected {expected_default}, got {default_codes} (rc={default_rc})\n{default_out}"
            )
        if not expected_default and default_rc != 0:
            raise AssertionError(f"{name} (default mode): expected exit 0, got {default_rc}\n{default_out}")

        sound_rc, sound_out = run_home_tsc(home_tsc, project, sound=True)
        sound_codes = diagnostic_codes(sound_out)
        if sound_codes != expected_sound_codes:
            raise AssertionError(
                f"{name} (sound mode): expected {expected_sound_codes}, got {sound_codes} (rc={sound_rc})\n{sound_out}"
            )
        if expected_sound_codes and sound_rc == 0:
            raise AssertionError(f"{name} (sound mode): expected non-zero exit, got 0\n{sound_out}")
        if not expected_sound_codes and sound_rc != 0:
            raise AssertionError(f"{name} (sound mode): expected exit 0, got {sound_rc}\n{sound_out}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Home sound TypeScript mode CLI regression controls (#784)")
    parser.add_argument("--home", type=Path, default=HOME_TSC, help="Path to home-tsc binary")
    args = parser.parse_args()
    home_tsc = args.home
    if not home_tsc.is_file():
        print(f"missing home-tsc binary: {home_tsc}", file=sys.stderr)
        return 2

    fixtures: list[tuple[str, str, list[str]]] = [
        (
            "hm9001-explicit-any",
            "export const value: any = 1;\n",
            ["HM9001"],
        ),
        (
            "hm9003-readonly-object-to-mutable",
            "interface Ro { readonly count: number }\n"
            "interface Mut { count: number }\n"
            "declare const ro: Ro;\n"
            "const mut: Mut = ro;\n"
            "export const out = mut.count;\n",
            ["HM9003"],
        ),
        (
            "hm9003-readonly-object-literal-type-to-mutable",
            "declare const ro: { readonly count: number };\n"
            "const mut: { count: number } = ro;\n"
            "export const out = mut.count;\n",
            ["HM9003"],
        ),
        (
            "hm9004-mutable-array-covariance",
            "interface Animal { name: string }\n"
            "interface Dog extends Animal { bark: boolean }\n"
            "declare const dogs: Dog[];\n"
            "const animals: Animal[] = dogs;\n"
            "export const out = animals.length;\n",
            ["HM9004"],
        ),
        (
            "hm9004-method-bivariance",
            "interface Animal { name: string }\n"
            "interface Dog extends Animal { bark: boolean }\n"
            "interface DogHandler { handle(d: Dog): void }\n"
            "interface AnimalHandler { handle(a: Animal): void }\n"
            "declare const dh: DogHandler;\n"
            "const ah: AnimalHandler = dh;\n"
            "export const out = ah;\n",
            ["HM9004"],
        ),
        (
            "hm9005-unchecked-as-downcast",
            "export function toStringValue(x: unknown): string {\n"
            "  return x as string;\n"
            "}\n",
            ["HM9005"],
        ),
        (
            "hm9006-non-null-assertion",
            "export function unwrap(x: string | null): string {\n"
            "  return x!;\n"
            "}\n",
            ["HM9006"],
        ),
        (
            "hm9007-ts-ignore",
            "// @ts-ignore\n"
            "export const ok: number = 1;\n",
            ["HM9007"],
        ),
        (
            "hm9008-unverified-type-predicate",
            "export function isString(x: unknown): x is string {\n"
            "  return true;\n"
            "}\n",
            ["HM9008"],
        ),
        (
            "hm9008-negated-type-predicate",
            "export function isString(x: unknown): x is string {\n"
            "  return typeof x !== 'string';\n"
            "}\n",
            ["HM9008"],
        ),
        (
            "hm9008-wrong-type-predicate",
            "export function isString(x: unknown): x is string {\n"
            "  return typeof x === 'number';\n"
            "}\n",
            ["HM9008"],
        ),
        (
            "hm9008-other-parameter-type-predicate",
            "export function isString(x: unknown, y: unknown): x is string {\n"
            "  return typeof y === 'string';\n"
            "}\n",
            ["HM9008"],
        ),
        (
            "hm9008-verified-typeof-predicate",
            "export function isString(x: unknown): x is string {\n"
            "  return typeof x === 'string';\n"
            "}\n",
            [],
        ),
        (
            "sound-escape-hatches-allowed",
            "interface Animal { readonly name: string }\n"
            "interface Dog extends Animal { readonly bark: boolean }\n"
            "declare const dogs: Dog[];\n"
            "export const readonlyView: readonly Animal[] = dogs;\n"
            "export const widened: unknown = readonlyView as unknown;\n"
            "export const literal = { ok: true } as const;\n",
            [],
        ),
    ]

    for name, source, expected_sound in fixtures:
        check_fixture(home_tsc, name, source, expected_sound)

    print(f"sound-mode CLI controls passed ({len(fixtures)}/{len(fixtures)} fixtures)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
