#!/usr/bin/env python3
"""End-to-end verification suite for .env loading and NODE_ENV=test (#1141)."""

from __future__ import annotations

import json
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


def clean_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in ("NODE_ENV", "BUN_ENV", "TZ") and not k.startswith("TEST_ENV_")
    }
    if extra:
        env.update(extra)
    return env


def run_home(
    args: list[str],
    cwd: Path,
    extra_env: dict[str, str] | None = None,
    expect_ok: bool = True,
) -> subprocess.CompletedProcess[str]:
    proc = _run_process_group(
        [str(HOME_BIN), *args],
        cwd=str(cwd),
        env=clean_env(extra_env),
        text=True,
        capture_output=True,
        timeout=30,
    )
    if expect_ok and proc.returncode != 0:
        raise AssertionError(
            f"home {' '.join(args)} failed (rc={proc.returncode})\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc


def assert_eq(actual: object, expected: object, label: str) -> None:
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def test_default_precedence_and_visibility() -> None:
    with tempfile.TemporaryDirectory(prefix="home-dotenv-prec-") as td:
        d = Path(td)
        (d / ".env").write_text(
            "TEST_ENV_BASE=from-env\n"
            "TEST_ENV_SHARED=env\n"
            "TEST_ENV_LOCAL_WIN=env\n"
            "TEST_ENV_PROC=from-env\n"
            "TEST_ENV_EXPAND=${TEST_ENV_BASE}/sub\n",
            encoding="utf-8",
        )
        (d / ".env.development").write_text(
            "TEST_ENV_SHARED=dev\n"
            "TEST_ENV_MODE=development\n",
            encoding="utf-8",
        )
        (d / ".env.local").write_text(
            "TEST_ENV_SHARED=local\n"
            "TEST_ENV_LOCAL_WIN=local\n",
            encoding="utf-8",
        )
        (d / ".env.development.local").write_text(
            "TEST_ENV_SHARED=dev-local\n",
            encoding="utf-8",
        )
        (d / ".env.production").write_text(
            "TEST_ENV_SHARED=prod\n"
            "TEST_ENV_MODE=production\n",
            encoding="utf-8",
        )
        (d / ".env.production.local").write_text(
            "TEST_ENV_SHARED=prod-local\n",
            encoding="utf-8",
        )
        (d / "probe.ts").write_text(
            "const cp = require('node:child_process');\n"
            "const child = cp.spawnSync('/bin/sh', ['-c', 'printf \"%s\" \"$TEST_ENV_SHARED\"'], { encoding: 'utf8' });\n"
            "console.log(JSON.stringify({\n"
            "  base: process.env.TEST_ENV_BASE,\n"
            "  shared: process.env.TEST_ENV_SHARED,\n"
            "  localWin: process.env.TEST_ENV_LOCAL_WIN,\n"
            "  mode: process.env.TEST_ENV_MODE,\n"
            "  proc: process.env.TEST_ENV_PROC,\n"
            "  expand: process.env.TEST_ENV_EXPAND,\n"
            "  bunEnvEq: Bun.env.TEST_ENV_SHARED === process.env.TEST_ENV_SHARED,\n"
            "  metaEnvEq: import.meta.env.TEST_ENV_SHARED === process.env.TEST_ENV_SHARED,\n"
            "  childShared: child.stdout,\n"
            "}));\n",
            encoding="utf-8",
        )

        # Default (development) mode via `home run`
        res = run_home(
            ["run", "probe.ts"],
            d,
            {"TEST_ENV_PROC": "$LITERAL_NO_EXPAND"},
        )
        data = json.loads(res.stdout.strip().splitlines()[-1])
        assert_eq(data["base"], "from-env", "default .env base")
        assert_eq(data["shared"], "dev-local", "default precedence dev-local wins")
        assert_eq(data["localWin"], "local", ".env.local wins over .env")
        assert_eq(data["mode"], "development", "default mode is development")
        assert_eq(data["proc"], "$LITERAL_NO_EXPAND", "process env wins without expansion")
        assert_eq(data["expand"], "from-env/sub", "variable expansion")
        assert_eq(data["bunEnvEq"], True, "Bun.env reflects loaded dotenv")
        assert_eq(data["metaEnvEq"], True, "import.meta.env reflects loaded dotenv")
        assert_eq(data["childShared"], "dev-local", "child process inherits loaded dotenv")

        # Direct `home probe.ts` invocation
        res_direct = run_home(["probe.ts"], d)
        data_direct = json.loads(res_direct.stdout.strip().splitlines()[-1])
        assert_eq(data_direct["shared"], "dev-local", "direct script loads dotenv")

        # `home -e` invocation
        res_eval = run_home(["-e", "console.log(process.env.TEST_ENV_SHARED)"], d)
        assert_eq(res_eval.stdout.strip(), "dev-local", "home -e loads dotenv")

        # NODE_ENV=production
        res_prod = run_home(["run", "probe.ts"], d, {"NODE_ENV": "production"})
        data_prod = json.loads(res_prod.stdout.strip().splitlines()[-1])
        assert_eq(data_prod["shared"], "prod-local", "production precedence")
        assert_eq(data_prod["mode"], "production", "production mode file loaded")

        # BUN_ENV overrides NODE_ENV for file selection
        res_bun_env = run_home(
            ["run", "probe.ts"],
            d,
            {"NODE_ENV": "development", "BUN_ENV": "production"},
        )
        data_bun_env = json.loads(res_bun_env.stdout.strip().splitlines()[-1])
        assert_eq(data_bun_env["shared"], "prod-local", "BUN_ENV overrides NODE_ENV")
        assert_eq(data_bun_env["mode"], "production", "BUN_ENV selects production")


def test_grammar_and_expansion() -> None:
    with tempfile.TemporaryDirectory(prefix="home-dotenv-grammar-") as td:
        d = Path(td)
        (d / ".env").write_bytes(
            b"# comment line\n"
            b"TEST_ENV_PLAIN=hello # inline comment\n"
            b"TEST_ENV_COLON: colon-val\n"
            b"export TEST_ENV_EXPORTED=yes\n"
            b"export=export-as-key\n"
            b'TEST_ENV_DOUBLE="line1\\nline2\\r\\"$TEST_ENV_PLAIN"\n'
            b"TEST_ENV_SINGLE='single $TEST_ENV_PLAIN'\n"
            b"TEST_ENV_BACKTICK=`multi\r\nline`\n"
            b"TEST_ENV_DEFAULT=${TEST_ENV_MISSING:-fallback}\n"
            b"TEST_ENV_ESCAPED=\\$TEST_ENV_PLAIN\n"
            b"TEST_ENV_DUP=first\n"
            b"TEST_ENV_DUP=second\n"
            b"NOT_A_VALID_LINE\n"
        )
        res = run_home(
            [
                "-e",
                "console.log(JSON.stringify({"
                "plain: process.env.TEST_ENV_PLAIN,"
                "colon: process.env.TEST_ENV_COLON,"
                "exported: process.env.TEST_ENV_EXPORTED,"
                "exportKey: process.env.export,"
                "dbl: process.env.TEST_ENV_DOUBLE,"
                "sgl: process.env.TEST_ENV_SINGLE,"
                "bt: process.env.TEST_ENV_BACKTICK,"
                "def: process.env.TEST_ENV_DEFAULT,"
                "esc: process.env.TEST_ENV_ESCAPED,"
                "dup: process.env.TEST_ENV_DUP"
                "}))",
            ],
            d,
        )
        data = json.loads(res.stdout.strip().splitlines()[-1])
        assert_eq(data["plain"], "hello", "inline comment stripped")
        assert_eq(data["colon"], "colon-val", "colon separator")
        assert_eq(data["exported"], "yes", "export prefix")
        assert_eq(data["exportKey"], "export-as-key", "export as key")
        assert_eq(data["dbl"], 'line1\nline2\r\\"hello', "double quote escapes and expansion")
        assert_eq(data["sgl"], "single hello", "single quote expansion")
        assert_eq(data["bt"], "multi\nline", "backtick multiline CRLF normalized")
        assert_eq(data["def"], "fallback", "default value expansion")
        assert_eq(data["esc"], "$TEST_ENV_PLAIN", "escaped dollar")
        assert_eq(data["dup"], "second", "same-file later line wins")


def test_cli_flags_and_bunfig() -> None:
    with tempfile.TemporaryDirectory(prefix="home-dotenv-flags-") as td:
        d = Path(td)
        (d / ".env").write_text("TEST_ENV_DEFAULT=default\n", encoding="utf-8")
        (d / "a.env").write_text("TEST_ENV_A=a\nTEST_ENV_OVR=from-a\n", encoding="utf-8")
        (d / "b.env").write_text("TEST_ENV_B=b\nTEST_ENV_OVR=from-b\n", encoding="utf-8")
        (d / "probe.ts").write_text(
            "console.log(JSON.stringify({"
            "def: process.env.TEST_ENV_DEFAULT ?? null,"
            "a: process.env.TEST_ENV_A ?? null,"
            "b: process.env.TEST_ENV_B ?? null,"
            "ovr: process.env.TEST_ENV_OVR ?? null"
            "}));\n",
            encoding="utf-8",
        )

        # Repeated --env-file disables default .env; later file wins
        res = run_home(["--env-file", "a.env", "--env-file=b.env", "run", "probe.ts"], d)
        data = json.loads(res.stdout.strip().splitlines()[-1])
        assert_eq(data, {"def": None, "a": "a", "b": "b", "ovr": "from-b"}, "repeated --env-file")

        # Comma-separated --env-file after `run`
        res_comma = run_home(["run", "--env-file=a.env,b.env", "probe.ts"], d)
        data_comma = json.loads(res_comma.stdout.strip().splitlines()[-1])
        assert_eq(data_comma, {"def": None, "a": "a", "b": "b", "ovr": "from-b"}, "comma --env-file")

        # Empty --env-file='' disables defaults
        res_empty = run_home(["--env-file=", "run", "probe.ts"], d)
        data_empty = json.loads(res_empty.stdout.strip().splitlines()[-1])
        assert_eq(data_empty["def"], None, "empty --env-file disables default")

        # Missing --env-file silently ignored and disables defaults
        res_miss = run_home(["--env-file=does-not-exist.env", "run", "probe.ts"], d)
        data_miss = json.loads(res_miss.stdout.strip().splitlines()[-1])
        assert_eq(data_miss["def"], None, "missing --env-file disables default")

        # --no-env-file disables defaults
        res_no = run_home(["--no-env-file", "run", "probe.ts"], d)
        data_no = json.loads(res_no.stdout.strip().splitlines()[-1])
        assert_eq(data_no["def"], None, "--no-env-file disables default")

        # --no-env-file + explicit --env-file still loads explicit file
        res_both = run_home(["--no-env-file", "--env-file=a.env", "run", "probe.ts"], d)
        data_both = json.loads(res_both.stdout.strip().splitlines()[-1])
        assert_eq(data_both, {"def": None, "a": "a", "b": None, "ovr": "from-a"}, "--no-env-file + --env-file")

        # bunfig.toml env = false disables default .env
        (d / "bunfig.toml").write_text("env = false\n", encoding="utf-8")
        res_cfg = run_home(["run", "probe.ts"], d)
        data_cfg = json.loads(res_cfg.stdout.strip().splitlines()[-1])
        assert_eq(data_cfg["def"], None, "bunfig env = false disables default")

        # --no-config bypasses bunfig.toml
        res_nocfg = run_home(["--no-config", "run", "probe.ts"], d)
        data_nocfg = json.loads(res_nocfg.stdout.strip().splitlines()[-1])
        assert_eq(data_nocfg["def"], "default", "--no-config re-enables default")

        # bunfig.toml [env]\nfile = false disables default .env
        (d / "bunfig.toml").write_text("[env]\nfile = false\n", encoding="utf-8")
        res_cfg2 = run_home(["run", "probe.ts"], d)
        data_cfg2 = json.loads(res_cfg2.stdout.strip().splitlines()[-1])
        assert_eq(data_cfg2["def"], None, "bunfig [env] file = false disables default")


def test_home_test_node_env_and_test_files() -> None:
    with tempfile.TemporaryDirectory(prefix="home-dotenv-test-") as td:
        d = Path(td)
        (d / ".env").write_text(
            "NODE_ENV=development\n"
            "TEST_ENV_BASE=from-env\n"
            "TEST_ENV_SHARED=env\n"
            "TZ=America/Los_Angeles\n",
            encoding="utf-8",
        )
        (d / ".env.local").write_text(
            "TEST_ENV_LOCAL=should-not-load\n"
            "TEST_ENV_SHARED=local\n",
            encoding="utf-8",
        )
        (d / ".env.development").write_text(
            "TEST_ENV_DEV=should-not-load\n",
            encoding="utf-8",
        )
        (d / ".env.test").write_text(
            "TEST_ENV_SHARED=test\n"
            "TEST_ENV_ONLY_TEST=yes\n",
            encoding="utf-8",
        )
        (d / ".env.test.local").write_text(
            "TEST_ENV_SHARED=test-local\n",
            encoding="utf-8",
        )
        (d / "custom.env").write_text(
            "TEST_ENV_CUSTOM=loaded\n",
            encoding="utf-8",
        )
        (d / "env.test.ts").write_text(
            "import { test, expect } from 'bun:test';\n"
            "test('loads test dotenv and sets NODE_ENV=test', () => {\n"
            "  const expectedNodeEnv = process.env.TEST_ENV_EXPECT_NODE_ENV || 'test';\n"
            "  expect(process.env.NODE_ENV).toBe(expectedNodeEnv);\n"
            "  expect(Bun.env.NODE_ENV).toBe(expectedNodeEnv);\n"
            "  expect(import.meta.env.NODE_ENV).toBe(expectedNodeEnv);\n"
            "  if (process.env.TEST_ENV_CUSTOM_MODE === '1') {\n"
            "    expect(process.env.TEST_ENV_CUSTOM).toBe('loaded');\n"
            "    expect(process.env.TEST_ENV_BASE).toBeUndefined();\n"
            "    return;\n"
            "  }\n"
            "  expect(process.env.TEST_ENV_BASE).toBe('from-env');\n"
            "  expect(process.env.TEST_ENV_SHARED).toBe('test-local');\n"
            "  expect(process.env.TEST_ENV_ONLY_TEST).toBe('yes');\n"
            "  expect(process.env.TEST_ENV_LOCAL).toBeUndefined();\n"
            "  expect(process.env.TEST_ENV_DEV).toBeUndefined();\n"
            "  expect(process.env.TZ).toBe('America/Los_Angeles');\n"
            "});\n",
            encoding="utf-8",
        )

        # Default home test: NODE_ENV=test (not overwritten by .env), skips .env.local
        run_home(["test", "env.test.ts"], d)

        # Pre-set NODE_ENV=production is preserved, still loads .env.test* and skips .env.local
        run_home(
            ["test", "env.test.ts"],
            d,
            {"NODE_ENV": "production", "TEST_ENV_EXPECT_NODE_ENV": "production"},
        )

        # Explicit --env-file in home test disables default .env* but keeps NODE_ENV=test
        run_home(
            ["test", "--env-file=custom.env", "env.test.ts"],
            d,
            {"TEST_ENV_CUSTOM_MODE": "1"},
        )

    # Bare `home test` in a JS/TS project with `.env` as a directory
    with tempfile.TemporaryDirectory(prefix="home-dotenv-dir-") as td:
        d = Path(td)
        (d / "package.json").write_text('{"name":"dotenv-dir-test"}\n', encoding="utf-8")
        (d / ".env").mkdir()
        (d / ".env.test").write_text("TEST_ENV_DIR_SAFE=yes\n", encoding="utf-8")
        (d / "dir.test.ts").write_text(
            "import { test, expect } from 'bun:test';\n"
            "test('ignores .env directory and loads .env.test', () => {\n"
            "  expect(process.env.NODE_ENV).toBe('test');\n"
            "  expect(process.env.TEST_ENV_DIR_SAFE).toBe('yes');\n"
            "});\n",
            encoding="utf-8",
        )
        res_bare = run_home(["test"], d)
        assert "PASS" in res_bare.stdout, f"expected PASS in stdout, got: {res_bare.stdout!r}"


def test_workspace_package_scripts_do_not_inherit_default_env() -> None:
    with tempfile.TemporaryDirectory(prefix="home-dotenv-ws-") as td:
        d = Path(td)
        (d / ".env").write_text("TEST_ENV_LEAK=should-not-leak\n", encoding="utf-8")
        (d / "explicit.env").write_text("TEST_ENV_EXPLICIT=from-explicit\n", encoding="utf-8")
        (d / "package.json").write_text(
            json.dumps({"name": "root", "workspaces": ["packages/*"]}),
            encoding="utf-8",
        )
        pkg_dir = d / "packages" / "app"
        pkg_dir.mkdir(parents=True)
        (pkg_dir / "package.json").write_text(
            json.dumps(
                {
                    "name": "app",
                    "scripts": {
                        "check": "printf 'LEAK=%s;EXP=%s\\n' \"$TEST_ENV_LEAK\" \"$TEST_ENV_EXPLICIT\"",
                    },
                }
            ),
            encoding="utf-8",
        )

        res = run_home(["run", "--filter", "app", "check"], d)
        assert_eq(res.stdout.strip(), "LEAK=;EXP=", "workspace script must not inherit default .env")

        res_exp = run_home(["run", "--filter", "app", "--env-file", "explicit.env", "check"], d)
        assert_eq(
            res_exp.stdout.strip(),
            "LEAK=;EXP=from-explicit",
            "workspace script receives explicit --env-file",
        )


def main() -> int:
    if not HOME_BIN.exists():
        print(f"error: home binary not found at {HOME_BIN}", file=sys.stderr)
        return 1
    tests = [
        test_default_precedence_and_visibility,
        test_grammar_and_expansion,
        test_cli_flags_and_bunfig,
        test_home_test_node_env_and_test_files,
        test_workspace_package_scripts_do_not_inherit_default_env,
    ]
    for fn in tests:
        fn()
        print(f"PASS {fn.__name__}")
    print(f"All {len(tests)} dotenv integration suites passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
