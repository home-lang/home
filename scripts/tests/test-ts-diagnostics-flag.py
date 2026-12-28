#!/usr/bin/env python3
"""Goal 28 differential matrix and watch runner for --diagnostics and --extendedDiagnostics parity."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import select
import shutil
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group
import tempfile
import time
from pathlib import Path

CONTROL = Path(__file__).with_name("test-ts-diagnostics-flag-controls.json")
WATCH_TS_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\s*-\s*", re.MULTILINE)
BUILD_TS_RE = re.compile(r"^\[\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\]\s*", re.MULTILINE)
STAT_LINE_RE = re.compile(r"^([A-Za-z][A-Za-z0-9/ -]*):(\s+)(\d+(?:\.\d+)?(?:K|s)?)$")

KNOWN_STAT_PREFIXES = (
    "Files",
    "Lines",
    "Lines of ",
    "Identifiers",
    "Symbols",
    "Types",
    "Instantiations",
    "Memory used",
    "Memory allocs",
    "Assignability cache size",
    "Identity cache size",
    "Subtype cache size",
    "Strict subtype cache size",
    "I/O read",
    "I/O write",
    "I/O Read time",
    "I/O Write time",
    "Config time",
    "Config file parsing time",
    "Up-to-date check time",
    "BuildInfo read time",
    "Parse time",
    "ResolveModule time",
    "ResolveLibrary time",
    "Program time",
    "Bind time",
    "Check time",
    "transformTime time",
    "commentTime time",
    "printTime time",
    "Emit time",
    "Changes compute time",
    "Total time",
    "Build time",
    "Projects in scope",
    "Projects built",
    "Timestamps only updates",
    "Aggregate ",
)

STANDARD_REQUIRED_LABELS = [
    "Files",
    "Lines",
    "Identifiers",
    "Symbols",
    "Types",
    "Instantiations",
    "Memory used",
    "Parse time",
    "Bind time",
    "Total time",
]

EXTENDED_CLASSIC_REQUIRED_LABELS = [
    "Files",
    "Lines of Library",
    "Lines of Definitions",
    "Lines of TypeScript",
    "Lines of JavaScript",
    "Lines of JSON",
    "Lines of Other",
    "Identifiers",
    "Symbols",
    "Types",
    "Instantiations",
    "Memory used",
    "Assignability cache size",
    "Identity cache size",
    "Subtype cache size",
    "Strict subtype cache size",
    "I/O Read time",
    "Parse time",
    "Program time",
    "Bind time",
    "Total time",
]


def sha256_file(path: Path | str) -> str:
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def compiler_info(path: str) -> dict:
    p = Path(path).resolve()
    proc = _run_process_group([str(p), "--version"], capture_output=True, text=True, timeout=30)
    info = {
        "path": str(p),
        "sha256": sha256_file(p),
        "version": proc.stdout,
    }
    impl = p.parent.parent / "lib/_tsc.js"
    if impl.exists():
        info["implementation_sha256"] = sha256_file(impl)
    return info


def normalize_output(text: str, work_dir: Path) -> str:
    s = text.replace("\r\n", "\n")
    wd = str(work_dir.resolve())
    real_wd = os.path.realpath(wd)
    for prefix in sorted({wd, real_wd}, key=len, reverse=True):
        s = s.replace(prefix + "/", "<ROOT>/").replace(prefix, "<ROOT>")
    s = WATCH_TS_RE.sub("", s)
    s = BUILD_TS_RE.sub("", s)
    return s.replace("\x1bc", "")


def is_stat_label(label: str) -> bool:
    return any(label == p or (p.endswith(" ") and label.startswith(p)) for p in KNOWN_STAT_PREFIXES)


def parse_diagnostics_blocks(norm_text: str) -> list[dict]:
    """Parse structured TypeScript --diagnostics / --extendedDiagnostics blocks."""
    blocks: list[dict] = []
    cur_rows: list[tuple[int, str, str, int]] = []

    def flush() -> None:
        nonlocal cur_rows
        if not cur_rows:
            return
        labels = [r[1] for r in cur_rows]
        values = {r[1]: r[2] for r in cur_rows}
        widths = {r[3] for r in cur_rows}
        if labels[0] == "Projects in scope":
            kind = "aggregate"
        elif "Lines of TypeScript" in values:
            kind = "extended"
        else:
            kind = "standard"
        blocks.append({
            "kind": kind,
            "start_line": cur_rows[0][0],
            "end_line": cur_rows[-1][0],
            "labels": labels,
            "values": values,
            "aligned": len(widths) == 1,
        })
        cur_rows = []

    for idx, ln in enumerate(norm_text.splitlines()):
        m = STAT_LINE_RE.match(ln)
        if m and is_stat_label(m.group(1)):
            label = m.group(1)
            val = m.group(3)
            if cur_rows and label in ("Files", "Projects in scope"):
                flush()
            cur_rows.append((idx, label, val, len(ln)))
        else:
            flush()
    flush()
    return blocks


def extract_diagnostics(norm_text: str) -> list[str]:
    return [ln for ln in norm_text.splitlines() if ": error TS" in ln or ln.startswith("error TS")]


def collect_emitted_names(work_dir: Path) -> list[str]:
    names: list[str] = []
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if rel.startswith("dist/") or "/dist/" in rel:
            names.append(rel)
    return names


def write_fixture(work_dir: Path, files: dict[str, str]) -> None:
    if work_dir.exists():
        shutil.rmtree(work_dir)
    work_dir.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        p = work_dir / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content.encode("utf-8"))


def apply_edits(work_dir: Path, edits: dict[str, str | None]) -> None:
    for rel, content in edits.items():
        p = work_dir / rel
        if content is None:
            if p.exists():
                p.unlink()
            continue
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content.encode("utf-8"))


def cfg(extra: dict | None = None, include: list[str] | None = None) -> str:
    co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "Bundler",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        co.update(extra)
    obj: dict = {"compilerOptions": co}
    if include is not None:
        obj["include"] = include
    return json.dumps(obj, indent=2) + "\n"


def solution_files(lib_extra: dict | None = None, app_extra: dict | None = None) -> dict[str, str]:
    base_co: dict = {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "Bundler",
        "strict": True,
        "composite": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    lib_co = dict(base_co)
    if lib_extra:
        lib_co.update(lib_extra)
    app_co = dict(base_co)
    if app_extra:
        app_co.update(app_extra)
    return {
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({"compilerOptions": lib_co, "include": ["src/**/*"]}, indent=2) + "\n",
        "lib/src/a.ts": "export const a: number = 1;\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": app_co,
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/b.ts": "import { a } from '../../lib/src/a';\nexport const b: number = a + 1;\n",
    }


def basic_files() -> dict[str, str]:
    return {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
        "src/b.ts": "import { a } from './a';\nexport const b: number = a + 1;\n",
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(
        group: str,
        name: str,
        steps: list[dict],
        files: dict[str, str],
        is_json: bool = False,
        check_order: str | None = None,
    ) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
            "is_json": is_json,
            "check_order": check_order,
        })

    # 1. Standard --diagnostics --noEmit
    add("basic", "diagnostics-noemit", [{"args": ["--diagnostics", "--noEmit"]}], basic_files())

    # 2. --extendedDiagnostics --noEmit
    add("basic", "extended-diagnostics-noemit", [{"args": ["--extendedDiagnostics", "--noEmit"]}], basic_files())

    # 3. Both flags -> extendedDiagnostics takes precedence
    add("basic", "both-flags-extended-wins", [{"args": ["--diagnostics", "--extendedDiagnostics", "--noEmit"]}], basic_files())

    # 4. Exact line categorization for .ts + .d.ts
    add("basic", "ts-and-dts-line-counts", [
        {"args": ["--diagnostics", "--noEmit"]},
        {"args": ["--extendedDiagnostics", "--noEmit"]},
    ], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\nexport const b: number = 2;\n",
        "src/types.d.ts": "export type Num = number;\n",
    })

    # 5. Ordering: TSFILE + explainFiles before diagnostics block
    add("ordering", "emit-listemitted-explain", [
        {"args": ["--diagnostics", "--listEmittedFiles", "--explainFiles"]},
    ], basic_files(), check_order="tsfile_and_explain_before_stats")

    # 6. Ordering: --listFilesOnly + --diagnostics prints file list then stats block
    add("ordering", "list-files-only", [
        {"args": ["--diagnostics", "--listFilesOnly"]},
    ], basic_files(), check_order="list_files_before_stats")

    # 7. Ordering: type error printed before diagnostics block
    add("ordering", "with-type-error", [
        {"args": ["--diagnostics", "--noEmit"]},
    ], {
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const bad: number = 'oops';\n",
    }, check_order="error_before_stats")

    # 8. Config true + CLI false override
    add("config", "tsconfig-true-and-cli-false", [
        {"args": []},
        {"args": ["--diagnostics", "false", "--extendedDiagnostics", "false"]},
    ], {
        "tsconfig.json": cfg({"diagnostics": True, "extendedDiagnostics": True, "noEmit": True}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 9. --showConfig reports diagnostics and extendedDiagnostics without stats block
    add("config", "show-config", [
        {"args": ["--showConfig"]},
    ], {
        "tsconfig.json": cfg({"diagnostics": True, "extendedDiagnostics": True}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    }, is_json=True)

    # 10. Invalid non-boolean diagnostics value in tsconfig -> TS5024
    add("config", "invalid-type-ts5024", [
        {"args": []},
    ], {
        "tsconfig.json": cfg({"diagnostics": "yes", "noEmit": True}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 11. Positional CLI root file without tsconfig
    add("positional", "root-file", [
        {"args": ["src/a.ts", "--noEmit", "--diagnostics"]},
    ], {
        "src/a.ts": "export const a: number = 1;\nexport const b = a + 2;\n",
    })

    # 12. Incremental cold + warm both print diagnostics block
    add("incremental", "cold-and-warm", [
        {"args": ["--diagnostics"]},
        {"args": ["--diagnostics"]},
    ], {
        "tsconfig.json": cfg({"incremental": True}, ["src/**/*"]),
        "src/a.ts": "export const a: number = 1;\n",
    })

    # 13. Solution -b --diagnostics cold + warm
    add("build", "solution-diagnostics-cold-warm", [
        {"args": ["-b", "--diagnostics"]},
        {"args": ["-b", "--diagnostics"]},
    ], solution_files())

    # 14. Solution -b --extendedDiagnostics with aggregate summary
    add("build", "solution-extended-diagnostics", [
        {"args": ["-b", "--extendedDiagnostics"]},
    ], solution_files())

    # 15. Solution -b honoring project config diagnostics: true and CLI false override
    add("build", "config-true-and-cli-false", [
        {"args": ["-b"]},
        {"args": ["-b", "--diagnostics", "false", "--force"]},
    ], {
        "tsconfig.json": json.dumps({"files": [], "references": [{"path": "./lib"}]}, indent=2) + "\n",
        "lib/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
                "diagnostics": True,
            },
            "include": ["src/**/*"],
        }, indent=2) + "\n",
        "lib/src/a.ts": "export const a: number = 1;\n",
    })

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/ordinary-diagnostics",
            "args": ["--watch", "--preserveWatchOutput", "--diagnostics"],
            "files": basic_files(),
            "expect_kind": "standard",
            "expect_after_sentinel": True,
            "phases": [
                {"name": "initial", "edits": None},
                {
                    "name": "edit_rebuild",
                    "edits": {"src/b.ts": "import { a } from './a';\nexport const b: number = a + 2;\n"},
                },
            ],
        },
        {
            "id": "watch/ordinary-extended-diagnostics",
            "args": ["--watch", "--preserveWatchOutput", "--extendedDiagnostics"],
            "files": basic_files(),
            "expect_kind": "extended",
            "expect_after_sentinel": True,
            "phases": [
                {"name": "initial", "edits": None},
                {
                    "name": "edit_rebuild",
                    "edits": {"src/b.ts": "import { a } from './a';\nexport const b: number = a + 2;\nexport const c: number = b + 1;\n"},
                },
            ],
        },
        {
            "id": "watch/build-diagnostics",
            "args": ["-b", "--watch", "--preserveWatchOutput", "--diagnostics"],
            "files": solution_files(),
            "expect_kind": "standard",
            "expect_after_sentinel": False,
            "phases": [
                {"name": "initial", "edits": None},
                {
                    "name": "edit_lib_rebuild",
                    "edits": {"lib/src/a.ts": "export const a: number = 42;\n"},
                },
            ],
        },
    ]


def drain_fd(fd: int, duration: float) -> str:
    end = time.monotonic() + duration
    chunks: list[bytes] = []
    while time.monotonic() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if not r:
            continue
        data = os.read(fd, 65536)
        if not data:
            break
        chunks.append(data)
    return b"".join(chunks).decode("utf-8", errors="replace")


def wait_for_watch_cycle(proc: subprocess.Popen, timeout: float = 25.0) -> str:
    assert proc.stdout is not None
    fd = proc.stdout.fileno()
    buf = ""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buf += chunk.decode("utf-8", errors="replace")
            if "Watching for file changes." in buf:
                buf += drain_fd(fd, 0.35)
                return buf
    return buf


def check_order_ok(norm_out: str, blocks: list[dict], order_mode: str | None) -> bool:
    if not order_mode:
        return True
    if not blocks:
        return False
    first_stat = blocks[0]["start_line"]
    lines = norm_out.splitlines()
    if order_mode == "tsfile_and_explain_before_stats":
        tsfile_lines = [i for i, ln in enumerate(lines) if ln.startswith("TSFILE: ")]
        explain_lines = [i for i, ln in enumerate(lines) if ln.strip() == "src/b.ts"]
        return bool(tsfile_lines) and bool(explain_lines) and max(tsfile_lines) < min(explain_lines) < first_stat
    if order_mode == "list_files_before_stats":
        list_lines = [i for i, ln in enumerate(lines) if ln.startswith("<ROOT>/src/")]
        return bool(list_lines) and max(list_lines) < first_stat
    if order_mode == "error_before_stats":
        err_lines = [i for i, ln in enumerate(lines) if ": error TS" in ln or ln.startswith("error TS")]
        return bool(err_lines) and max(err_lines) < first_stat
    return True


def validate_home_block(block: dict, ref_classic_block: dict | None) -> list[str]:
    errs: list[str] = []
    if not block["aligned"]:
        errs.append(f"block not right-aligned: {block['labels']}")
    vals = block["values"]
    kind = block["kind"]
    if kind == "standard":
        for lbl in STANDARD_REQUIRED_LABELS:
            if lbl not in vals:
                errs.append(f"missing standard label {lbl}")
        if not vals.get("Memory used", "").endswith("K"):
            errs.append(f"invalid Memory used: {vals.get('Memory used')}")
        for tlbl in ("I/O read", "I/O write", "Parse time", "Bind time", "Check time", "Emit time", "Total time"):
            if tlbl not in vals or not vals[tlbl].endswith("s"):
                errs.append(f"invalid time label {tlbl}: {vals.get(tlbl)}")
    elif kind == "extended":
        for lbl in EXTENDED_CLASSIC_REQUIRED_LABELS:
            if lbl not in vals:
                errs.append(f"missing extended label {lbl}")
        if ref_classic_block and ref_classic_block["kind"] == "extended":
            for exact_lbl in ("Lines of Definitions", "Lines of TypeScript", "Lines of JavaScript", "Lines of JSON", "Lines of Other"):
                if exact_lbl in ref_classic_block["values"] and vals.get(exact_lbl) != ref_classic_block["values"][exact_lbl]:
                    errs.append(f"{exact_lbl} mismatch: home={vals.get(exact_lbl)} classic={ref_classic_block['values'][exact_lbl]}")
    elif kind == "aggregate":
        for lbl in ("Projects in scope", "Projects built", "Aggregate Files", "Build time"):
            if lbl not in vals:
                errs.append(f"missing aggregate label {lbl}")
        if ref_classic_block and ref_classic_block["kind"] == "aggregate":
            for exact_lbl in (
                "Projects in scope",
                "Projects built",
                "Aggregate Lines of Definitions",
                "Aggregate Lines of TypeScript",
            ):
                if exact_lbl in ref_classic_block["values"] and vals.get(exact_lbl) != ref_classic_block["values"][exact_lbl]:
                    errs.append(f"{exact_lbl} mismatch: home={vals.get(exact_lbl)} classic={ref_classic_block['values'][exact_lbl]}")
    return errs


def summarize_blocks(blocks: list[dict]) -> list[dict]:
    return [
        {
            "kind": b["kind"],
            "labels": b["labels"],
            "aligned": b["aligned"],
            "exact_counts": {
                k: b["values"][k]
                for k in (
                    "Lines of Definitions",
                    "Lines of TypeScript",
                    "Lines of JavaScript",
                    "Lines of JSON",
                    "Lines of Other",
                    "Projects in scope",
                    "Projects built",
                    "Aggregate Lines of Definitions",
                    "Aggregate Lines of TypeScript",
                )
                if k in b["values"]
            },
        }
        for b in blocks
    ]


def compare_step(home: dict, classic: dict, native: dict, is_json: bool, check_order: str | None) -> list[str]:
    reasons: list[str] = []
    if home["exit"] not in (classic["exit"], native["exit"]):
        reasons.append(f"exit home={home['exit']} classic={classic['exit']} native={native['exit']}")
    if home["diagnostics"] != classic["diagnostics"] and home["diagnostics"] != native["diagnostics"]:
        reasons.append(f"diagnostics mismatch: home={home['diagnostics']} classic={classic['diagnostics']} native={native['diagnostics']}")
    if home["emitted"] != classic["emitted"] and home["emitted"] != native["emitted"]:
        reasons.append(f"emitted mismatch: home={home['emitted']} classic={classic['emitted']} native={native['emitted']}")
    if is_json:
        h_co = (home["parsed_json"] or {}).get("compilerOptions", {})
        c_co = (classic["parsed_json"] or {}).get("compilerOptions", {})
        n_co = (native["parsed_json"] or {}).get("compilerOptions", {})
        for key in ("diagnostics", "extendedDiagnostics"):
            if h_co.get(key) != c_co.get(key) or h_co.get(key) != n_co.get(key):
                reasons.append(f"showConfig {key} mismatch: home={h_co.get(key)} classic={c_co.get(key)} native={n_co.get(key)}")
        if home["blocks"]:
            reasons.append("showConfig unexpectedly printed diagnostics stats block")
        return reasons

    h_kinds = [b["kind"] for b in home["blocks"]]
    c_kinds = [b["kind"] for b in classic["blocks"]]
    n_kinds = [b["kind"] for b in native["blocks"]]
    if h_kinds != c_kinds and h_kinds != n_kinds:
        reasons.append(f"block kinds mismatch: home={h_kinds} classic={c_kinds} native={n_kinds}")
    else:
        for idx, blk in enumerate(home["blocks"]):
            ref_c = classic["blocks"][idx] if idx < len(classic["blocks"]) and classic["blocks"][idx]["kind"] == blk["kind"] else None
            reasons.extend(validate_home_block(blk, ref_c))
    if check_order and not home["order_ok"]:
        reasons.append(f"ordering check failed: {check_order}")
    return reasons


def load_controls() -> dict:
    if CONTROL.exists():
        return json.loads(CONTROL.read_text(encoding="utf-8"))
    return {"matrix": {}, "watch": {}}


def run_matrix(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in matrix_cases():
        case_id = case["id"]
        is_json = case["is_json"]
        check_order = case["check_order"]
        by_step: dict[int, dict[str, dict]] = {}

        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g28-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                for step_idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        apply_edits(work_dir, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=work_dir,
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    norm_out = normalize_output(proc.stdout + proc.stderr, work_dir)
                    blocks = parse_diagnostics_blocks(norm_out)
                    parsed_json = None
                    if is_json:
                        try:
                            parsed_json = json.loads(proc.stdout)
                        except json.JSONDecodeError:
                            parsed_json = None
                    row = {
                        "case": case_id,
                        "step": step_idx,
                        "engine": eng_name,
                        "args": step["args"],
                        "exit": proc.returncode,
                        "blocks": blocks,
                        "block_summary": summarize_blocks(blocks),
                        "diagnostics": extract_diagnostics(norm_out),
                        "emitted": collect_emitted_names(work_dir),
                        "parsed_json": parsed_json,
                        "order_ok": check_order_ok(norm_out, blocks, check_order),
                    }
                    observations.append({
                        k: v for k, v in row.items() if k != "blocks"
                    })
                    by_step.setdefault(step_idx, {})[eng_name] = row

        for step_idx, step_rows in sorted(by_step.items()):
            c_row = step_rows["classic"]
            n_row = step_rows["native"]
            key = f"{case_id}#{step_idx}"
            if args.controls_only:
                controls.setdefault("matrix", {})[key] = {
                    "classic_exit": c_row["exit"],
                    "native_exit": n_row["exit"],
                    "classic_block_kinds": [b["kind"] for b in c_row["blocks"]],
                    "native_block_kinds": [b["kind"] for b in n_row["blocks"]],
                    "classic_order_ok": c_row["order_ok"],
                    "native_order_ok": n_row["order_ok"],
                    "sdk_agrees_on_block_kinds": [b["kind"] for b in c_row["blocks"]] == [b["kind"] for b in n_row["blocks"]],
                }
            else:
                h_row = step_rows["home"]
                reasons = compare_step(h_row, c_row, n_row, is_json, check_order)
                if reasons:
                    failures.append({
                        "case": case_id,
                        "step": step_idx,
                        "reasons": reasons,
                        "home": {k: h_row[k] for k in ("exit", "block_summary", "diagnostics", "emitted", "order_ok")},
                        "classic": {k: c_row[k] for k in ("exit", "block_summary", "diagnostics", "emitted", "order_ok")},
                        "native": {k: n_row[k] for k in ("exit", "block_summary", "diagnostics", "emitted", "order_ok")},
                    })

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    report = {
        "mode": "matrix",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"diagnostics-flag matrix: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
    return report


def run_watch(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", args.classic), ("native", args.native)]
    if not args.controls_only:
        engines.append(("home", args.home))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in watch_cases():
        case_id = case["id"]
        by_phase: dict[str, dict[str, dict]] = {}
        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g28-w-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                proc = subprocess.Popen(
                    [exe, *case["args"]],
                    cwd=work_dir,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                )
                try:
                    for phase in case["phases"]:
                        if phase["edits"]:
                            time.sleep(0.35)
                            apply_edits(work_dir, phase["edits"])
                        raw_out = wait_for_watch_cycle(proc, timeout=25.0)
                        norm_out = normalize_output(raw_out, work_dir)
                        has_errors = "Found 0 errors." not in norm_out
                        blocks = parse_diagnostics_blocks(norm_out)
                        lines = norm_out.splitlines()
                        sentinel_lines = [i for i, ln in enumerate(lines) if "Watching for file changes." in ln]
                        after_sentinel = bool(sentinel_lines and blocks and blocks[0]["start_line"] > sentinel_lines[0])
                        before_sentinel = bool(sentinel_lines and blocks and blocks[-1]["end_line"] < sentinel_lines[-1])
                        row = {
                            "case": case_id,
                            "phase": phase["name"],
                            "engine": eng_name,
                            "args": case["args"],
                            "has_errors": has_errors,
                            "blocks": blocks,
                            "block_summary": summarize_blocks(blocks),
                            "after_sentinel": after_sentinel,
                            "before_sentinel": before_sentinel,
                            "diagnostics": extract_diagnostics(norm_out),
                        }
                        observations.append({k: v for k, v in row.items() if k != "blocks"})
                        by_phase.setdefault(phase["name"], {})[eng_name] = row
                finally:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=5)

        for phase in case["phases"]:
            pname = phase["name"]
            prows = by_phase[pname]
            c_row = prows["classic"]
            n_row = prows["native"]
            key = f"{case_id}#{pname}"
            if args.controls_only:
                controls.setdefault("watch", {})[key] = {
                    "classic_has_errors": c_row["has_errors"],
                    "native_has_errors": n_row["has_errors"],
                    "classic_block_kinds": [b["kind"] for b in c_row["blocks"]],
                    "native_block_kinds": [b["kind"] for b in n_row["blocks"]],
                    "classic_after_sentinel": c_row["after_sentinel"],
                    "classic_before_sentinel": c_row["before_sentinel"],
                }
            else:
                h_row = prows["home"]
                reasons: list[str] = []
                if h_row["has_errors"] != c_row["has_errors"] and h_row["has_errors"] != n_row["has_errors"]:
                    reasons.append(f"has_errors mismatch: home={h_row['has_errors']} classic={c_row['has_errors']} native={n_row['has_errors']}")
                if not h_row["blocks"]:
                    reasons.append("home printed no diagnostics block in watch phase")
                else:
                    if case["expect_after_sentinel"] and not h_row["after_sentinel"]:
                        reasons.append("home diagnostics block not after watch sentinel")
                    if not case["expect_after_sentinel"] and not h_row["before_sentinel"]:
                        reasons.append("home -b --watch diagnostics block not before watch sentinel")
                    for idx, blk in enumerate(h_row["blocks"]):
                        if blk["kind"] != case["expect_kind"] and blk["kind"] != "aggregate":
                            reasons.append(f"unexpected watch block kind {blk['kind']} (expected {case['expect_kind']})")
                        ref_c = c_row["blocks"][idx] if idx < len(c_row["blocks"]) and c_row["blocks"][idx]["kind"] == blk["kind"] else None
                        reasons.extend(validate_home_block(blk, ref_c))
                if reasons:
                    failures.append({
                        "case": case_id,
                        "phase": pname,
                        "reasons": reasons,
                        "home": {k: h_row[k] for k in ("has_errors", "block_summary", "after_sentinel", "before_sentinel", "diagnostics")},
                        "classic": {k: c_row[k] for k in ("has_errors", "block_summary", "after_sentinel", "before_sentinel", "diagnostics")},
                        "native": {k: n_row[k] for k in ("has_errors", "block_summary", "after_sentinel", "before_sentinel", "diagnostics")},
                    })

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    report = {
        "mode": "watch",
        "compilers": compilers,
        "observations": observations,
        "failures": failures,
        "passed": len(failures) == 0,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"diagnostics-flag watch: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
    return report


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["matrix", "watch"], required=True)
    ap.add_argument("--output", required=True)
    ap.add_argument("--home", default=str(Path("zig-out/bin/home-tsc").resolve()))
    ap.add_argument("--classic", default="/opt/homebrew/lib/node_modules/typescript/bin/tsc")
    ap.add_argument("--native", default="/Users/glennmichaeltorregosa/.bun/install/cache/@typescript/typescript-darwin-arm64@7.0.2@@@1/lib/tsc")
    ap.add_argument("--controls-only", action="store_true")
    args = ap.parse_args()
    report = run_matrix(args) if args.mode == "matrix" else run_watch(args)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
