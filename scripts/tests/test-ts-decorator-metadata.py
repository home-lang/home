#!/usr/bin/env python3
"""Goal 34 differential matrix and watch runner for emitDecoratorMetadata & __param parity."""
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

CONTROL = Path(__file__).with_name("test-ts-decorator-metadata-controls.json")
WATCH_TS_RE = re.compile(r"^\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\s*-\s*", re.MULTILINE)
BUILD_TS_RE = re.compile(r"^\[\d{1,2}:\d{2}:\d{2}(?:\s*[AP]M)?\]\s*", re.MULTILINE)
ESM_TSLIB_RE = re.compile(r'^import\s*\{\s*([^}]+)\s*\}\s*from\s*["\']tslib["\'];?', re.MULTILINE)

REFLECT_POLYFILL = (
    "const _meta = new WeakMap();"
    "Reflect.metadata = (k, v) => (target, prop) => {"
    "  let t = _meta.get(target); if (!t) { t = new Map(); _meta.set(target, t); }"
    "  const pk = prop === undefined ? '__class__' : prop;"
    "  let m = t.get(pk); if (!m) { m = new Map(); t.set(pk, m); }"
    "  m.set(k, v);"
    "};"
    "Reflect.getMetadata = (k, target, prop) => {"
    "  const t = _meta.get(target); if (!t) return undefined;"
    "  const m = t.get(prop === undefined ? '__class__' : prop);"
    "  return m ? m.get(k) : undefined;"
    "};"
    "const _tn = (x) => x === undefined ? 'undefined' : (x && x.name ? x.name : String(x));"
)

TSLIB_JS = """export function __decorate(decorators, target, key, desc) {
    var c = arguments.length, r = c < 3 ? target : desc === null ? desc = Object.getOwnPropertyDescriptor(target, key) : desc, d;
    if (typeof Reflect === "object" && typeof Reflect.decorate === "function") r = Reflect.decorate(decorators, target, key, desc);
    else for (var i = decorators.length - 1; i >= 0; i--) if (d = decorators[i]) r = (c < 3 ? d(r) : c > 3 ? d(target, key, r) : d(target, key)) || r;
    return c > 3 && r && Object.defineProperty(target, key, r), r;
}
export function __metadata(k, v) {
    if (typeof Reflect === "object" && typeof Reflect.metadata === "function") return Reflect.metadata(k, v);
}
export function __param(paramIndex, decorator) {
    return function (target, key) { decorator(target, key, paramIndex); };
}
"""

TSLIB_CJS = """"use strict";
Object.defineProperty(exports, "__esModule", { value: true });
exports.__decorate = function (decorators, target, key, desc) {
    var c = arguments.length, r = c < 3 ? target : desc === null ? desc = Object.getOwnPropertyDescriptor(target, key) : desc, d;
    if (typeof Reflect === "object" && typeof Reflect.decorate === "function") r = Reflect.decorate(decorators, target, key, desc);
    else for (var i = decorators.length - 1; i >= 0; i--) if (d = decorators[i]) r = (c < 3 ? d(r) : c > 3 ? d(target, key, r) : d(target, key)) || r;
    return c > 3 && r && Object.defineProperty(target, key, r), r;
};
exports.__metadata = function (k, v) {
    if (typeof Reflect === "object" && typeof Reflect.metadata === "function") return Reflect.metadata(k, v);
};
exports.__param = function (paramIndex, decorator) {
    return function (target, key) { decorator(target, key, paramIndex); };
};
"""

TSLIB_DTS = """export declare function __decorate(decorators: Function[], target: any, key?: string | symbol, desc?: any): any;
export declare function __metadata(metadataKey: any, metadataValue: any): { (target: Function): void; (target: Object, propertyKey: string | symbol): void; };
export declare function __param(paramIndex: number, decorator: ParameterDecorator): MethodDecorator;
"""


def tslib_files(cjs: bool = False) -> dict[str, str]:
    if cjs:
        return {
            "node_modules/tslib/package.json": json.dumps({
                "name": "tslib",
                "version": "2.8.1",
                "main": "tslib.cjs",
                "types": "tslib.d.ts",
            }) + "\n",
            "node_modules/tslib/tslib.cjs": TSLIB_CJS,
            "node_modules/tslib/tslib.d.ts": TSLIB_DTS,
        }
    return {
        "node_modules/tslib/package.json": json.dumps({
            "name": "tslib",
            "version": "2.8.1",
            "type": "module",
            "main": "tslib.js",
            "types": "tslib.d.ts",
        }) + "\n",
        "node_modules/tslib/tslib.js": TSLIB_JS,
        "node_modules/tslib/tslib.d.ts": TSLIB_DTS,
    }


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


def summarize_js_file(text: str) -> dict:
    esm_helpers: list[str] = []
    for m in ESM_TSLIB_RE.finditer(text):
        for tok in m.group(1).split(","):
            name = tok.strip()
            if name:
                esm_helpers.append(name)
    return {
        "has_inline_decorate": "var __decorate =" in text,
        "has_inline_metadata": "var __metadata =" in text,
        "has_inline_param": "var __param =" in text,
        "esm_tslib_helpers": sorted(esm_helpers),
        "has_cjs_tslib": 'require("tslib")' in text or "require('tslib')" in text,
        "uses_tslib_metadata": "tslib_1.__metadata(" in text,
        "uses_tslib_param": "tslib_1.__param(" in text,
        "has_metadata_call": "__metadata(" in text,
        "has_param_call": "__param(" in text,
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
        elif rel.endswith(".map"):
            obj = json.loads(text)
            if obj.get("version") == 3 and isinstance(obj.get("mappings"), str) and len(obj.get("sources", [])) > 0:
                valid_maps.append(rel)
    return {
        "emitted": emitted,
        "js_info": js_info,
        "dts_files": dts_files,
        "valid_maps": valid_maps,
    }


def run_node_check(work_dir: Path, script: str | None, cjs: bool = False) -> dict | None:
    if not script:
        return None
    cmd = ["node", "-e", REFLECT_POLYFILL + script] if cjs else ["node", "--input-type=module", "-e", REFLECT_POLYFILL + script]
    proc = _run_process_group(
        cmd,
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
        "experimentalDecorators": True,
        "emitDecoratorMetadata": True,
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
        "package.json": json.dumps({"name": "sol", "type": "module"}) + "\n",
        "tsconfig.json": json.dumps({
            "files": [],
            "references": [{"path": "./base"}, {"path": "./app"}],
        }, indent=2) + "\n",
        "base/tsconfig.json": cfg({
            "composite": True,
            "declaration": True,
            "sourceMap": True,
        }, ["src/**/*"]),
        "base/src/index.ts": (
            "export class Dep { value = 42; }\n"
            "export interface IDep { label: string; }\n"
        ),
        "app/tsconfig.json": json.dumps({
            "compilerOptions": {
                "target": "ES2022",
                "module": "ESNext",
                "moduleResolution": "Bundler",
                "experimentalDecorators": True,
                "emitDecoratorMetadata": True,
                "strict": True,
                "composite": True,
                "sourceMap": True,
                "rootDir": "src",
                "outDir": "dist",
            },
            "include": ["src/**/*"],
            "references": [{"path": "../base"}],
        }, indent=2) + "\n",
        "app/src/main.ts": (
            "import { Dep, IDep } from '../../base/dist/index.js';\n"
            "function injectable(_t: any) {}\n"
            "@injectable\n"
            "export class Svc {\n"
            "  constructor(dep: Dep, cfg: IDep) { void dep; void cfg; }\n"
            "}\n"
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

    # 1. Full class constructor metadata type serialization (primitives, classes, interfaces, aliases, generics, unions, literals, enums, builtins)
    add("class", "ctor-types-and-erasure", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const pts = Reflect.getMetadata('design:paramtypes', m.Svc) || [];"
            "console.log(JSON.stringify(pts.map(_tn)));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": (
            "function dec(_t: any) {}\n"
            "class Dep {}\n"
            "interface IFoo { a: number; }\n"
            "type StrAlias = string;\n"
            "type ObjAlias = { x: number };\n"
            "enum NumEnum { A = 1, B = 2 }\n"
            "enum StrEnum { A = 'a', B = 'b' }\n"
            "enum MixEnum { A = 1, B = 'b' }\n"
            "const enum CEnum { X = 1 }\n"
            "@dec\n"
            "export class Svc<T> {\n"
            "  constructor(\n"
            "    a: string, b: number, c: boolean, d: symbol, e: bigint,\n"
            "    f: Dep, g: IFoo, h: StrAlias, i: ObjAlias, j: T,\n"
            "    k: string | null, l: string | number, m: 'a' | 'b', n: 1 | 2, o: true | false,\n"
            "    p: 'lit', q: 42, r: true, s: string[], t: [number, string],\n"
            "    u: () => void, v: any, w: unknown, x: undefined,\n"
            "    y: Date, z: Map<string, number>, e1: NumEnum, e2: StrEnum, e3: MixEnum, e4: CEnum\n"
            "  ) { void [a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v,w,x,y,z,e1,e2,e3,e4]; }\n"
            "}\n"
        ),
    })

    # 2. No constructor vs empty constructor + export default class
    add("class", "no-ctor-vs-empty-ctor", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const noCtor = Reflect.getMetadata('design:paramtypes', m.NoCtor);"
            "const emptyCtor = Reflect.getMetadata('design:paramtypes', m.EmptyCtor);"
            "const defSvc = Reflect.getMetadata('design:paramtypes', m.default);"
            "console.log(JSON.stringify({"
            "  noCtor: noCtor === undefined ? null : noCtor.map(_tn),"
            "  emptyCtor: emptyCtor === undefined ? null : emptyCtor.map(_tn),"
            "  defSvc: defSvc === undefined ? null : defSvc.map(_tn)"
            "}));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": (
            "function dec(_t: any) {}\n"
            "@dec export class NoCtor {}\n"
            "@dec export class EmptyCtor { constructor() {} }\n"
            "@dec export default class DefSvc { constructor(n: number) { void n; } }\n"
        ),
    })

    # 3. Constructor & method parameter decorators (with and without class/method decorators)
    add("param", "ctor-and-method-param-decorators", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({"
            "  log: m.log,"
            "  onlyCtor: (Reflect.getMetadata('design:paramtypes', m.OnlyCtorParam) || []).map(_tn),"
            "  classCtor: (Reflect.getMetadata('design:paramtypes', m.ClassAndCtorParam) || []).map(_tn),"
            "  onlyMethodType: _tn(Reflect.getMetadata('design:type', m.OnlyMethodParam.prototype, 'greet')),"
            "  onlyMethodParams: (Reflect.getMetadata('design:paramtypes', m.OnlyMethodParam.prototype, 'greet') || []).map(_tn),"
            "  onlyMethodRet: _tn(Reflect.getMetadata('design:returntype', m.OnlyMethodParam.prototype, 'greet')),"
            "  staticParams: (Reflect.getMetadata('design:paramtypes', m.MethodAndParam, 'compute') || []).map(_tn),"
            "  staticRet: _tn(Reflect.getMetadata('design:returntype', m.MethodAndParam, 'compute'))"
            "}));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": (
            "export const log: string[] = [];\n"
            "function pdec(t: any, k: any, i: number) { log.push('param:' + (typeof t === 'function' ? t.name : t.constructor.name) + ':' + String(k) + ':' + String(i)); }\n"
            "function mdec(t: any, k: any, d: PropertyDescriptor) { log.push('method:' + (typeof t === 'function' ? t.name : t.constructor.name) + ':' + String(k) + ':' + String(typeof d)); }\n"
            "function cdec(t: any) { log.push('class:' + t.name); }\n"
            "export class Dep {}\n"
            "export class OnlyCtorParam {\n"
            "  constructor(@pdec a: Dep, b: string) { void a; void b; }\n"
            "}\n"
            "@cdec\n"
            "export class ClassAndCtorParam {\n"
            "  constructor(@pdec a: Dep) { void a; }\n"
            "}\n"
            "export class OnlyMethodParam {\n"
            "  greet(@pdec name: string, count: number): boolean { return count > 0 && name.length > 0; }\n"
            "}\n"
            "export class MethodAndParam {\n"
            "  @mdec\n"
            "  static compute(@pdec x: number): string { return String(x); }\n"
            "}\n"
        ),
    })

    # 4. Methods: explicit return, void, unannotated, async Promise<T>, async unannotated
    add("methods", "return-types-and-async", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const out = {};"
            "for (const name of ['m1', 'm2', 'm3', 'm4', 'm5']) {"
            "  out[name] = {"
            "    type: _tn(Reflect.getMetadata('design:type', m.M.prototype, name)),"
            "    params: (Reflect.getMetadata('design:paramtypes', m.M.prototype, name) || []).map(_tn),"
            "    ret: _tn(Reflect.getMetadata('design:returntype', m.M.prototype, name))"
            "  };"
            "}"
            "console.log(JSON.stringify(out));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": (
            "function mdec(_t: any, _k: any, _d: PropertyDescriptor) {}\n"
            "export class M {\n"
            "  @mdec m1(a: string): number { return a.length; }\n"
            "  @mdec m2(a: string): void { void a; }\n"
            "  @mdec m3(a: string) { return a.length; }\n"
            "  @mdec async m4(a: string): Promise<number> { return a.length; }\n"
            "  @mdec async m5(a: string) { return a.length; }\n"
            "}\n"
        ),
    })

    # 5. Properties (instance & static, descriptor is void 0) and accessors (get+set, set-only, unannotated get)
    add("members", "properties-and-accessors", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify({"
            "  log: m.log,"
            "  a: _tn(Reflect.getMetadata('design:type', m.P.prototype, 'a')),"
            "  b: _tn(Reflect.getMetadata('design:type', m.P.prototype, 'b')),"
            "  c: _tn(Reflect.getMetadata('design:type', m.P.prototype, 'c')),"
            "  d: _tn(Reflect.getMetadata('design:type', m.P.prototype, 'd')),"
            "  e: _tn(Reflect.getMetadata('design:type', m.P.prototype, 'e')),"
            "  s: _tn(Reflect.getMetadata('design:type', m.P, 's')),"
            "  valType: _tn(Reflect.getMetadata('design:type', m.P.prototype, 'val')),"
            "  valParams: (Reflect.getMetadata('design:paramtypes', m.P.prototype, 'val') || []).map(_tn),"
            "  valRet: _tn(Reflect.getMetadata('design:returntype', m.P.prototype, 'val')),"
            "  onlySetType: _tn(Reflect.getMetadata('design:type', m.P.prototype, 'onlySet')),"
            "  onlySetParams: (Reflect.getMetadata('design:paramtypes', m.P.prototype, 'onlySet') || []).map(_tn),"
            "  unannType: _tn(Reflect.getMetadata('design:type', m.P.prototype, 'unannotated')),"
            "  unannParams: (Reflect.getMetadata('design:paramtypes', m.P.prototype, 'unannotated') || []).map(_tn)"
            "}));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": (
            "export const log: string[] = [];\n"
            "function prop(_t: any, k: any, d?: any) { log.push('prop:' + String(k) + ':' + String(d)); }\n"
            "function acc(_t: any, k: any, d: PropertyDescriptor) { log.push('acc:' + String(k) + ':' + String(typeof d)); }\n"
            "export class Dep {}\n"
            "interface Iface { x: number; }\n"
            "export class P {\n"
            "  @prop a: string = 'hi';\n"
            "  @prop b?: number;\n"
            "  @prop c!: Dep;\n"
            "  @prop d!: Iface;\n"
            "  @prop e = 123;\n"
            "  @prop static s: boolean = true;\n"
            "  @acc get val(): number { return 1; }\n"
            "  set val(v: number) { void v; }\n"
            "  @acc set onlySet(v: string) { void v; }\n"
            "  @acc get unannotated() { return 1; }\n"
            "}\n"
        ),
    })

    # 6. Cross-file value import preservation vs type-only elision
    add("imports", "value-import-preservation-and-elision", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const dep = await import('./dist/dep.js');"
            "const pts = Reflect.getMetadata('design:paramtypes', m.Svc) || [];"
            "console.log(JSON.stringify({"
            "  param0IsDep: pts[0] === dep.Dep,"
            "  paramNames: pts.map(_tn),"
            "  pType: _tn(Reflect.getMetadata('design:type', m.Svc.prototype, 'p')),"
            "  tdType: _tn(Reflect.getMetadata('design:type', m.Svc.prototype, 'td'))"
            "}));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/dep.ts": (
            "export class Dep { value = 42; }\n"
            "export interface IDep { x: number; }\n"
            "export class UnusedDep { value = 0; }\n"
            "export type TypeDep = Dep;\n"
        ),
        "src/a.ts": (
            "import { Dep, IDep, UnusedDep, TypeDep } from './dep.js';\n"
            "import type { Dep as TypeOnlyDep } from './dep.js';\n"
            "function dec(_t: any) {}\n"
            "function prop(_t: any, _k: any) {}\n"
            "@dec\n"
            "export class Svc {\n"
            "  @prop p!: TypeOnlyDep;\n"
            "  @prop td!: TypeDep;\n"
            "  constructor(a: Dep, b: IDep) { void a; void b; }\n"
            "}\n"
            "export type KeepUnused = UnusedDep;\n"
        ),
    })

    # 7. strict: false collapses T | null and T | undefined to T
    add("strict", "non-strict-union-nullish-collapse", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "const pts = Reflect.getMetadata('design:paramtypes', m.U) || [];"
            "console.log(JSON.stringify(pts.map(_tn)));"
        ),
    }], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"strict": False}, ["src/**/*"]),
        "src/a.ts": (
            "function dec(_t: any) {}\n"
            "@dec\n"
            "export class U {\n"
            "  constructor(a: string | undefined, b: string | null, c: number | null | undefined, d: string | number) { void [a,b,c,d]; }\n"
            "}\n"
        ),
    })

    # 8. importHelpers: true in ESM and CommonJS with tslib
    esm_tslib_files = {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"importHelpers": True}, ["src/**/*"]),
        "src/a.ts": (
            "function cdec(_t: any) {}\n"
            "function pdec(_t: any, _k: any, _i: number) {}\n"
            "@cdec\n"
            "export class Svc {\n"
            "  constructor(@pdec a: string, b: number) { void a; void b; }\n"
            "}\n"
        ),
        **tslib_files(cjs=False),
    }
    add("helpers", "import-helpers-esm", [{
        "args": [],
        "node_check": (
            "const m = await import('./dist/a.js');"
            "console.log(JSON.stringify((Reflect.getMetadata('design:paramtypes', m.Svc) || []).map(_tn)));"
        ),
    }], esm_tslib_files)

    cjs_tslib_files = {
        "package.json": json.dumps({"name": "p", "type": "commonjs"}) + "\n",
        "tsconfig.json": cfg({
            "module": "NodeNext",
            "moduleResolution": "NodeNext",
            "importHelpers": True,
        }, ["src/**/*"]),
        "src/a.ts": (
            "function cdec(_t: any) {}\n"
            "function pdec(_t: any, _k: any, _i: number) {}\n"
            "@cdec\n"
            "export class Svc {\n"
            "  constructor(@pdec a: string, b: number) { void a; void b; }\n"
            "}\n"
        ),
        **tslib_files(cjs=True),
    }
    add("helpers", "import-helpers-cjs", [{
        "args": [],
        "node_cjs": True,
        "node_check": (
            "const m = require('./dist/a.js');"
            "console.log(JSON.stringify((Reflect.getMetadata('design:paramtypes', m.Svc) || []).map(_tn)));"
        ),
    }], cjs_tslib_files)

    # 9. noEmitHelpers: true and CLI --emitDecoratorMetadata false override
    add("flags", "no-emit-helpers-and-cli-override", [
        {
            "args": ["--noEmitHelpers"],
        },
        {
            "args": ["--emitDecoratorMetadata", "false"],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "const pts = Reflect.getMetadata('design:paramtypes', m.Svc);"
                "console.log(JSON.stringify({ hasMeta: pts !== undefined }));"
            ),
        },
    ], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({}, ["src/**/*"]),
        "src/a.ts": (
            "function cdec(_t: any) {}\n"
            "@cdec\n"
            "export class Svc {\n"
            "  constructor(a: string) { void a; }\n"
            "}\n"
        ),
    })

    # 10. Diagnostics: TS5052 when emitDecoratorMetadata specified without experimentalDecorators
    add("diagnostics", "missing-experimental-decorators", [
        {
            "args": [],
        },
        {
            "args": ["--emitDecoratorMetadata"],
            "edits": {"tsconfig.json": cfg({"experimentalDecorators": None, "emitDecoratorMetadata": None}, ["src/**/*"])},
        },
    ], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"experimentalDecorators": None}, ["src/**/*"]),
        "src/a.ts": "export class A { x = 1; }\n",
    })

    # 11. Incremental cold -> edit param type -> warm
    add("incremental", "metadata-edit-and-warm", [
        {
            "args": [],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify((Reflect.getMetadata('design:paramtypes', m.Svc) || []).map(_tn)));"
            ),
        },
        {
            "args": [],
            "edits": {
                "src/a.ts": (
                    "function dec(_t: any) {}\n"
                    "export class Dep {}\n"
                    "@dec\n"
                    "export class Svc { constructor(a: Dep, b: boolean) { void a; void b; } }\n"
                ),
            },
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify((Reflect.getMetadata('design:paramtypes', m.Svc) || []).map(_tn)));"
            ),
        },
        {
            "args": [],
            "node_check": (
                "const m = await import('./dist/a.js');"
                "console.log(JSON.stringify((Reflect.getMetadata('design:paramtypes', m.Svc) || []).map(_tn)));"
            ),
        },
    ], {
        "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
        "tsconfig.json": cfg({"incremental": True}, ["src/**/*"]),
        "src/a.ts": (
            "function dec(_t: any) {}\n"
            "export class Dep {}\n"
            "@dec\n"
            "export class Svc { constructor(a: string) { void a; } }\n"
        ),
    })

    # 12. Solution -b cold + warm with composite library + source maps + live metadata check
    add("build", "solution-composite-metadata", [
        {
            "args": ["-b", "--listEmittedFiles"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "const b = await import('./base/dist/index.js');"
                "const pts = Reflect.getMetadata('design:paramtypes', m.Svc) || [];"
                "console.log(JSON.stringify({ isDep: pts[0] === b.Dep, names: pts.map(_tn) }));"
            ),
        },
        {
            "args": ["-b", "--listEmittedFiles"],
            "node_check": (
                "const m = await import('./app/dist/main.js');"
                "const b = await import('./base/dist/index.js');"
                "const pts = Reflect.getMetadata('design:paramtypes', m.Svc) || [];"
                "console.log(JSON.stringify({ isDep: pts[0] === b.Dep, names: pts.map(_tn) }));"
            ),
        },
    ], solution_files())

    return cases


def watch_cases() -> list[dict]:
    return [
        {
            "id": "watch/ordinary-param-type-edit",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "tsconfig.json": cfg({}, ["src/**/*"]),
                "src/a.ts": "function dec(_t: any) {}\n@dec export class Svc { constructor(a: string) { void a; } }\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify((Reflect.getMetadata('design:paramtypes', m.Svc) || []).map(_tn)));",
                },
                {
                    "name": "change_param_type",
                    "edits": {"src/a.ts": "function dec(_t: any) {}\n@dec export class Svc { constructor(a: number, b: boolean) { void a; void b; } }\n"},
                    "node_check": "const m = await import('./dist/a.js'); console.log(JSON.stringify((Reflect.getMetadata('design:paramtypes', m.Svc) || []).map(_tn)));",
                },
            ],
        },
        {
            "id": "watch/tsconfig-metadata-toggle",
            "args": ["--watch", "--preserveWatchOutput"],
            "files": {
                "package.json": json.dumps({"name": "p", "type": "module"}) + "\n",
                "tsconfig.json": cfg({}, ["src/**/*"]),
                "src/a.ts": "function dec(_t: any) {}\n@dec export class Svc { constructor(a: string) { void a; } }\n",
            },
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./dist/a.js'); const pts = Reflect.getMetadata('design:paramtypes', m.Svc); console.log(JSON.stringify(pts ? pts.map(_tn) : null));",
                },
                {
                    "name": "disable_metadata",
                    "edits": {"tsconfig.json": cfg({"emitDecoratorMetadata": False}, ["src/**/*"])},
                    "node_check": "const m = await import('./dist/a.js'); const pts = Reflect.getMetadata('design:paramtypes', m.Svc); console.log(JSON.stringify(pts ? pts.map(_tn) : null));",
                },
            ],
        },
        {
            "id": "watch/solution-build-metadata",
            "args": ["-b", "--watch", "--preserveWatchOutput"],
            "files": solution_files(),
            "phases": [
                {
                    "name": "initial",
                    "edits": None,
                    "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify((Reflect.getMetadata('design:paramtypes', m.Svc) || []).map(_tn)));",
                },
                {
                    "name": "edit_app_ctor",
                    "edits": {
                        "app/src/main.ts": (
                            "import { Dep, IDep } from '../../base/dist/index.js';\n"
                            "function injectable(_t: any) {}\n"
                            "@injectable\n"
                            "export class Svc {\n"
                            "  constructor(dep: Dep, cfg: IDep, count: number) { void dep; void cfg; void count; }\n"
                            "}\n"
                        ),
                    },
                    "node_check": "const m = await import('./app/dist/main.js'); console.log(JSON.stringify((Reflect.getMetadata('design:paramtypes', m.Svc) || []).map(_tn)));",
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
        per_engine_steps: dict[str, list[dict]] = {name: [] for name, _ in engines}
        for name, exe in engines:
            work_dir = Path(tempfile.mkdtemp(prefix=f"g34-{name}-{case['name']}-"))
            try:
                write_fixture(work_dir, case["files"])
                for idx, step in enumerate(case["steps"]):
                    if step.get("edits"):
                        apply_edits(work_dir, step["edits"])
                    proc = _run_process_group(
                        [exe, *step["args"]],
                        cwd=work_dir,
                        capture_output=True,
                        text=True,
                        timeout=60,
                    )
                    norm = normalize_output(proc.stdout + proc.stderr, work_dir)
                    diags = extract_diagnostics(norm)
                    tsfiles = extract_tsfiles(norm) if "--listEmittedFiles" in step["args"] else None
                    collected = collect_outputs(work_dir)
                    node_res = run_node_check(work_dir, step.get("node_check"), cjs=bool(step.get("node_cjs")))
                    obs = {
                        "case": case["id"],
                        "step": idx,
                        "engine": name,
                        "exit": proc.returncode,
                        "diagnostics": diags,
                        "tsfiles": tsfiles,
                        "emitted": collected["emitted"],
                        "js_info": collected["js_info"],
                        "dts_files": collected["dts_files"],
                        "valid_maps": collected["valid_maps"],
                        "node_check": node_res,
                    }
                    per_engine_steps[name].append(obs)
                    observations.append(obs)
            finally:
                shutil.rmtree(work_dir)

        for idx in range(len(case["steps"])):
            c = per_engine_steps["classic"][idx]
            n = per_engine_steps["native"][idx]
            key = f"{case['id']}#{idx}"
            if args.controls_only:
                controls.setdefault("matrix", {})[key] = {
                    "classic_exit": c["exit"],
                    "native_exit": n["exit"],
                    "classic_diags": c["diagnostics"],
                    "native_diags": n["diagnostics"],
                    "classic_emitted": c["emitted"],
                    "native_emitted": n["emitted"],
                    "classic_js_info": c["js_info"],
                    "native_js_info": n["js_info"],
                    "classic_node_check": c["node_check"],
                    "native_node_check": n["node_check"],
                    "sdk_agrees_exactly": (
                        c["exit"] == n["exit"]
                        and c["diagnostics"] == n["diagnostics"]
                        and c["emitted"] == n["emitted"]
                        and c["js_info"] == n["js_info"]
                        and c["valid_maps"] == n["valid_maps"]
                        and c["node_check"] == n["node_check"]
                    ),
                }
            else:
                h = per_engine_steps["home"][idx]
                reasons: list[str] = []
                if h["exit"] != c["exit"] and h["exit"] != n["exit"]:
                    reasons.append(f"exit mismatch: home={h['exit']} classic={c['exit']} native={n['exit']}")
                if h["diagnostics"] != c["diagnostics"] and h["diagnostics"] != n["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h['diagnostics']} classic={c['diagnostics']} native={n['diagnostics']}")
                reasons.extend(compare_outputs(h, c, n))
                if reasons:
                    failures.append({"case": key, "reasons": reasons})

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "matrix",
        "controls_only": args.controls_only,
        "compilers": compilers,
        "passed": len(failures) == 0,
        "observations": observations,
        "failures": failures,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"decorator-metadata matrix: {len(observations)} observations, {len(failures)} failures")
    if failures:
        for f in failures:
            print("FAIL:", f["case"], f["reasons"])
        raise SystemExit(1)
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
        per_engine_phases: dict[str, list[dict]] = {name: [] for name, _ in engines}
        for name, exe in engines:
            work_dir = Path(tempfile.mkdtemp(prefix=f"g34-watch-{name}-"))
            proc: subprocess.Popen | None = None
            try:
                write_fixture(work_dir, case["files"])
                proc = subprocess.Popen(
                    [exe, *case["args"]],
                    cwd=work_dir,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                )
                for phase in case["phases"]:
                    if phase["edits"] is not None:
                        time.sleep(0.35)
                        apply_edits(work_dir, phase["edits"])
                    raw = wait_for_watch_cycle(proc, timeout=30.0)
                    norm = normalize_output(raw, work_dir)
                    diags = extract_diagnostics(norm)
                    collected = collect_outputs(work_dir)
                    node_res = run_node_check(work_dir, phase.get("node_check"))
                    obs = {
                        "case": case["id"],
                        "phase": phase["name"],
                        "engine": name,
                        "watched_ready": "Watching for file changes." in norm,
                        "diagnostics": diags,
                        "emitted": collected["emitted"],
                        "js_info": collected["js_info"],
                        "dts_files": collected["dts_files"],
                        "valid_maps": collected["valid_maps"],
                        "node_check": node_res,
                    }
                    per_engine_phases[name].append(obs)
                    observations.append(obs)
            finally:
                if proc is not None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=5)
                shutil.rmtree(work_dir)

        for idx, phase in enumerate(case["phases"]):
            c = per_engine_phases["classic"][idx]
            n = per_engine_phases["native"][idx]
            key = f"{case['id']}#{phase['name']}"
            if args.controls_only:
                controls.setdefault("watch", {})[key] = {
                    "classic_ready": c["watched_ready"],
                    "native_ready": n["watched_ready"],
                    "classic_diags": c["diagnostics"],
                    "native_diags": n["diagnostics"],
                    "classic_emitted": c["emitted"],
                    "native_emitted": n["emitted"],
                    "classic_js_info": c["js_info"],
                    "native_js_info": n["js_info"],
                    "classic_node_check": c["node_check"],
                    "native_node_check": n["node_check"],
                    "sdk_agrees_exactly": (
                        c["watched_ready"] and n["watched_ready"]
                        and c["diagnostics"] == n["diagnostics"]
                        and c["emitted"] == n["emitted"]
                        and c["js_info"] == n["js_info"]
                        and c["valid_maps"] == n["valid_maps"]
                        and c["node_check"] == n["node_check"]
                    ),
                }
            else:
                h = per_engine_phases["home"][idx]
                reasons: list[str] = []
                if not h["watched_ready"]:
                    reasons.append("watch did not reach ready state")
                if h["diagnostics"] != c["diagnostics"] and h["diagnostics"] != n["diagnostics"]:
                    reasons.append(f"diagnostics mismatch: home={h['diagnostics']} classic={c['diagnostics']} native={n['diagnostics']}")
                reasons.extend(compare_outputs(h, c, n))
                if reasons:
                    failures.append({"case": key, "reasons": reasons})

    if args.controls_only:
        CONTROL.write_text(json.dumps(controls, indent=2) + "\n", encoding="utf-8")

    report = {
        "mode": "watch",
        "controls_only": args.controls_only,
        "compilers": compilers,
        "passed": len(failures) == 0,
        "observations": observations,
        "failures": failures,
    }
    (out_dir / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"decorator-metadata watch: {len(observations)} observations, {len(failures)} failures")
    if failures:
        for f in failures:
            print("FAIL:", f["case"], f["reasons"])
        raise SystemExit(1)
    return report


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--mode", choices=["matrix", "watch"], required=True)
    p.add_argument("--home", default="zig-out/bin/home-tsc")
    p.add_argument("--classic", required=True)
    p.add_argument("--native", required=True)
    p.add_argument("--output", required=True)
    p.add_argument("--controls-only", action="store_true")
    args = p.parse_args()
    if args.mode == "matrix":
        run_matrix(args)
    else:
        run_watch(args)


if __name__ == "__main__":
    main()
