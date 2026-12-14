#!/usr/bin/env python3
"""End-to-end tests for `home-tool run --check` (#785).

Verifies:
1. `--check` refuses to execute TypeScript with type errors (exit 1, TS2322, no side effects).
2. Default `run` skips checking and executes TypeScript directly.
3. Multi-file import graphs are checked and cached by SHA-256 content hashes.
4. Editing a transitive dependency invalidates the check cache.
5. `--check --sound` enforces Home sound-mode rules (HM9001).
6. `bunfig.toml` and `home.toml` `[run]` config keys (`check`, `sound`) and `--no-check`.
"""

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
HOME_TOOL = os.path.join(REPO_ROOT, "zig-out", "bin", "home-tool")


def run_bounded(cmd, cwd, env, timeout=30):
    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
        env=env,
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


class RunCheckCliTests(unittest.TestCase):
    def setUp(self):
        if not os.path.isfile(HOME_TOOL):
            self.skipTest(f"home-tool binary not built at {HOME_TOOL}")
        self.tmp = tempfile.mkdtemp(prefix="home_run_check_")
        self.cache_dir = os.path.join(self.tmp, "cache")
        self.env = os.environ.copy()
        self.env["HOME_RUN_CHECK_CACHE_DIR"] = self.cache_dir
        self.env.pop("HOME_RUN_CHECK", None)
        self.env.pop("HOME_RUN_SOUND", None)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_check_blocks_type_errors_while_default_skips_checking(self):
        d = os.path.join(self.tmp, "basic")
        os.makedirs(d)
        marker = os.path.join(d, "executed.txt")
        bad_ts = os.path.join(d, "bad.ts")
        with open(bad_ts, "w") as f:
            f.write(
                'import fs from "node:fs";\n'
                'const n: number = "not a number";\n'
                f'fs.writeFileSync({marker!r}, "ran");\n'
                'console.log("RAN:" + n);\n'
            )

        rc, out, err = run_bounded([HOME_TOOL, "run", "--check", bad_ts], d, self.env)
        self.assertEqual(rc, 1, f"expected rc=1, got {rc}; out={out!r} err={err!r}")
        self.assertIn("TS2322", err)
        self.assertEqual(out.strip(), "")
        self.assertFalse(os.path.exists(marker))

        rc, out, err = run_bounded([HOME_TOOL, "run", bad_ts], d, self.env)
        self.assertEqual(rc, 0, f"expected rc=0 without --check, got {rc}; err={err!r}")
        self.assertIn("RAN:not a number", out)
        self.assertTrue(os.path.exists(marker))

    def test_multifile_graph_cache_and_transitive_invalidation(self):
        d = os.path.join(self.tmp, "graph")
        os.makedirs(d)
        helper_ts = os.path.join(d, "helper.ts")
        good_ts = os.path.join(d, "good.ts")
        with open(helper_ts, "w") as f:
            f.write("export function add(a: number, b: number): number { return a + b; }\n")
        with open(good_ts, "w") as f:
            f.write(
                'import { add } from "./helper";\n'
                'const sum: number = add(20, 22);\n'
                'console.log("SUM:" + sum);\n'
            )

        rc, out, err = run_bounded([HOME_TOOL, "run", "--check", good_ts], d, self.env)
        self.assertEqual(rc, 0, f"cold --check failed: {err!r}")
        self.assertIn("SUM:42", out)

        manifests = []
        for root, _, files in os.walk(self.cache_dir):
            for fn in files:
                if fn.endswith(".manifest"):
                    manifests.append(os.path.join(root, fn))
        self.assertEqual(len(manifests), 1)
        with open(manifests[0]) as mf:
            content = mf.read()
        self.assertIn(helper_ts, content)
        self.assertIn(good_ts, content)

        # Repeated run hits cache and executes cleanly.
        rc, out, err = run_bounded([HOME_TOOL, "run", "--check", good_ts], d, self.env)
        self.assertEqual(rc, 0, f"warm --check failed: {err!r}")
        self.assertIn("SUM:42", out)

        # Editing transitive dependency invalidates the cache and blocks execution.
        with open(helper_ts, "w") as f:
            f.write('export function add(a: number, b: number): string { return String(a + b); }\n')
        rc, out, err = run_bounded([HOME_TOOL, "run", "--check", good_ts], d, self.env)
        self.assertEqual(rc, 1)
        self.assertIn("TS2322", err)
        self.assertNotIn("SUM:", out)

    def test_sound_mode_and_toml_config_discovery(self):
        d_sound = os.path.join(self.tmp, "sound")
        os.makedirs(d_sound)
        any_ts = os.path.join(d_sound, "any.ts")
        with open(any_ts, "w") as f:
            f.write('const value: any = 7;\nconsole.log("VAL:" + value);\n')

        rc, out, err = run_bounded([HOME_TOOL, "run", "--check", any_ts], d_sound, self.env)
        self.assertEqual(rc, 0, err)
        self.assertIn("VAL:7", out)

        rc, out, err = run_bounded([HOME_TOOL, "run", "--check", "--sound", any_ts], d_sound, self.env)
        self.assertEqual(rc, 1)
        self.assertIn("HM9001", err)
        self.assertEqual(out.strip(), "")

        d_bunfig = os.path.join(self.tmp, "bunfig")
        os.makedirs(d_bunfig)
        with open(os.path.join(d_bunfig, "bunfig.toml"), "w") as f:
            f.write("[run]\ncheck = true\n")
        bad_ts = os.path.join(d_bunfig, "bad.ts")
        with open(bad_ts, "w") as f:
            f.write('const n: number = "oops";\nconsole.log("BUNFIG:" + n);\n')

        rc, out, err = run_bounded([HOME_TOOL, "run", bad_ts], d_bunfig, self.env)
        self.assertEqual(rc, 1)
        self.assertIn("TS2322", err)
        self.assertEqual(out.strip(), "")

        rc, out, err = run_bounded([HOME_TOOL, "run", "--no-check", bad_ts], d_bunfig, self.env)
        self.assertEqual(rc, 0, err)
        self.assertIn("BUNFIG:oops", out)

        d_home = os.path.join(self.tmp, "hometoml")
        os.makedirs(d_home)
        with open(os.path.join(d_home, "home.toml"), "w") as f:
            f.write("[run]\ncheck = true\nsound = true\n")
        any_home = os.path.join(d_home, "any.ts")
        with open(any_home, "w") as f:
            f.write('const value: any = 9;\nconsole.log("HOME:" + value);\n')

        rc, out, err = run_bounded([HOME_TOOL, "run", any_home], d_home, self.env)
        self.assertEqual(rc, 1)
        self.assertIn("HM9001", err)
        self.assertEqual(out.strip(), "")


if __name__ == "__main__":
    unittest.main()
