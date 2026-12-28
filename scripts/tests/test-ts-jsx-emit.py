#!/usr/bin/env python3
"""Goal 31 differential matrix and watch runner for JSX emit & pragma parity."""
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

CONTROL = Path(__file__).with_name("test-ts-jsx-emit-controls.json")
WATCH_TS_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\s*-\s*", re.MULTILINE)
BUILD_TS_RE = re.compile(r"^\[\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\]\s*", re.MULTILINE)
IMPORT_RE = re.compile(r'^import\s+\{([^}]+)\}\s+from\s+"([^"]+)";', re.MULTILINE)
REQUIRE_RE = re.compile(r'require\("([^"]+)"\)')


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


def extract_diagnostics(norm_text: str) -> list[str]:
    return [ln for ln in norm_text.splitlines() if ": error TS" in ln or ln.startswith("error TS")]


def extract_tsfiles(norm_text: str) -> list[str]:
    return sorted(ln for ln in norm_text.splitlines() if ln.startswith("TSFILE: "))


def make_stub_pkg(pkg: str) -> dict[str, str]:
    """Dual ESM/CJS local stub JSX runtime package with TypeScript declarations."""
    base = f"node_modules/{pkg}"
    pkg_json = json.dumps({
        "name": pkg,
        "version": "1.0.0",
        "main": "./index.cjs",
        "types": "./index.d.ts",
        "exports": {
            ".": {"types": "./index.d.ts", "import": "./index.mjs", "require": "./index.cjs"},
            "./jsx-runtime": {"types": "./jsx-runtime.d.ts", "import": "./jsx-runtime.mjs", "require": "./jsx-runtime.cjs"},
            "./jsx-dev-runtime": {"types": "./jsx-dev-runtime.d.ts", "import": "./jsx-dev-runtime.mjs", "require": "./jsx-dev-runtime.cjs"},
        },
    }, indent=2) + "\n"
    index_mjs = (
        f"export const Fragment = '__FRAG:{pkg}__';\n"
        f"export function createElement(type, props, ...children) {{\n"
        f"  return {{ op: 'createElement', pkg: {pkg!r}, type, props, children }};\n"
        f"}}\n"
    )
    index_cjs = (
        f"exports.Fragment = '__FRAG:{pkg}__';\n"
        f"exports.createElement = function createElement(type, props, ...children) {{\n"
        f"  return {{ op: 'createElement', pkg: {pkg!r}, type, props, children }};\n"
        f"}};\n"
    )
    rt_mjs = (
        f"export const Fragment = '__FRAG:{pkg}__';\n"
        f"export function jsx(type, props, key) {{\n"
        f"  return {{ op: 'jsx', pkg: {pkg!r}, type, props, key: key === undefined ? null : key }};\n"
        f"}}\n"
        f"export function jsxs(type, props, key) {{\n"
        f"  return {{ op: 'jsxs', pkg: {pkg!r}, type, props, key: key === undefined ? null : key }};\n"
        f"}}\n"
    )
    rt_cjs = (
        f"exports.Fragment = '__FRAG:{pkg}__';\n"
        f"exports.jsx = function jsx(type, props, key) {{\n"
        f"  return {{ op: 'jsx', pkg: {pkg!r}, type, props, key: key === undefined ? null : key }};\n"
        f"}};\n"
        f"exports.jsxs = function jsxs(type, props, key) {{\n"
        f"  return {{ op: 'jsxs', pkg: {pkg!r}, type, props, key: key === undefined ? null : key }};\n"
        f"}};\n"
    )
    dev_mjs = (
        f"export const Fragment = '__FRAG:{pkg}__';\n"
        f"export function jsxDEV(type, props, key, isStatic, source) {{\n"
        f"  return {{\n"
        f"    op: 'jsxDEV', pkg: {pkg!r}, type, props,\n"
        f"    key: key === undefined ? null : key,\n"
        f"    isStatic: Boolean(isStatic),\n"
        f"    hasFile: Boolean(source && typeof source.fileName === 'string' && source.fileName.endsWith('.tsx')),\n"
        f"    line: source ? source.lineNumber : null,\n"
        f"    hasCol: Boolean(source && typeof source.columnNumber === 'number' && source.columnNumber > 0),\n"
        f"  }};\n"
        f"}}\n"
    )
    dev_cjs = (
        f"exports.Fragment = '__FRAG:{pkg}__';\n"
        f"exports.jsxDEV = function jsxDEV(type, props, key, isStatic, source) {{\n"
        f"  return {{\n"
        f"    op: 'jsxDEV', pkg: {pkg!r}, type, props,\n"
        f"    key: key === undefined ? null : key,\n"
        f"    isStatic: Boolean(isStatic),\n"
        f"    hasFile: Boolean(source && typeof source.fileName === 'string' && source.fileName.endsWith('.tsx')),\n"
        f"    line: source ? source.lineNumber : null,\n"
        f"    hasCol: Boolean(source && typeof source.columnNumber === 'number' && source.columnNumber > 0),\n"
        f"  }};\n"
        f"}};\n"
    )
    index_dts = (
        "export declare const Fragment: string;\n"
        "export declare function createElement(type: any, props: any, ...children: any[]): any;\n"
        "export declare namespace JSX { interface IntrinsicElements { [elemName: string]: any; } }\n"
    )
    rt_dts = (
        "export declare const Fragment: string;\n"
        "export declare function jsx(type: any, props: any, key?: any): any;\n"
        "export declare function jsxs(type: any, props: any, key?: any): any;\n"
        "export declare namespace JSX { interface IntrinsicElements { [elemName: string]: any; } }\n"
    )
    dev_dts = (
        "export declare const Fragment: string;\n"
        "export declare function jsxDEV(type: any, props: any, key?: any, isStatic?: boolean, source?: any, self?: any): any;\n"
        "export declare namespace JSX { interface IntrinsicElements { [elemName: string]: any; } }\n"
    )
    return {
        f"{base}/package.json": pkg_json,
        f"{base}/index.mjs": index_mjs,
        f"{base}/index.cjs": index_cjs,
        f"{base}/index.d.ts": index_dts,
        f"{base}/jsx-runtime.mjs": rt_mjs,
        f"{base}/jsx-runtime.cjs": rt_cjs,
        f"{base}/jsx-runtime.d.ts": rt_dts,
        f"{base}/jsx-dev-runtime.mjs": dev_mjs,
        f"{base}/jsx-dev-runtime.cjs": dev_cjs,
        f"{base}/jsx-dev-runtime.d.ts": dev_dts,
    }


STUB_PKGS = {
    **make_stub_pkg("react"),
    **make_stub_pkg("preact"),
    **make_stub_pkg("@emotion/react"),
    "src/jsx-global.d.ts": "declare namespace JSX { interface IntrinsicElements { [elemName: string]: any; } }\n",
}


def summarize_js_file(text: str) -> dict:
    esm_imports: dict[str, list[str]] = {}
    for m in IMPORT_RE.finditer(text):
        bindings = sorted(b.strip() for b in m.group(1).split(",") if b.strip())
        esm_imports[m.group(2)] = bindings
    cjs_requires = sorted(set(REQUIRE_RE.findall(text)))
    first_non_empty = next((ln.strip() for ln in text.splitlines() if ln.strip()), "")
    has_esm_import = bool(re.search(r"^import\s+", text, re.MULTILINE))
    has_use_strict_first = first_non_empty == '"use strict";'
    has_esmodule_marker = 'Object.defineProperty(exports, "__esModule", { value: true });' in text
    has_jsx_filename = "const _jsxFileName = " in text
    has_raw_jsx = "<div" in text or "<span" in text or "<>" in text
    return {
        "esm_imports": esm_imports,
        "cjs_requires": cjs_requires,
        "has_esm_import": has_esm_import,
        "has_use_strict_first": has_use_strict_first,
        "has_esmodule_marker": has_esmodule_marker,
        "has_jsx_filename": has_jsx_filename,
        "has_raw_jsx": has_raw_jsx,
        "has_source_map_url": "//# sourceMappingURL=" in text,
    }


def collect_outputs(work_dir: Path) -> dict:
    emitted: list[str] = []
    js_info: dict[str, dict] = {}
    dts_files: dict[str, str] = {}
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if not (rel.startswith("dist/") or "/dist/" in rel):
            continue
        emitted.append(rel)
        text = p.read_bytes().decode("utf-8", errors="replace")
        if rel.endswith((".js", ".jsx", ".mjs", ".cjs")):
            js_info[rel] = summarize_js_file(text)
        elif rel.endswith((".d.ts", ".d.mts", ".d.cts")):
            dts_files[rel] = text
    return {
        "emitted": emitted,
        "js_info": js_info,
        "dts_files": dts_files,
    }


def run_node_check(work_dir: Path, script: str | None) -> dict | None:
    if not script:
        return None
    proc = _run_process_group(
        ["node", "--input-type=module", "-e", script],
        cwd=work_dir,
        capture_output=True,
        text=True,
        timeout=20,
    )
    return {
        "exit": proc.returncode,
        "stdout": proc.stdout.strip(),
        "stderr": proc.stderr.strip(),
    }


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
        "jsx": "react-jsx",
        "strict": True,
        "rootDir": "src",
        "outDir": "dist",
    }
    if extra:
        for k, v in extra.items():
            if v is None:
                co.pop(k, None)
            else:
                co[k] = v
    obj: dict = {"compilerOptions": co}
    if include is not None:
        obj["include"] = include
    return json.dumps(obj, indent=2) + "\n"


def solution_files() -> dict[str, str]:
    return {
        **make_stub_pkg("preact"),
        "package.json": json.dumps({"name": "sol", "type": "module"}) + "\n",
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./ui"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "ui/tsconfig.json": cfg({
            "composite": True,
            "declaration": True,
            "sourceMap": True,
            "jsx": "react-jsx",
            "jsxImportSource": "preact",
        }, ["src/**/*"]),
        "ui/src/jsx-global.d.ts": "declare namespace JSX { interface IntrinsicElements { [elemName: string]: any; } }\n",
        "ui/src/Button.tsx": "export const Button = (label: string) => <button data-role='btn'>{label}</button>;\n",
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "jsx": "react-jsx",
                "jsxImportSource": "preact",
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
            "references": [{"path": "../ui"}],
        }, indent=2) + "\n",
        "app/src/main.ts": "import { Button } from '../../ui/dist/Button.js';\nexport const render = () => Button('Go');\n",
    }


def matrix_cases() -> list[dict]:
    cases: list[dict] = []

    def add(group: str, name: str, steps: list[dict], files: dict[str, str]) -> None:
        cases.append({
            "id": f"{group}/{name}",
            "group": group,
            "name": name,
            "steps": steps,
            "files": files,
        })

    # 1. ESM minimal helpers, empty props `{}`, hyphenated attrs, boolean shorthand, empty comment child
    add("automatic", "esm-minimal-helpers-and-props", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/app.js');"
            "console.log(JSON.stringify({ empty: m.Empty(), attrs: m.Attrs() }));"
        ),
    }], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"jsx": "react-jsx"}, ["src/**/*"]),
        "src/app.tsx": (
            "export const Empty = () => <div />;\n"
            "export const Attrs = () => <div data-x='1' aria-label='hi' disabled>{/* comment */}</div>;\n"
        ),
    })

    # 2. ESM fragments (0, 1, 2 children) -> _jsx vs _jsxs
    add("automatic", "esm-fragments-and-jsxs", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/frag.js');"
            "console.log(JSON.stringify({ f0: m.F0(), f1: m.F1(), f2: m.F2() }));"
        ),
    }], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"jsx": "react-jsx"}, ["src/**/*"]),
        "src/frag.tsx": (
            "export const F0 = () => <></>;\n"
            "export const F1 = () => <><span>a</span></>;\n"
            "export const F2 = () => <><span>a</span><span>b</span></>;\n"
        ),
    })

    # 3. ESM key lifting before spread vs createElement fallback after spread (with jsxImportSource: preact)
    add("automatic", "esm-key-lifting-and-spread-fallback", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/keys.js');"
            "console.log(JSON.stringify({ k1: m.K1(), k2: m.K2({ a: 1 }), k3: m.K3({ b: 2 }) }));"
        ),
    }], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"jsx": "react-jsx", "jsxImportSource": "preact"}, ["src/**/*"]),
        "src/keys.tsx": (
            "export const K1 = () => <div key='k1' id='x' />;\n"
            "export const K2 = (p: any) => <div key='k2' {...p}>hi</div>;\n"
            "export const K3 = (p: any) => <div {...p} key='k3'><span>1</span><span>2</span></div>;\n"
        ),
    })

    # 4. CJS automatic runtime with scoped jsxImportSource (@emotion/react) + fragment + createElement fallback
    add("automatic", "cjs-scoped-and-spread-fallback", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const m = req('./dist/cjs.js');"
            "console.log(JSON.stringify({ f: m.Frag(), s: m.Spread({ id: 9 }) }));"
        ),
    }], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({
            "module": "NodeNext",
            "moduleResolution": "NodeNext",
            "jsx": "react-jsx",
            "jsxImportSource": "@emotion/react",
        }, ["src/**/*"]),
        "src/cjs.tsx": (
            "export const Frag = () => <><div>a</div><div>b</div></>;\n"
            "export const Spread = (p: any) => <div {...p} key='k'><span>ok</span></div>;\n"
        ),
    })

    # 5. NodeNext dual CJS (root type:commonjs) + ESM (nested type:module) JSX files
    add("automatic", "nodenext-dual-cjs-and-esm", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const c = req('./dist/cjs.js');"
            "const e = await import('./dist/esm/mod.js');"
            "console.log(JSON.stringify({ c: c.C(), e: e.E() }));"
        ),
    }], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "dist/esm/package.json": json.dumps({"type": "module"}) + "\n",
        "src/esm/package.json": json.dumps({"type": "module"}) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext", "jsx": "react-jsx"}, ["src/**/*"]),
        "src/cjs.tsx": "export const C = () => <div data-kind='cjs'>hello</div>;\n",
        "src/esm/mod.tsx": "export const E = () => <div data-kind='esm'>world</div>;\n",
    })

    # 6. react-jsxdev in both ESM and CJS (with _jsxFileName, lineNumber, columnNumber, key, isStatic, spread fallback)
    add("automatic", "react-jsxdev-esm-and-cjs", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const c = req('./dist/cjs.js');"
            "const e = await import('./dist/esm/dev.js');"
            "console.log(JSON.stringify({ c: c.C(), e1: e.E1(), e2: e.E2(), e3: e.E3({ x: 1 }) }));"
        ),
    }], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "dist/esm/package.json": json.dumps({"type": "module"}) + "\n",
        "src/esm/package.json": json.dumps({"type": "module"}) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext", "jsx": "react-jsxdev"}, ["src/**/*"]),
        "src/cjs.tsx": "export const C = () => <div id='c'>hi</div>;\n",
        "src/esm/dev.tsx": (
            "export const E1 = () => <div key='k1'>one</div>;\n"
            "export const E2 = () => <><span>a</span><span>b</span></>;\n"
            "export const E3 = (p: any) => <div {...p} key='k2'>spread</div>;\n"
        ),
    })

    # 7. Multiline @jsx + @jsxFrag pragmas with imported factories (not elided!)
    add("pragmas", "jsx-and-jsxfrag-multiline", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/app.js');"
            "console.log(JSON.stringify(m.App()));"
        ),
    }], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"jsx": "react"}, ["src/**/*"]),
        "src/h.ts": (
            "export const Frag = '__CUSTOM_FRAG__';\n"
            "export function h(tag: any, props: any, ...children: any[]) { return { h: true, tag, props, children }; }\n"
        ),
        "src/app.tsx": (
            "/**\n"
            " * @jsx h\n"
            " * @jsxFrag Frag\n"
            " */\n"
            "import { h, Frag } from './h.js';\n"
            "export const App = () => <><div data-v='1'>ok</div></>;\n"
        ),
    })

    # 8. @jsxRuntime automatic + @jsxImportSource pragmas overriding jsx: react
    add("pragmas", "runtime-automatic-and-import-source", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/auto.js');"
            "console.log(JSON.stringify(m.Auto()));"
        ),
    }], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"jsx": "react"}, ["src/**/*"]),
        "src/auto.tsx": (
            "/** @jsxRuntime automatic */\n"
            "/** @jsxImportSource preact */\n"
            "export const Auto = () => <div id='p'>preact</div>;\n"
        ),
    })

    # 9. @jsxRuntime classic + @jsx/@jsxFrag overriding jsx: react-jsx (no jsx-runtime import!)
    add("pragmas", "runtime-classic-override", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/classic.js');"
            "console.log(JSON.stringify(m.Classic()));"
        ),
    }], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"jsx": "react-jsx"}, ["src/**/*"]),
        "src/h.ts": (
            "export const Frag = '__CLASSIC_FRAG__';\n"
            "export function h(tag: any, props: any, ...children: any[]) { return { classic: true, tag, props, children }; }\n"
        ),
        "src/classic.tsx": (
            "/**\n"
            " * @jsxRuntime classic\n"
            " * @jsx h\n"
            " * @jsxFrag Frag\n"
            " */\n"
            "import { h, Frag } from './h.js';\n"
            "export const Classic = () => <><span /></>;\n"
        ),
    })

    # 10. jsx: preserve (.jsx), jsx: react-native (.js with raw JSX), and .tsx with no JSX (no runtime import)
    add("modes", "preserve-and-no-jsx-tsx", [
        {"args": ["--jsx", "preserve", "--listEmittedFiles"]},
        {"args": ["--jsx", "react-native", "--listEmittedFiles"]},
    ], {
        **STUB_PKGS,
        "tsconfig.json": cfg({"jsx": "react-jsx"}, ["src/**/*"]),
        "src/view.tsx": "/** @jsxRuntime automatic */\nexport const View = () => <div />;\n",
        "src/plain.tsx": "export const answer: number = 42;\n",
    })

    # 11. Incremental cold -> add @jsxImportSource preact pragma -> warm
    add("incremental", "pragma-edit-incremental", [
        {
            "args": [],
            "node_check": "const m = await import('./dist/app.js'); console.log(JSON.stringify(m.App()));",
        },
        {
            "args": [],
            "edits": {"src/app.tsx": "/** @jsxImportSource preact */\nexport const App = () => <div id='v2'>hi</div>;\n"},
            "node_check": "const m = await import('./dist/app.js'); console.log(JSON.stringify(m.App()));",
        },
        {
            "args": [],
            "node_check": "const m = await import('./dist/app.js'); console.log(JSON.stringify(m.App()));",
        },
    ], {
        **STUB_PKGS,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"jsx": "react-jsx", "incremental": True}, ["src/**/*"]),
        "src/app.tsx": "export const App = () => <div id='v1'>hi</div>;\n",
    })

    # 12. Solution -b cold + warm with composite JSX library + consumer
    add("build", "solution-composite-jsx", [
        {
            "args": ["-b", "--listEmittedFiles"],
            "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify(m.render()));",
        },
        {
            "args": ["-b", "--listEmittedFiles"],
            "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify(m.render()));",
        },
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/ordinary-jsx-pragma-flip",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                **STUB_PKGS,
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "tsconfig.json": cfg({"jsx": "react-jsx"}, ["src/**/*"]),
                "src/app.tsx": "export const App = (p: any) => <div id='1'>ok</div>;\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/app.js'); console.log(JSON.stringify(m.App({ a: 1 })));",
                },
                {
                    "name": "pragma_and_spread",
                    "edits": {
                        "src/app.tsx": "/** @jsxImportSource preact */\nexport const App = (p: any) => <div {...p} key='k'>ok</div>;\n",
                    },
                    "node_check": "const m = await import('./dist/app.js'); console.log(JSON.stringify(m.App({ a: 1 })));",
                },
            ],
        },
        {
            "id": "watch/nodenext-cjs-to-esm-jsx",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                **STUB_PKGS,
                "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
                "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext", "jsx": "react-jsx"}, ["src/**/*"]),
                "src/app.tsx": "export const App = () => <div data-mode='1'>hi</div>;\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": (
                        "import { createRequire } from 'node:module';"
                        "const req = createRequire(import.meta.url);"
                        "console.log(JSON.stringify(req('./dist/app.js').App()));"
                    ),
                },
                {
                    "name": "flip_to_module",
                    "edits": {"package.json": json.dumps({"name": "p", "type": "module"}) + "\n"},
                    "node_check": "const m = await import('./dist/app.js'); console.log(JSON.stringify(m.App()));",
                },
            ],
        },
        {
            "id": "watch/solution-build-jsx",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify(m.render()));",
                },
                {
                    "name": "add_second_child",
                    "edits": {
                        "ui/src/Button.tsx": "export const Button = (label: string) => <button data-role='btn'><span>*</span><span>{label}</span></button>;\n",
                    },
                    "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify(m.render()));",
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


def compare_outputs(home: dict, classic: dict, native: dict) -> list[str]:
    reasons: list[str] = []
    if home["emitted"] != classic["emitted"] and home["emitted"] != native["emitted"]:
        reasons.append(f"emitted mismatch: home={home['emitted']} classic={classic['emitted']} native={native['emitted']}")
    if home["js_info"] != classic["js_info"] and home["js_info"] != native["js_info"]:
        reasons.append(f"js_info mismatch: home={home['js_info']} classic={classic['js_info']} native={native['js_info']}")
    if home["dts_files"] != classic["dts_files"] and home["dts_files"] != native["dts_files"]:
        reasons.append(f"dts_files mismatch: home={home['dts_files']} classic={classic['dts_files']} native={native['dts_files']}")
    if home.get("tsfiles") is not None:
        if home["tsfiles"] != classic["tsfiles"] and home["tsfiles"] != native["tsfiles"]:
            reasons.append(f"tsfiles mismatch: home={home['tsfiles']} classic={classic['tsfiles']} native={native['tsfiles']}")
    if home.get("node_check") is not None:
        if home["node_check"] != classic["node_check"] and home["node_check"] != native["node_check"]:
            reasons.append(f"node_check mismatch: home={home['node_check']} classic={classic['node_check']} native={native['node_check']}")
        if home["node_check"]["exit"] != 0:
            reasons.append(f"node_check exited non-zero: {home['node_check']}")
    return reasons


def load_controls() -> dict:
    if CONTROL.exists():
        return json.loads(CONTROL.read_text(encoding="utf-8"))
    return {"matrix": {}, "watch": {}}


def run_matrix(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", str(Path(args.classic).resolve())), ("native", str(Path(args.native).resolve()))]
    if not args.controls_only:
        engines.append(("home", str(Path(args.home).resolve())))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in matrix_cases():
        case_id = case["id"]
        by_step: dict[int, dict[str, dict]] = {}

        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g31-{eng_name}-") as td:
                work_dir = Path(td)
                write_fixture(work_dir, case["files"])
                for step_idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        time.sleep(0.05)
                        apply_edits(work_dir, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=work_dir,
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    norm_out = normalize_output(proc.stdout + proc.stderr, work_dir)
                    outputs = collect_outputs(work_dir)
                    node_res = run_node_check(work_dir, step.get("node_check"))
                    row = {
                        "case": case_id,
                        "step": step_idx,
                        "engine": eng_name,
                        "args": step["args"],
                        "exit": proc.returncode,
                        "diagnostics": extract_diagnostics(norm_out),
                        "tsfiles": extract_tsfiles(norm_out),
                        **outputs,
                        "node_check": node_res,
                    }
                    observations.append(row)
                    by_step.setdefault(step_idx, {})[eng_name] = row

        for step_idx, step_rows in sorted(by_step.items()):
            c_row = step_rows["classic"]
            n_row = step_rows["native"]
            key = f"{case_id}#{step_idx}"
            if args.controls_only:
                controls.setdefault("matrix", {})[key] = {
                    "classic_exit": c_row["exit"],
                    "native_exit": n_row["exit"],
                    "classic_emitted": c_row["emitted"],
                    "native_emitted": n_row["emitted"],
                    "classic_js_info": c_row["js_info"],
                    "native_js_info": n_row["js_info"],
                    "classic_node_check": c_row["node_check"],
                    "native_node_check": n_row["node_check"],
                    "sdk_agrees_exactly": (
                        c_row["exit"] == n_row["exit"]
                        and c_row["emitted"] == n_row["emitted"]
                        and c_row["js_info"] == n_row["js_info"]
                        and c_row["dts_files"] == n_row["dts_files"]
                        and c_row["tsfiles"] == n_row["tsfiles"]
                        and c_row["node_check"] == n_row["node_check"]
                    ),
                }
            else:
                h_row = step_rows["home"]
                reasons: list[str] = []
                if h_row["exit"] not in (c_row["exit"], n_row["exit"]):
                    reasons.append(f"exit home={h_row['exit']} classic={c_row['exit']} native={n_row['exit']}")
                if h_row["diagnostics"] != c_row["diagnostics"] and h_row["diagnostics"] != n_row["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h_row['diagnostics']} classic={c_row['diagnostics']} native={n_row['diagnostics']}")
                reasons.extend(compare_outputs(h_row, c_row, n_row))
                if reasons:
                    failures.append({
                        "case": case_id,
                        "step": step_idx,
                        "reasons": reasons,
                        "home": h_row,
                        "classic": c_row,
                        "native": n_row,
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
    print(f"jsx-emit matrix: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
    return report


def run_watch(args: argparse.Namespace) -> dict:
    out_dir = Path(args.output)
    out_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(__file__, out_dir / "runner.py")

    engines = [("classic", str(Path(args.classic).resolve())), ("native", str(Path(args.native).resolve()))]
    if not args.controls_only:
        engines.append(("home", str(Path(args.home).resolve())))
    compilers = {name: compiler_info(exe) for name, exe in engines}

    controls = load_controls()
    observations: list[dict] = []
    failures: list[dict] = []

    for case in watch_cases():
        case_id = case["id"]
        by_phase: dict[str, dict[str, dict]] = {}

        for eng_name, exe in engines:
            with tempfile.TemporaryDirectory(prefix=f"g31w-{eng_name}-") as td:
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
                        pname = phase["name"]
                        if phase.get("edits"):
                            time.sleep(0.35)
                            apply_edits(work_dir, phase["edits"])
                        cycle_out = wait_for_watch_cycle(proc, timeout=25.0)
                        norm_out = normalize_output(cycle_out, work_dir)
                        outputs = collect_outputs(work_dir)
                        node_res = run_node_check(work_dir, phase.get("node_check"))
                        row = {
                            "case": case_id,
                            "phase": pname,
                            "engine": eng_name,
                            "watched": "Watching for file changes." in norm_out,
                            "diagnostics": extract_diagnostics(norm_out),
                            **outputs,
                            "node_check": node_res,
                        }
                        observations.append(row)
                        by_phase.setdefault(pname, {})[eng_name] = row
                finally:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=5)

        for phase in case["phases"]:
            pname = phase["name"]
            c_row = by_phase[pname]["classic"]
            n_row = by_phase[pname]["native"]
            key = f"{case_id}#{pname}"
            if args.controls_only:
                controls.setdefault("watch", {})[key] = {
                    "classic_watched": c_row["watched"],
                    "native_watched": n_row["watched"],
                    "classic_emitted": c_row["emitted"],
                    "native_emitted": n_row["emitted"],
                    "classic_js_info": c_row["js_info"],
                    "native_js_info": n_row["js_info"],
                    "classic_node_check": c_row["node_check"],
                    "native_node_check": n_row["node_check"],
                    "sdk_agrees_exactly": (
                        c_row["watched"] == n_row["watched"]
                        and c_row["emitted"] == n_row["emitted"]
                        and c_row["js_info"] == n_row["js_info"]
                        and c_row["dts_files"] == n_row["dts_files"]
                        and c_row["node_check"] == n_row["node_check"]
                    ),
                }
            else:
                h_row = by_phase[pname]["home"]
                reasons: list[str] = []
                if not h_row["watched"]:
                    reasons.append("home did not reach 'Watching for file changes.'")
                if h_row["diagnostics"] != c_row["diagnostics"] and h_row["diagnostics"] != n_row["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h_row['diagnostics']} classic={c_row['diagnostics']} native={n_row['diagnostics']}")
                reasons.extend(compare_outputs(h_row, c_row, n_row))
                if reasons:
                    failures.append({
                        "case": case_id,
                        "phase": pname,
                        "reasons": reasons,
                        "home": h_row,
                        "classic": c_row,
                        "native": n_row,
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
    print(f"jsx-emit watch: {len(observations)} observations, {len(failures)} failures")
    if failures:
        print(json.dumps(failures, indent=2))
    return report


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["matrix", "watch"], required=True)
    ap.add_argument("--home", default="zig-out/bin/home-tsc")
    ap.add_argument("--classic", default="/opt/homebrew/lib/node_modules/typescript/bin/tsc")
    ap.add_argument(
        "--native",
        default="/Users/glennmichaeltorregosa/.bun/install/cache/@typescript/typescript-darwin-arm64@7.0.2@@@1/lib/tsc",
    )
    ap.add_argument("--output", required=True)
    ap.add_argument("--controls-only", action="store_true")
    args = ap.parse_args()
    report = run_matrix(args) if args.mode == "matrix" else run_watch(args)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
