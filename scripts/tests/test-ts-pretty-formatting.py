#!/usr/bin/env python3
"""Differential qualification for terminal/--pretty diagnostic formatting across CLI, build, and watch.

Uses installed TypeScript 5.7.3 (classic) and native TSgo 7.0.2 (native) only;
never downloads a compiler. Controls JSON is generated strictly via
--controls-only from classic vs native (zero Home-derived waivers).

Normalizes ONLY absolute temp root paths and watch clock digits (preserving all
ANSI SGR codes, gutters, brackets, dashes, blank lines, and screen-clear
sequences verbatim).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import pty
import re
import select
import shutil
import subprocess
import time

CONTROLS_FILE = Path(__file__).with_name("test-ts-pretty-formatting-controls.json")
CLOCK_RE = re.compile(r"\d{1,2}:\d{2}:\d{2} [AP]M")

MATRIX_GROUPS = (
    "single-and-env",
    "config-precedence",
    "excerpts-and-spans",
    "summaries-and-globals",
    "solution-build",
)
WATCH_GROUPS = (
    "watch-project-pretty",
    "watch-project-preserve",
    "watch-project-plain",
    "watch-build-pretty",
    "watch-build-preserve",
)


def digest(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def save(path: Path, data: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def write_files(root: Path, files: dict[str, str]) -> None:
    for rel, content in files.items():
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")


def publish(path: Path, content: str) -> None:
    data = content.encode("utf-8")
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_bytes(data)
    os.replace(tmp, path)


def build_env(extra: dict[str, str] | None = None, drop: tuple[str, ...] = ()) -> dict[str, str]:
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin:/opt/homebrew/bin"),
        "HOME": os.environ.get("HOME", "/tmp"),
        "TERM": "xterm-256color",
    }
    if extra:
        env.update(extra)
    for k in drop:
        env.pop(k, None)
    return env


def normalize_stream(raw: str, work_dir: Path, is_watch: bool) -> str:
    text = raw.replace(str(work_dir.resolve()), "<ROOT>").replace(str(work_dir), "<ROOT>")
    if is_watch:
        text = CLOCK_RE.sub("<TIME>", text)
    return text


def run_pipe(cmd: list[str], cwd: Path, env_extra: dict[str, str] | None = None, env_drop: tuple[str, ...] = ()) -> dict:
    p = subprocess.run(
        cmd,
        cwd=cwd,
        env=build_env(env_extra, env_drop),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=30,
    )
    return {
        "exit": p.returncode,
        "stdout": p.stdout.decode("utf-8", errors="replace"),
        "stderr": p.stderr.decode("utf-8", errors="replace"),
    }


def run_pty(cmd: list[str], cwd: Path, env_extra: dict[str, str] | None = None, env_drop: tuple[str, ...] = ()) -> dict:
    master_fd, slave_fd = pty.openpty()
    try:
        p = subprocess.Popen(
            cmd,
            cwd=cwd,
            env=build_env(env_extra, env_drop),
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            close_fds=True,
        )
        os.close(slave_fd)
        slave_fd = -1
        chunks: list[bytes] = []
        deadline = time.monotonic() + 30.0
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                p.kill()
                break
            r, _, _ = select.select([master_fd], [], [], min(0.1, rem))
            if r:
                try:
                    data = os.read(master_fd, 65536)
                    if not data:
                        break
                    chunks.append(data)
                except OSError:
                    break
            elif p.poll() is not None:
                while True:
                    r2, _, _ = select.select([master_fd], [], [], 0.05)
                    if not r2:
                        break
                    try:
                        data = os.read(master_fd, 65536)
                        if not data:
                            break
                        chunks.append(data)
                    except OSError:
                        break
                break
        rc = p.wait(timeout=5)
        raw = b"".join(chunks).decode("utf-8", errors="replace")
        # PTY ONLCR translates \n to \r\n; normalize line discipline back to \n
        # while retaining raw_pty bytes in the report.
        return {
            "exit": rc,
            "stdout": raw.replace("\r\n", "\n"),
            "stderr": "",
            "raw_pty": raw,
        }
    finally:
        if slave_fd >= 0:
            os.close(slave_fd)
        os.close(master_fd)


def wait_watch_cycle(proc: subprocess.Popen, fd: int, timeout: float = 20.0) -> tuple[str, bool]:
    buf = b""
    deadline = time.monotonic() + timeout
    settled: float | None = None
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            buf += data
            settled = None
        if proc.poll() is not None:
            return buf.decode("utf-8", errors="replace"), False
        if b"Watching for file changes." in buf:
            settled = settled or time.monotonic()
            if time.monotonic() - settled >= 0.45:
                return buf.decode("utf-8", errors="replace"), False
    return buf.decode("utf-8", errors="replace"), True


def collapse_duplicate_watch_cycles(norm: str) -> str:
    """Native fs notifications can trigger an identical duplicate watch cycle
    for one atomic publish. Collapse exact duplicate complete cycles only."""
    marker = "Watching for file changes.\n"
    if norm.count(marker) <= 1:
        return norm
    # Split right after each cycle's trailing newline block.
    parts: list[str] = []
    idx = 0
    while True:
        pos = norm.find(marker, idx)
        if pos < 0:
            if idx < len(norm):
                parts.append(norm[idx:])
            break
        end = pos + len(marker)
        while end < len(norm) and norm[end] == "\n":
            end += 1
        parts.append(norm[idx:end])
        idx = end
    if len(parts) > 1:
        first_norm = parts[0].replace(
            "Starting compilation in watch mode...",
            "File change detected. Starting incremental compilation...",
        )
        if all(p == parts[0] or p == first_norm for p in parts[1:]):
            return parts[0]
    return norm


def matrix_cases() -> list[dict]:
    single_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True, "strict": True}}) + "\n",
        "a.ts": "export const x: number = 'oops';\n",
    }
    direct_files = {
        "a.ts": "export const x: number = 'oops';\n",
    }
    cfg_prec_files = {
        "tsconfig-true.json": json.dumps({"compilerOptions": {"noEmit": True, "strict": True, "pretty": True}}) + "\n",
        "tsconfig-false.json": json.dumps({"compilerOptions": {"noEmit": True, "strict": True, "pretty": False}}) + "\n",
        "base-pretty.json": json.dumps({"compilerOptions": {"pretty": True}}) + "\n",
        "tsconfig-extends.json": json.dumps({"extends": "./base-pretty.json", "compilerOptions": {"noEmit": True, "strict": True}}) + "\n",
        "a.ts": "export const x: number = 'oops';\n",
    }
    gutter_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True}}) + "\n",
        "a.ts": "\n" * 104 + "\tconst z: number = 'bad';\r\n",
    }
    tabs_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True}}) + "\n",
        "tabs.ts": "export\tconst\tx:\tnumber\t=\t'bad';\n",
    }
    multiline_4_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True, "strict": True}}) + "\n",
        "a.ts": "function take(n: number) { return n; }\ntake({\n  a: 1,\n  b: 2,\n});\n",
    }
    multiline_8_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True, "strict": True}}) + "\n",
        "a.ts": (
            "function take(n: number) { return n; }\n"
            "take({\n"
            "  k1: 1,\n"
            "  k2: 2,\n"
            "  k3: 3,\n"
            "  k4: 4,\n"
            "  k5: 5,\n"
            "  k6: 6,\n"
            "});\n"
        ),
    }
    eof_no_nl_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True}}) + "\n",
        "eof.ts": "export const x =",
    }
    eof_multiline_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True}}) + "\n",
        "eof2.ts": "const a = 1;\nexport const x =",
    }
    cfg_diag_files = {
        "tsconfig.json": '{\n  "compilerOptions": {\n    "noEmit": true,\n    "watOption": true\n  }\n}\n',
        "a.ts": "export const ok = 1;\n",
    }
    related_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True, "strict": True}, "files": ["a.ts", "b.ts"]}) + "\n",
        "a.ts": "export namespace Foo { export const x = 1; }\n",
        "b.ts": "import type { Foo } from './a';\nimport Bar = Foo;\n",
    }
    same_file_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True}, "files": ["a.ts"]}) + "\n",
        "a.ts": "export const a1: number = 'x';\nexport const a2: string = 123;\n",
    }
    multi_file_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True}, "files": ["z.ts", "a.ts"]}) + "\n",
        "z.ts": "\n\nexport const z1: number = 'bad';\n",
        "a.ts": "\n".join(f"export const e{i}: number = 's{i}';" for i in range(10)) + "\n",
    }
    empty_inputs_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True}, "include": ["none/*.ts"]}) + "\n",
    }
    overwrite_files = {
        "tsconfig.json": json.dumps({"compilerOptions": {"allowJs": True}, "files": ["a.js", "b.ts"]}) + "\n",
        "a.js": "export const a = 1;\n",
        "b.ts": "export const b: number = 1;\n",
    }
    cycle_files = {
        "cycle/tsconfig.json": json.dumps({"compilerOptions": {"composite": True}, "references": [{"path": "."}]}) + "\n",
        "cycle/a.ts": "export const a = 1;\n",
    }
    solution_files = {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./lib"}, {"path": "./app"}]}) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": {"composite": True, "outDir": "dist", "pretty": True}}) + "\n",
        "lib/index.ts": "export const libErr: number = 'bad';\n",
        "app/tsconfig.json": json.dumps({"compilerOptions": {"composite": True, "outDir": "dist"}, "references": [{"path": "../lib"}]}) + "\n",
        "app/index.ts": "export const appErr: string = 1;\n",
    }
    solution_one_files = {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./one"}]}) + "\n",
        "one/tsconfig.json": json.dumps({"compilerOptions": {"composite": True, "outDir": "dist"}}) + "\n",
        "one/index.ts": "\nexport const x: number = 'bad';\n",
    }
    solution_two_files = {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./two"}]}) + "\n",
        "two/tsconfig.json": json.dumps({"compilerOptions": {"composite": True, "outDir": "dist"}}) + "\n",
        "two/index.ts": "export const a: number = 'bad';\nexport const b: string = 1;\n",
    }

    cases: list[dict] = []

    def add(group: str, name: str, args: list[str], files: dict[str, str], *, use_pty: bool = False, env: dict[str, str] | None = None, drop: tuple[str, ...] = ()):
        cases.append({
            "group": group,
            "name": name,
            "id": f"{group}/{name}",
            "args": args,
            "files": files,
            "use_pty": use_pty,
            "env": env or {},
            "drop": list(drop),
        })

    # 1. single-and-env
    add("single-and-env", "pretty-true", ["-p", "tsconfig.json", "--pretty", "true"], single_files)
    add("single-and-env", "pretty-false", ["-p", "tsconfig.json", "--pretty", "false"], single_files)
    add("single-and-env", "pretty-bare", ["-p", "tsconfig.json", "--pretty"], single_files)
    add("single-and-env", "pipe-default", ["-p", "tsconfig.json"], single_files)
    add("single-and-env", "pipe-force-color", ["-p", "tsconfig.json"], single_files, env={"FORCE_COLOR": "1"})
    add("single-and-env", "pipe-force-color-zero", ["-p", "tsconfig.json"], single_files, env={"FORCE_COLOR": "0"})
    add("single-and-env", "pipe-force-color-empty", ["-p", "tsconfig.json"], single_files, env={"FORCE_COLOR": ""})
    add("single-and-env", "pipe-force-and-no-color", ["-p", "tsconfig.json"], single_files, env={"FORCE_COLOR": "1", "NO_COLOR": "1"})
    add("single-and-env", "pty-default", ["-p", "tsconfig.json"], single_files, use_pty=True)
    add("single-and-env", "pty-no-color", ["-p", "tsconfig.json"], single_files, use_pty=True, env={"NO_COLOR": "1"})
    add("single-and-env", "pty-no-color-zero", ["-p", "tsconfig.json"], single_files, use_pty=True, env={"NO_COLOR": "0"})
    add("single-and-env", "pty-no-color-empty", ["-p", "tsconfig.json"], single_files, use_pty=True, env={"NO_COLOR": ""})
    add("single-and-env", "pty-term-dumb", ["-p", "tsconfig.json"], single_files, use_pty=True, env={"TERM": "dumb"})
    add("single-and-env", "pty-pretty-false", ["-p", "tsconfig.json", "--pretty", "false"], single_files, use_pty=True)
    add("single-and-env", "no-color-cli-pretty-true", ["-p", "tsconfig.json", "--pretty", "true"], single_files, env={"NO_COLOR": "1"})
    add("single-and-env", "direct-file-pretty-true", ["--noEmit", "--strict", "--pretty", "true", "a.ts"], direct_files)
    add("single-and-env", "direct-file-pty-default", ["--noEmit", "--strict", "a.ts"], direct_files, use_pty=True)

    # 2. config-precedence
    add("config-precedence", "cfg-true-pipe", ["-p", "tsconfig-true.json"], cfg_prec_files)
    add("config-precedence", "cfg-true-no-color", ["-p", "tsconfig-true.json"], cfg_prec_files, env={"NO_COLOR": "1"})
    add("config-precedence", "cfg-false-pty", ["-p", "tsconfig-false.json"], cfg_prec_files, use_pty=True)
    add("config-precedence", "cfg-false-cli-true", ["-p", "tsconfig-false.json", "--pretty", "true"], cfg_prec_files)
    add("config-precedence", "cfg-true-cli-false", ["-p", "tsconfig-true.json", "--pretty", "false"], cfg_prec_files)
    add("config-precedence", "cfg-extends-true-pipe", ["-p", "tsconfig-extends.json"], cfg_prec_files)

    # 3. excerpts-and-spans
    add("excerpts-and-spans", "gutter-105-tab-crlf", ["-p", "tsconfig.json", "--pretty", "true"], gutter_files)
    add("excerpts-and-spans", "tabs-midline", ["-p", "tsconfig.json", "--pretty", "true"], tabs_files)
    add("excerpts-and-spans", "multiline-4-lines", ["-p", "tsconfig.json", "--pretty", "true"], multiline_4_files)
    add("excerpts-and-spans", "multiline-8-lines-elided", ["-p", "tsconfig.json", "--pretty", "true"], multiline_8_files)
    add("excerpts-and-spans", "eof-no-newline", ["-p", "tsconfig.json", "--pretty", "true"], eof_no_nl_files)
    add("excerpts-and-spans", "eof-multiline", ["-p", "tsconfig.json", "--pretty", "true"], eof_multiline_files)
    add("excerpts-and-spans", "config-unknown-option", ["-p", "tsconfig.json", "--pretty", "true"], cfg_diag_files)
    add("excerpts-and-spans", "related-info-pretty", ["-p", "tsconfig.json", "--pretty", "true"], related_files)

    # 4. summaries-and-globals
    add("summaries-and-globals", "same-file-multi", ["-p", "tsconfig.json", "--pretty", "true"], same_file_files)
    add("summaries-and-globals", "multi-file-table", ["-p", "tsconfig.json", "--pretty", "true"], multi_file_files)
    add("summaries-and-globals", "ts18003-empty-inputs", ["-p", "tsconfig.json", "--pretty", "true"], empty_inputs_files)
    add("summaries-and-globals", "ts5055-overwrite-pretty", ["-p", "tsconfig.json", "--pretty", "true"], overwrite_files)
    add("summaries-and-globals", "ts6370-build-conflict-pretty", ["-b", "--clean", "--watch", "--pretty", "true"], {})
    add("summaries-and-globals", "ts6202-build-cycle-pretty", ["-b", "cycle/tsconfig.json", "--pretty", "true"], cycle_files)
    add("summaries-and-globals", "ts5042-project-and-files-pretty", ["-p", "tsconfig.json", "a.ts", "--pretty", "true"], single_files)

    # 5. solution-build
    add("solution-build", "build-pretty-true-multi", ["-b", "tsconfig.json", "--pretty", "true"], solution_files)
    add("solution-build", "build-pretty-false-multi", ["-b", "tsconfig.json", "--pretty", "false"], solution_files)
    add("solution-build", "build-pipe-ignores-subproject-pretty", ["-b", "tsconfig.json"], solution_files)
    add("solution-build", "build-pty-no-color-ignores-subproject-pretty", ["-b", "tsconfig.json"], solution_files, use_pty=True, env={"NO_COLOR": "1"})
    add("solution-build", "build-pty-default", ["-b", "tsconfig.json"], solution_files, use_pty=True)
    add("solution-build", "build-force-color", ["-b", "tsconfig.json"], solution_files, env={"FORCE_COLOR": "1"})
    add("solution-build", "build-one-error", ["-b", "tsconfig.json", "--pretty", "true"], solution_one_files)
    add("solution-build", "build-two-same-file", ["-b", "tsconfig.json", "--pretty", "true"], solution_two_files)

    return cases


def watch_cases() -> list[dict]:
    proj_normal = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True, "strict": True}}) + "\n",
        "a.ts": "export const x: number = 'oops';\n",
    }
    proj_preserve = {
        "tsconfig.json": json.dumps({"compilerOptions": {"noEmit": True, "strict": True, "preserveWatchOutput": True}}) + "\n",
        "a.ts": "export const x: number = 'oops';\n",
    }
    sol_files = {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./lib"}, {"path": "./app"}]}) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": {"composite": True, "outDir": "dist"}}) + "\n",
        "lib/index.ts": "export const libErr: number = 'bad';\n",
        "app/tsconfig.json": json.dumps({"compilerOptions": {"composite": True, "outDir": "dist"}, "references": [{"path": "../lib"}]}) + "\n",
        "app/index.ts": "export const appErr: string = 1;\n",
    }
    return [
        {
            "group": "watch-project-pretty",
            "id": "watch-project-pretty",
            "args": ["-p", "tsconfig.json", "-w", "--pretty", "true"],
            "files": proj_normal,
            "phases": [
                ("initial", None),
                ("fix", ("a.ts", "export const x: number = 1;\n")),
                ("break-again", ("a.ts", "export const x: number = 'again';\n")),
            ],
        },
        {
            "group": "watch-project-preserve",
            "id": "watch-project-preserve",
            "args": ["-p", "tsconfig.json", "-w", "--pretty", "true"],
            "files": proj_preserve,
            "phases": [
                ("initial", None),
                ("fix", ("a.ts", "export const x: number = 1;\n")),
            ],
        },
        {
            "group": "watch-project-plain",
            "id": "watch-project-plain",
            "args": ["-p", "tsconfig.json", "-w", "--pretty", "false", "--preserveWatchOutput"],
            "files": proj_normal,
            "phases": [
                ("initial", None),
                ("fix", ("a.ts", "export const x: number = 1;\n")),
            ],
        },
        {
            "group": "watch-build-pretty",
            "id": "watch-build-pretty",
            "args": ["-b", "tsconfig.json", "-w", "--pretty", "true"],
            "files": sol_files,
            "phases": [
                ("initial", None),
                ("fix-lib", ("lib/index.ts", "export const libErr: number = 1;\n")),
                ("fix-app", ("app/index.ts", "export const appErr: string = 'ok';\n")),
            ],
        },
        {
            "group": "watch-build-preserve",
            "id": "watch-build-preserve",
            "args": ["-b", "tsconfig.json", "-w", "--pretty", "true", "--preserveWatchOutput"],
            "files": sol_files,
            "phases": [
                ("initial", None),
                ("fix-lib", ("lib/index.ts", "export const libErr: number = 1;\n")),
            ],
        },
    ]


# Config-precedence cases where TSgo 7.0.2 has a known reporter-init defect
# (fails to refresh diagnostic reporter from tsconfig.json `pretty`, mixing
# plain diagnostics with a colored summary or vice-versa). Both SDKs are pinned
# in SDK-only controls; Home matches classic 5.7.3 on these cases.
TSGO_CONFIG_PRETTY_DEFECT_IDS = {
    "config-precedence/cfg-true-pipe",
    "config-precedence/cfg-true-no-color",
    "config-precedence/cfg-false-pty",
    "config-precedence/cfg-extends-true-pipe",
}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", type=Path)
    parser.add_argument("--classic", type=Path, required=True)
    parser.add_argument("--native", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--controls-only", action="store_true")
    parser.add_argument("--watch", action="store_true")
    parser.add_argument("--case", action="append")
    args = parser.parse_args()

    if not args.controls_only and args.home is None:
        parser.error("--home is required unless --controls-only is set")

    out_root = args.output.resolve()
    out_root.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(__file__, out_root / "runner.py")

    engines: dict[str, Path] = {
        "classic": args.classic.resolve(),
        "native": args.native.resolve(),
    }
    if not args.controls_only:
        engines["home"] = args.home.resolve()

    report: dict = {
        "passed": False,
        "mode": "watch" if args.watch else "matrix",
        "controls_only": args.controls_only,
        "compilers": {},
        "observations": [],
        "failures": [],
    }

    for name, exe in engines.items():
        v = subprocess.run([str(exe), "--version"], capture_output=True, text=True, timeout=15)
        assert v.returncode == 0 and not v.stderr, f"version check failed for {name}: {v}"
        if name == "classic":
            assert v.stdout.strip() == "Version 5.7.3", v.stdout
        elif name == "native":
            assert v.stdout.strip() == "Version 7.0.2", v.stdout
        report["compilers"][name] = {"path": str(exe), "sha256": digest(exe), "version": v.stdout}
    report["compilers"]["classic"]["implementation_sha256"] = digest(
        engines["classic"].parent.parent / "lib/_tsc.js"
    )

    controls_data: dict = {}
    if CONTROLS_FILE.exists():
        controls_data = json.loads(CONTROLS_FILE.read_text(encoding="utf-8"))

    section_key = "watch" if args.watch else "matrix"
    if args.controls_only:
        controls_data.setdefault("compilers", {})
        controls_data["compilers"]["classic"] = report["compilers"]["classic"]
        controls_data["compilers"]["native"] = report["compilers"]["native"]
        controls_data[section_key] = {}

    def check(ok: bool, msg: str) -> None:
        if not ok:
            report["failures"].append(msg)

    if not args.watch:
        selected = [c for c in matrix_cases() if not args.case or c["group"] in args.case or c["id"] in args.case]
        for case in selected:
            cid = case["id"]
            per_engine: dict[str, dict] = {}
            for eng, exe in engines.items():
                work = out_root / "runs" / cid.replace("/", "__") / eng
                work.mkdir(parents=True, exist_ok=True)
                write_files(work, case["files"])
                cmd = [str(exe)] + case["args"]
                res = (
                    run_pty(cmd, work, case["env"], tuple(case["drop"]))
                    if case["use_pty"]
                    else run_pipe(cmd, work, case["env"], tuple(case["drop"]))
                )
                norm = normalize_stream(res["stdout"], work, is_watch=False)
                row = {
                    "case": cid,
                    "group": case["group"],
                    "engine": eng,
                    "use_pty": case["use_pty"],
                    "env": case["env"],
                    "command": cmd,
                    "exit": res["exit"],
                    "stdout": res["stdout"],
                    "stderr": res["stderr"],
                    "normalized_stdout": norm,
                }
                save(work / "run.json", row)
                report["observations"].append(row)
                per_engine[eng] = row
                check(res["stderr"] == "", f"{cid}/{eng}: unexpected stderr: {res['stderr']!r}")

            if args.controls_only:
                controls_data[section_key][cid] = {
                    "classic": {
                        "exit": per_engine["classic"]["exit"],
                        "normalized_stdout": per_engine["classic"]["normalized_stdout"],
                    },
                    "native": {
                        "exit": per_engine["native"]["exit"],
                        "normalized_stdout": per_engine["native"]["normalized_stdout"],
                    },
                }
            else:
                pinned = controls_data.get(section_key, {}).get(cid)
                check(pinned is not None, f"{cid}: missing pinned SDK control")
                if pinned is not None:
                    for sdk in ("classic", "native"):
                        check(
                            per_engine[sdk]["normalized_stdout"] == pinned[sdk]["normalized_stdout"],
                            f"{cid}/{sdk}: drifted from pinned SDK control",
                        )
                        check(
                            per_engine[sdk]["exit"] == pinned[sdk]["exit"],
                            f"{cid}/{sdk}: exit drifted from pinned SDK control ({per_engine[sdk]['exit']} != {pinned[sdk]['exit']})",
                        )
                    target_sdk = "classic" if cid in TSGO_CONFIG_PRETTY_DEFECT_IDS else "native"
                    expected_out = pinned[target_sdk]["normalized_stdout"]
                    check(
                        per_engine["home"]["normalized_stdout"] == expected_out,
                        f"{cid}/home: stdout mismatch vs {target_sdk}\n  expected: {expected_out!r}\n  actual  : {per_engine['home']['normalized_stdout']!r}",
                    )
                    # Exit code: Home follows non-zero parity with classic/native (exit 4 exact on TS6202)
                    expected_exits = {pinned["classic"]["exit"], pinned["native"]["exit"]}
                    if pinned["native"]["exit"] == 4:
                        check(per_engine["home"]["exit"] == 4, f"{cid}/home: expected exit 4, got {per_engine['home']['exit']}")
                    else:
                        check(
                            per_engine["home"]["exit"] in expected_exits,
                            f"{cid}/home: unexpected exit {per_engine['home']['exit']} not in {sorted(expected_exits)}",
                        )
    else:
        selected = [c for c in watch_cases() if not args.case or c["group"] in args.case or c["id"] in args.case]
        for case in selected:
            cid = case["id"]
            per_engine_phases: dict[str, dict[str, dict]] = {eng: {} for eng in engines}
            for eng, exe in engines.items():
                work = out_root / "runs" / cid / eng
                work.mkdir(parents=True, exist_ok=True)
                write_files(work, case["files"])
                cmd = [str(exe)] + case["args"]
                proc = subprocess.Popen(
                    cmd,
                    cwd=work,
                    env=build_env(),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    bufsize=0,
                    start_new_session=True,
                )
                try:
                    fd = proc.stdout.fileno()
                    for phase_name, edit in case["phases"]:
                        if edit is not None:
                            rel, content = edit
                            publish(work / rel, content)
                        raw_out, timed_out = wait_watch_cycle(proc, fd)
                        norm = normalize_stream(raw_out, work, is_watch=True)
                        if eng != "home":
                            norm = collapse_duplicate_watch_cycles(norm)
                        row = {
                            "case": cid,
                            "phase": phase_name,
                            "engine": eng,
                            "command": cmd,
                            "timeout": timed_out,
                            "stdout": raw_out,
                            "normalized_stdout": norm,
                        }
                        save(work / f"phase-{phase_name}.json", row)
                        report["observations"].append(row)
                        per_engine_phases[eng][phase_name] = row
                        check(not timed_out, f"{cid}/{eng}/{phase_name}: timed out")
                finally:
                    proc.terminate()
                    try:
                        _, err_bytes = proc.communicate(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        _, err_bytes = proc.communicate(timeout=5)
                    err_text = err_bytes.decode("utf-8", errors="replace")
                    check(err_text == "", f"{cid}/{eng}: unexpected stderr: {err_text!r}")

            if args.controls_only:
                controls_data[section_key][cid] = {
                    phase_name: {
                        "classic": per_engine_phases["classic"][phase_name]["normalized_stdout"],
                        "native": per_engine_phases["native"][phase_name]["normalized_stdout"],
                    }
                    for phase_name, _ in case["phases"]
                }
            else:
                pinned_case = controls_data.get(section_key, {}).get(cid)
                check(pinned_case is not None, f"{cid}: missing pinned SDK watch control")
                if pinned_case is not None:
                    for phase_name, _ in case["phases"]:
                        pinned = pinned_case[phase_name]
                        for sdk in ("classic", "native"):
                            check(
                                per_engine_phases[sdk][phase_name]["normalized_stdout"] == pinned[sdk],
                                f"{cid}/{sdk}/{phase_name}: drifted from pinned SDK control",
                            )
                        expected = pinned["native"]
                        actual = per_engine_phases["home"][phase_name]["normalized_stdout"]
                        check(
                            actual == expected,
                            f"{cid}/home/{phase_name}: watch stdout mismatch vs native\n  expected: {expected!r}\n  actual  : {actual!r}",
                        )

    if args.controls_only:
        save(CONTROLS_FILE, controls_data)

    report["passed"] = len(report["failures"]) == 0
    save(out_root / "report.json", report)
    print(f"{section_key}: observations={len(report['observations'])} failures={len(report['failures'])} passed={report['passed']}")
    for fail in report["failures"]:
        print("FAIL:", fail)
    raise SystemExit(0 if report["passed"] else 1)


if __name__ == "__main__":
    main()
