#!/usr/bin/env python3
"""Verify explicit overload diagnostic policy (`legacy` TS 5.x vs `native` TS 7.x) (#982)."""

from __future__ import annotations

import json
import os
import re
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
HOME_TSC = ROOT / "zig-out" / "bin" / "home-tsc"
TSC_5X = ROOT / "node_modules" / ".bin" / "tsc"

DIAG_RE = re.compile(r"([^\r\n]+?)\((\d+),(\d+)\): error TS(\d+):")


def run_compiler(cmd: list[str], cwd: Path, timeout: int = 30) -> tuple[int, str, str]:
    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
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


def parse_diags(text: str) -> list[tuple[str, int, int, int]]:
    return sorted(
        (Path(p).name, int(line), int(col), int(code))
        for p, line, col, code in DIAG_RE.findall(text)
    )


def check_case(name: str, source: str, extra_home_flags: list[str], extra_config: dict | None = None) -> tuple[int, str, list[tuple[str, int, int, int]]]:
    with tempfile.TemporaryDirectory(prefix=f"home-982-{name}-") as td:
        root = Path(td)
        (root / "main.ts").write_text(source + "\n", encoding="utf-8")
        cfg = {
            "compilerOptions": {
                "strict": True,
                "noEmit": True,
                "target": "ESNext",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "types": [],
                "skipLibCheck": True,
                "lib": ["ESNext"],
            },
            "files": ["main.ts"],
        }
        if extra_config:
            cfg.update(extra_config)
        (root / "tsconfig.json").write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")
        rc, out, err = run_compiler(
            [str(HOME_TSC), "--project", "tsconfig.json", "--pretty", "false", *extra_home_flags],
            root,
        )
        combined = out + err
        return rc, combined, parse_diags(combined)


def main() -> int:
    if not HOME_TSC.exists():
        print(f"error: {HOME_TSC} not built", file=sys.stderr)
        return 1

    # 1. Exact #982 reproduction: optional tuple + callback + literal discriminant.
    repro = (
        'declare function match<T>(cb:(value:T)=>boolean):T;'
        'interface Use{(point:[number?],tag:"numeric"):boolean;(point:[string?],tag:"text"):boolean}'
        'declare const use:Use;use([match(y=>y.length>0)],"text");'
    )

    rc_leg, out_leg, diags_leg = check_case("repro-legacy", repro, ["--home-overload-diagnostics=legacy"])
    assert rc_leg != 0, "legacy mode must report errors"
    assert diags_leg == [
        ("main.ts", 1, 165, 2769),
        ("main.ts", 1, 179, 18048),
        ("main.ts", 1, 181, 2339),
    ], f"unexpected legacy diagnostics: {diags_leg}\n{out_leg}"
    assert "Overload 1 of 2" in out_leg and "Overload 2 of 2" in out_leg, out_leg

    # Compare legacy mode against official tsc 5.9.3 when installed.
    if TSC_5X.exists():
        with tempfile.TemporaryDirectory(prefix="home-982-ref-") as td:
            root = Path(td)
            (root / "main.ts").write_text(repro + "\n", encoding="utf-8")
            (root / "tsconfig.json").write_text(
                json.dumps(
                    {
                        "compilerOptions": {
                            "strict": True,
                            "noEmit": True,
                            "target": "ESNext",
                            "module": "ESNext",
                            "moduleResolution": "Bundler",
                            "types": [],
                            "skipLibCheck": True,
                            "lib": ["ESNext"],
                        },
                        "files": ["main.ts"],
                    }
                )
                + "\n",
                encoding="utf-8",
            )
            _, ref_out, ref_err = run_compiler([str(TSC_5X), "--project", "tsconfig.json", "--pretty", "false"], root)
            ref_diags = parse_diags(ref_out + ref_err)
            assert ref_diags == diags_leg, f"legacy mode drifted from tsc 5.x: {diags_leg} vs {ref_diags}"

    # Native TS 7.x mode via CLI flag: TS2769 anchors at col 170 (match(...)), callback diags retained.
    rc_nat, out_nat, diags_nat = check_case("repro-native", repro, ["--home-overload-diagnostics=native"])
    assert rc_nat != 0, "native mode must report errors"
    assert diags_nat == [
        ("main.ts", 1, 170, 2769),
        ("main.ts", 1, 179, 18048),
        ("main.ts", 1, 181, 2339),
    ], f"unexpected native diagnostics: {diags_nat}\n{out_nat}"
    assert "The last overload gave the following error." in out_nat, out_nat

    # Native TS 7.x mode via tsconfig `home.overloadDiagnostics = "native"`.
    rc_cfg, out_cfg, diags_cfg = check_case(
        "repro-tsconfig",
        repro,
        [],
        extra_config={"home": {"overloadDiagnostics": "native"}},
    )
    assert rc_cfg != 0
    assert diags_cfg == diags_nat, f"tsconfig home.overloadDiagnostics mismatch: {diags_cfg} vs {diags_nat}"

    # 2. Three overloads with differing spans: legacy anchors at call; native anchors at last overload's failed arg.
    three_ov = (
        'declare function f(a: number, b: "a"): void;'
        'declare function f(a: boolean, b: "b"): void;'
        'declare function f(a: string, b: "c"): void;'
        'f(123, "c");'
    )
    _, out3_leg, d3_leg = check_case("three-legacy", three_ov, ["--home-overload-diagnostics=legacy"])
    _, out3_nat, d3_nat = check_case("three-native", three_ov, ["--home-overload-diagnostics=native"])
    assert d3_leg[0][3] == 2769 and "Overload 3 of 3" in out3_leg, out3_leg
    assert d3_nat[0][3] == 2769 and d3_nat[0][2] > d3_leg[0][2], f"expected native arg anchor > call anchor: {d3_nat} vs {d3_leg}"
    assert "The last overload gave the following error." in out3_nat, out3_nat

    # 3. Four overloads: both legacy and native use last-overload chain anchored at failed arg.
    four_ov = (
        'declare function g(a: number, b: "a"): void;'
        'declare function g(a: boolean, b: "b"): void;'
        'declare function g(a: bigint, b: "c"): void;'
        'declare function g(a: string, b: "d"): void;'
        'g(42, "d");'
    )
    _, out4_leg, d4_leg = check_case("four-legacy", four_ov, ["--home-overload-diagnostics=legacy"])
    _, out4_nat, d4_nat = check_case("four-native", four_ov, ["--home-overload-diagnostics=native"])
    assert d4_leg == d4_nat and d4_nat[0][3] == 2769, f"4-overload mismatch: {d4_leg} vs {d4_nat}"
    assert "The last overload gave the following error." in out4_nat and "The last overload gave the following error." in out4_leg

    # 4. Shared applicability span across two overloads: BOTH anchor at the failing argument.
    shared_ov = (
        "declare function h(a: string): void;"
        "declare function h(a: boolean): void;"
        "h(42);"
    )
    _, _, ds_leg = check_case("shared-legacy", shared_ov, ["--home-overload-diagnostics=legacy"])
    _, _, ds_nat = check_case("shared-native", shared_ov, ["--home-overload-diagnostics=native"])
    assert ds_leg == ds_nat and ds_nat[0][3] == 2769, f"shared-span mismatch: {ds_leg} vs {ds_nat}"

    # 5. Arity exclusion leaving one constrained generic candidate emits TS2345 (not TS2769).
    arity_ov = (
        "declare function k<T extends string>(x: T): T;"
        "declare function k(x: number, y: number): number;"
        "k(true);"
    )
    _, out_ar, d_ar = check_case("arity-single-native", arity_ov, ["--home-overload-diagnostics=native"])
    assert len(d_ar) == 1 and d_ar[0][3] == 2345, f"unexpected single-arity generic diags: {d_ar}\n{out_ar}"

    # 6. Two arity-compatible constrained generic overloads emit TS2769 anchored at the argument in native mode.
    arity_two_ov = (
        "declare function k2<T extends string>(x: T): T;"
        "declare function k2<T extends number>(x: T): T;"
        "declare function k2(x: boolean, y: boolean): boolean;"
        "k2(true);"
    )
    _, out_ar2, d_ar2 = check_case("arity-two-native", arity_two_ov, ["--home-overload-diagnostics=native"])
    assert len(d_ar2) == 1 and d_ar2[0][3] == 2769, f"unexpected two-arity generic diags: {d_ar2}\n{out_ar2}"
    assert "The last overload gave the following error." in out_ar2, out_ar2

    print("All #982 overload diagnostic policy observations passed (legacy 5.x + native 7.x)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
