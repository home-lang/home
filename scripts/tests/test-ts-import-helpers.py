#!/usr/bin/env python3
"""Goal 32 differential matrix and watch runner for importHelpers & noEmitHelpers emit parity."""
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

CONTROL = Path(__file__).with_name("test-ts-import-helpers-controls.json")
WATCH_TS_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\s*-\s*", re.MULTILINE)
BUILD_TS_RE = re.compile(r"^\[\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\]\s*", re.MULTILINE)
TSLIB_IMPORT_RE = re.compile(r'^import\s+\{([^}]+)\}\s+from\s+"tslib";', re.MULTILINE)
TSLIB_REQUIRE_RE = re.compile(r'const\s+tslib_1\s*=\s*require\("tslib"\);')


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


TSLIB_HELPERS_BODY = """
function __awaiter(thisArg, _arguments, P, generator) {
  function adopt(value) { return value instanceof P ? value : new P(function (resolve) { resolve(value); }); }
  return new (P || (P = Promise))(function (resolve, reject) {
    function fulfilled(value) { try { step(generator.next(value)); } catch (e) { reject(e); } }
    function rejected(value) { try { step(generator["throw"](value)); } catch (e) { reject(e); } }
    function step(result) { result.done ? resolve(result.value) : adopt(result.value).then(fulfilled, rejected); }
    step((generator = generator.apply(thisArg, _arguments || [])).next());
  });
}
function __decorate(decorators, target, key, desc) {
  var c = arguments.length, r = c < 3 ? target : desc === null ? desc = Object.getOwnPropertyDescriptor(target, key) : desc, d;
  for (var i = decorators.length - 1; i >= 0; i--) if (d = decorators[i]) r = (c < 3 ? d(r) : c > 3 ? d(target, key, r) : d(target, key)) || r;
  return c > 3 && r && Object.defineProperty(target, key, r), r;
}
function __esDecorate(ctor, descriptorIn, decorators, contextIn, initializers, extraInitializers) {
  var target = !ctor ? null : contextIn["static"] ? ctor : ctor.prototype;
  var value = descriptorIn ? descriptorIn.value : undefined;
  for (var i = decorators.length - 1; i >= 0; i--) {
    var context = { kind: contextIn.kind, name: contextIn.name, addInitializer: function (fn) { extraInitializers.push(fn); } };
    var result = decorators[i].call(target, value, context);
    if (result !== undefined) value = result;
  }
  if (descriptorIn) descriptorIn.value = value;
}
function __runInitializers(thisArg, initializers, value) {
  var useValue = arguments.length > 2;
  for (var i = 0; i < initializers.length; i++) {
    value = useValue ? initializers[i].call(thisArg, value) : initializers[i].call(thisArg);
  }
  return useValue ? value : void 0;
}
function __importDefault(mod) {
  return (mod && mod.__esModule) ? mod : { "default": mod };
}
function __importStar(mod) {
  if (mod && mod.__esModule) return mod;
  var result = {};
  if (mod != null) for (var k in mod) if (k !== "default" && Object.prototype.hasOwnProperty.call(mod, k)) result[k] = mod[k];
  result["default"] = mod;
  return result;
}
function __rewriteRelativeImportExtension(path, preserveJsx) {
  if (typeof path === "string" && /^\\.\\.?\\//.test(path)) {
    return path.replace(/\\.(tsx)$|((?:\\.d)?)((?:\\.([cm]?)ts)?)(\\.tsx?)$/i, function (m, tsx, d, _1, cm, ext) {
      return tsx ? (preserveJsx ? ".jsx" : ".js") : d ? m : "." + (cm || "").toLowerCase() + "js";
    }).replace(/\\.ts$/i, ".js");
  }
  return path;
}
function __assign() {
  return Object.assign.apply(Object, arguments);
}
function __rest(s, e) {
  var t = {};
  for (var p in s) if (Object.prototype.hasOwnProperty.call(s, p) && e.indexOf(p) < 0) t[p] = s[p];
  return t;
}
"""

TSLIB_PKG: dict[str, str] = {
    "node_modules/tslib/package.json": json.dumps({
        "name": "tslib",
        "version": "2.8.1",
        "main": "./tslib.cjs",
        "module": "./tslib.mjs",
        "types": "./tslib.d.ts",
        "exports": {
            ".": {
                "types": "./tslib.d.ts",
                "import": "./tslib.mjs",
                "require": "./tslib.cjs",
            }
        },
    }, indent=2) + "\n",
    "node_modules/tslib/tslib.d.ts": (
        "export declare function __extends(d: Function, b: Function): void;\n"
        "export declare function __assign(t: any, ...sources: any[]): any;\n"
        "export declare function __rest(t: any, propertyNames: (string | symbol)[]): any;\n"
        "export declare function __decorate(decorators: Function[], target: any, key?: string | symbol, desc?: any): any;\n"
        "export declare function __param(paramIndex: number, decorator: Function): Function;\n"
        "export declare function __esDecorate(ctor: any, descriptorIn: any, decorators: any, contextIn: any, initializers: any, extraInitializers: any): void;\n"
        "export declare function __runInitializers(thisArg: any, initializers: any, value?: any): any;\n"
        "export declare function __awaiter(thisArg: any, _arguments: any, P: any, generator: Function): any;\n"
        "export declare function __generator(thisArg: any, body: Function): any;\n"
        "export declare function __importDefault(mod: any): any;\n"
        "export declare function __importStar(mod: any): any;\n"
        "export declare function __rewriteRelativeImportExtension(path: string, preserveJsx?: boolean): string;\n"
    ),
    "node_modules/tslib/tslib.mjs": (
        TSLIB_HELPERS_BODY
        + "\nexport { __awaiter, __decorate, __esDecorate, __runInitializers, __importDefault, __importStar, __rewriteRelativeImportExtension, __assign, __rest };\n"
    ),
    "node_modules/tslib/tslib.cjs": (
        TSLIB_HELPERS_BODY
        + "\nmodule.exports = { __awaiter, __decorate, __esDecorate, __runInitializers, __importDefault, __importStar, __rewriteRelativeImportExtension, __assign, __rest };\n"
    ),
}


def summarize_js_file(text: str) -> dict:
    esm_tslib: list[str] = []
    for m in TSLIB_IMPORT_RE.finditer(text):
        esm_tslib.extend(b.strip() for b in m.group(1).split(",") if b.strip())
    esm_tslib = sorted(esm_tslib)
    has_cjs_tslib = bool(TSLIB_REQUIRE_RE.search(text))
    first_non_empty = next((ln.strip() for ln in text.splitlines() if ln.strip()), "")
    return {
        "esm_tslib_helpers": esm_tslib,
        "has_cjs_tslib": has_cjs_tslib,
        "has_esm_import": bool(re.search(r"^import\s+", text, re.MULTILINE)),
        "has_use_strict_first": first_non_empty == '"use strict";',
        "has_esmodule_marker": 'Object.defineProperty(exports, "__esModule", { value: true });' in text,
        "has_inline_import_default": "var __importDefault = " in text,
        "has_inline_import_star": "var __importStar = " in text,
        "has_inline_rewrite": "var __rewriteRelativeImportExtension = " in text,
        "uses_tslib_1_prefix": "tslib_1.__" in text,
        "has_source_map_url": "//# sourceMappingURL=" in text,
    }


def collect_outputs(work_dir: Path) -> dict:
    emitted: list[str] = []
    js_info: dict[str, dict] = {}
    dts_files: dict[str, str] = {}
    valid_maps: list[str] = []
    for p in sorted(work_dir.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(work_dir).as_posix()
        if not (rel.startswith("dist/") or "/dist/" in rel):
            continue
        emitted.append(rel)
        text = p.read_bytes().decode("utf-8", errors="replace")
        if rel.endswith((".js", ".mjs", ".cjs")):
            js_info[rel] = summarize_js_file(text)
        elif rel.endswith((".d.ts", ".d.mts", ".d.cts")):
            dts_files[rel] = text
        elif rel.endswith(".js.map"):
            obj = json.loads(text)
            if obj.get("version") == 3 and isinstance(obj.get("mappings"), str) and len(obj["mappings"]) > 0:
                valid_maps.append(rel)
    return {
        "emitted": emitted,
        "js_info": js_info,
        "dts_files": dts_files,
        "valid_maps": valid_maps,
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
        "importHelpers": True,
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
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "sol", "type": "module"}) + "\n",
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./lib"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "lib/tsconfig.json": cfg({
            "target": "ES2015",
            "composite": True,
            "declaration": True,
            "sourceMap": True,
            "experimentalDecorators": True,
            "importHelpers": True,
        }, ["src/**/*"]),
        "lib/src/index.ts": (
            "function tag(ctor: any) { ctor.tagged = true; return ctor; }\n"
            "@tag\n"
            "export class Calc {\n"
            "  static tagged: boolean;\n"
            "  async compute(x: number): Promise<number> { return (await Promise.resolve(x)) + 10; }\n"
            "}\n"
        ),
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "importHelpers": True,
                "strict": True,
                "composite": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
            "references": [{"path": "../lib"}],
        }, indent=2) + "\n",
        "app/src/main.ts": (
            "import { Calc } from '../../lib/dist/index.js';\n"
            "export async function run(): Promise<{ tagged: boolean; val: number }> { const c = new Calc(); return { tagged: Calc.tagged, val: await c.compute(5) }; }\n"
        ),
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

    # 1. ESM with zero helpers needed -> no tslib import
    add("esm", "no-helpers-needed", [{
        "args": [],
        "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ x: m.x }));",
    }], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": "export const x: number = 1;\n",
    })

    # 2. ESM async/await at ES2015 -> imports ONLY __awaiter
    add("esm", "async-await-es2015", [{
        "args": [],
        "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ r: await m.calc(41) }));",
    }], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"target": "ES2015"}, ["src/**/*"]),
        "src/a.ts": "export async function calc(x: number): Promise<number> { return (await Promise.resolve(x)) + 1; }\n",
    })

    # 3. ESM legacy decorator + async -> imports ONLY __awaiter, __decorate (alphabetical)
    add("esm", "legacy-decorator-and-async", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const b = new m.Box();"
            "console.log(JSON.stringify({ tagged: m.Box.tagged, val: await b.val() }));"
        ),
    }], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"target": "ES2015", "experimentalDecorators": True}, ["src/**/*"]),
        "src/a.ts": (
            "function tag(ctor: any) { ctor.tagged = true; return ctor; }\n"
            "@tag\n"
            "export class Box {\n"
            "  static tagged: boolean;\n"
            "  async val(): Promise<number> { return await Promise.resolve(7); }\n"
            "}\n"
        ),
    })

    # 4. ESM Stage 3 decorator -> imports ONLY __esDecorate, __runInitializers
    add("esm", "stage3-decorator", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({ ran: m.ran, name: m.Service.name }));"
        ),
    }], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": (
            "export let ran = false;\n"
            "function mark(value: any, ctx: any) { ctx.addInitializer(() => { ran = true; }); return value; }\n"
            "@mark\n"
            "export class Service {}\n"
        ),
    })

    # 5. ESM rewriteRelativeImportExtensions dynamic import -> __rewriteRelativeImportExtension
    add("esm", "rewrite-dynamic-import", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const loaded = await m.load('./target.ts');"
            "console.log(JSON.stringify({ v: loaded.v }));"
        ),
    }], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"rewriteRelativeImportExtensions": True}, ["src/**/*"]),
        "src/target.ts": "export const v: number = 99;\n",
        "src/a.ts": "export const load = (p: string) => import(p);\n",
    })

    # 6. CJS import default + namespace -> const tslib_1 = require("tslib") + tslib_1.__importDefault / __importStar
    add("cjs", "import-default-and-star", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const m = req('./dist/a.js');"
            "console.log(JSON.stringify({ out: m.out }));"
        ),
    }], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext", "esModuleInterop": True}, ["src/**/*"]),
        "src/dep.ts": "export default 40;\nexport const named = 2;\n",
        "src/a.ts": "import def from './dep.js';\nimport * as ns from './dep.js';\nexport const out: number = def + ns.named;\n",
    })

    # 7. CJS with zero helpers needed -> no tslib require, no ESM import
    add("cjs", "no-helpers-needed", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "console.log(JSON.stringify({ x: req('./dist/a.js').x }));"
        ),
    }], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, ["src/**/*"]),
        "src/a.ts": "export const x: number = 9;\n",
    })

    # 8. CJS async + legacy decorator -> const tslib_1 = require("tslib") + tslib_1.__awaiter / __decorate
    add("cjs", "async-and-decorator", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const m = req('./dist/a.js');"
            "const b = new m.Box();"
            "console.log(JSON.stringify({ tagged: m.Box.tagged, val: await b.val() }));"
        ),
    }], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({
            "target": "ES2015",
            "module": "NodeNext",
            "moduleResolution": "NodeNext",
            "experimentalDecorators": True,
        }, ["src/**/*"]),
        "src/a.ts": (
            "function tag(ctor: any) { ctor.tagged = true; return ctor; }\n"
            "@tag\n"
            "export class Box {\n"
            "  static tagged: boolean;\n"
            "  async val(): Promise<number> { return await Promise.resolve(5); }\n"
            "}\n"
        ),
    })

    # 9. NodeNext dual CJS + nested ESM with sourceMap: true (verifying line shift & dual runtime!)
    add("nodenext", "dual-cjs-and-esm-sourcemap", [{
        "args": [],
        "node_check": (
            "import { createRequire } from 'node:module';"
            "const req = createRequire(import.meta.url);"
            "const c = req('./dist/cjs.js');"
            "const e = await import('./dist/esm/mod.js');"
            "console.log(JSON.stringify({ c: await c.f(1), e: await e.f(2) }));"
        ),
    }], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "dist/esm/package.json": json.dumps({"type": "module"}) + "\n",
        "src/esm/package.json": json.dumps({"type": "module"}) + "\n",
        "tsconfig.json": cfg({
            "target": "ES2015",
            "module": "NodeNext",
            "moduleResolution": "NodeNext",
            "sourceMap": True,
        }, ["src/**/*"]),
        "src/cjs.ts": "export async function f(x: number): Promise<number> { return (await Promise.resolve(x)) + 10; }\n",
        "src/esm/mod.ts": "export async function f(x: number): Promise<number> { return (await Promise.resolve(x)) + 20; }\n",
    })

    # 10. noEmitHelpers + CLI --importHelpers false override vs both true
    add("flags", "noEmitHelpers-and-cli-override", [
        {"args": ["--importHelpers", "false", "--noEmitHelpers", "true"]},
        {
            "args": ["--importHelpers", "true", "--noEmitHelpers", "true"],
            "node_check": (
                "import { createRequire } from 'node:module';"
                "const req = createRequire(import.meta.url);"
                "console.log(JSON.stringify({ v: req('./dist/a.js').v }));"
            ),
        },
    ], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({"module": "NodeNext", "moduleResolution": "NodeNext"}, ["src/**/*"]),
        "src/dep.ts": "export default 77;\n",
        "src/a.ts": "import def from './dep.js';\nexport const v: number = def;\n",
    })

    # 11. Incremental cold (no helper) -> edit adds async helper -> edit removes helper
    add("incremental", "add-and-remove-helper", [
        {
            "args": [],
            "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ v: m.v }));",
        },
        {
            "args": [],
            "edits": {"src/a.ts": "export async function v(): Promise<number> { return await Promise.resolve(10); }\n"},
            "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ v: await m.v() }));",
        },
        {
            "args": [],
            "edits": {"src/a.ts": "export const v: number = 2;\n"},
            "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ v: m.v }));",
        },
    ], {
        **TSLIB_PKG,
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"target": "ES2015", "incremental": True}, ["src/**/*"]),
        "src/a.ts": "export const v: number = 1;\n",
    })

    # 12. Solution -b cold + warm with composite library using importHelpers
    add("build", "solution-composite-importHelpers", [
        {
            "args": ["-b", "--listEmittedFiles"],
            "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify(await m.run()));",
        },
        {
            "args": ["-b", "--listEmittedFiles"],
            "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify(await m.run()));",
        },
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/ordinary-helper-toggle",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                **TSLIB_PKG,
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "tsconfig.json": cfg({"target": "ES2015"}, ["src/**/*"]),
                "src/a.ts": "export const v: number = 1;\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ v: m.v }));",
                },
                {
                    "name": "add_async",
                    "edits": {"src/a.ts": "export async function v(): Promise<number> { return await Promise.resolve(33); }\n"},
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ v: await m.v() }));",
                },
            ],
        },
        {
            "id": "watch/nodenext-cjs-to-esm-tslib",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                **TSLIB_PKG,
                "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
                "tsconfig.json": cfg({"target": "ES2015", "module": "NodeNext", "moduleResolution": "NodeNext"}, ["src/**/*"]),
                "src/a.ts": "export async function f(): Promise<number> { return await Promise.resolve(12); }\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": (
                        "import { createRequire } from 'node:module';"
                        "const req = createRequire(import.meta.url);"
                        "console.log(JSON.stringify({ v: await req('./dist/a.js').f() }));"
                    ),
                },
                {
                    "name": "flip_to_module",
                    "edits": {"package.json": json.dumps({"name": "p", "type": "module"}) + "\n"},
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify({ v: await m.f() }));",
                },
            ],
        },
        {
            "id": "watch/solution-build-tslib",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify(await m.run()));",
                },
                {
                    "name": "edit_lib",
                    "edits": {
                        "lib/src/index.ts": (
                            "function tag(ctor: any) { ctor.tagged = true; return ctor; }\n"
                            "@tag\n"
                            "export class Calc {\n"
                            "  static tagged: boolean;\n"
                            "  async compute(x: number): Promise<number> { return (await Promise.resolve(x)) + 20; }\n"
                            "}\n"
                        ),
                    },
                    "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify(await m.run()));",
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
    if home["valid_maps"] != classic["valid_maps"] and home["valid_maps"] != native["valid_maps"]:
        reasons.append(f"valid_maps mismatch: home={home['valid_maps']} classic={classic['valid_maps']} native={native['valid_maps']}")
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
            with tempfile.TemporaryDirectory(prefix=f"g32-{eng_name}-") as td:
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
    print(f"import-helpers matrix: {len(observations)} observations, {len(failures)} failures")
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
            with tempfile.TemporaryDirectory(prefix=f"g32w-{eng_name}-") as td:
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
    print(f"import-helpers watch: {len(observations)} observations, {len(failures)} failures")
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
