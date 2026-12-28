#!/usr/bin/env python3
"""Compare library and strictness option semantics with native TypeScript."""
from __future__ import annotations
import argparse
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group

from ts_reference import reference_library_package


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


@dataclass(frozen=True)
class Case:
    name: str
    options: dict
    declaration: str
    codes: tuple[str, ...] = ()
    source: str = 'export const value = 1;\n'
    installed: bool = False
    cli: tuple[str, ...] = ()
    diagnostic_file: str = 'globals.d.ts'
    exact_output: bool = False
    project: bool = True
    source_filename: str = "entry.ts"
    shared_source: str = 'export const shared = 1;\n'
    extra_sources: tuple[tuple[str, str], ...] = ()


GLOBALS = '\n'.join(f'interface {name} {{}}' for name in (
    'Array<T>', 'Boolean', 'CallableFunction', 'Function', 'IArguments',
    'NewableFunction', 'Number', 'Object', 'RegExp', 'String', 'Promise<T>',
    'PromiseConstructor', 'SymbolConstructor',
)) + '\n'
PROMISE = 'declare var Promise: any;\n'
SYMBOL = 'declare var Symbol: any;\n'
CASES = (
    Case('global-merged-interface-cycle', {'noLib': True, 'strict': True}, 'interface Merged { left: string; cycle: Cycle }\n', ('2322',),
         source='/// <reference path="./shared.ts" />\ndeclare const c: Cycle; const good: string = c.value.left; const bad: number = c.value.left;\n', diagnostic_file='entry.ts',
         shared_source='interface Merged { right: number }\n', extra_sources=(('third.d.ts', 'interface Cycle { value: Merged }\n'),)),
    Case('namespace-generic-over-global', {'noLib': True, 'strict': True}, 'interface Box { extra: Extra } interface Options<T> { global: T } declare namespace Tools { interface Options<T> { local: T } }\n', ('2322',),
         source='/// <reference path="./shared.ts" />\nconst good: string = Tools.factory.create({ local: \'ok\' }); const bad: number = Tools.factory.create({ local: \'ok\' });\n', diagnostic_file='entry.ts',
         shared_source='interface Extra { active: boolean } declare namespace Tools { interface Factory { create<T>(options: Options<T>): T } var factory: Factory }\n'),
    Case('namespace-generic-over-outer-local-global', {'noLib': True, 'strict': True}, 'interface Box { extra: Extra } declare namespace Tools { interface Options<T> { local: T } }\n', ('2322',),
         source='/// <reference path="./shared.ts" />\nconst good: string = Tools.factory.create({ local: \'ok\' }); const bad: number = Tools.factory.create({ local: \'ok\' });\n', diagnostic_file='entry.ts',
         shared_source='interface Extra { active: boolean } interface Options<T> { global: T } declare namespace Tools { interface Factory { create<T>(options: Options<T>): T } var factory: Factory }\n'),
    Case('namespace-function-local-generic-shadow', {'noLib': True, 'strict': True}, 'interface Box { extra: Extra } declare namespace Tools { interface Options<T> { foreign: T } }\n', ('2322',),
         source='/// <reference path="./shared.ts" />\nconst good: string = Tools.make(); const bad: number = Tools.make();\n', diagnostic_file='entry.ts',
         shared_source='interface Extra { active: boolean } namespace Tools { export function make() { interface Options<T> { privateValue: T } const value: Options<string> = { privateValue: \'ok\' }; return value.privateValue; } }\n'),
    Case('namespace-global-declaration-cycle', {'noLib': True, 'strict': True}, 'interface Box { extra: Extra } declare namespace Tools { interface Options { numeric?: boolean } interface Formatter { format(value: string): string } }\n', ('2322', '2345'),
         source='/// <reference path="./shared.ts" />\nconst good: string = Tools.factory.create({ numeric: true }).format(\'ok\');\nconst bad: number = Tools.factory.create({ numeric: true }).format(\'ok\');\nTools.factory.create({ numeric: \'bad\' });\n', diagnostic_file='entry.ts',
         shared_source='interface Extra { active: boolean } declare namespace Tools { interface Factory { create(options?: Options): Formatter } var factory: Factory }\n'),
    Case('namespace-global-field-cycle-reverse', {'noLib': True, 'strict': True}, 'interface Extra { active: boolean } declare namespace Tools { interface Factory { create(options?: Options): Formatter } var factory: Factory }\n', ('2322',),
         source='/// <reference path="./shared.ts" />\ndeclare const box: Box; const boxGood: boolean = box.extra.active; const boxBad: number = box.extra.active;\n', diagnostic_file='entry.ts',
         shared_source='interface Box { extra: Extra } declare namespace Tools { interface Options { numeric?: boolean } interface Formatter { format(value: string): string } }\n'),
    Case('namespace-generic-interface-cycle', {'noLib': True, 'strict': True}, 'interface Box { extra: Extra } declare namespace Tools { interface Options<T> { value: T; next?: Options<T> } }\n', ('2322',),
         source='/// <reference path="./shared.ts" />\nconst good: string = Tools.factory.create({ value: \'ok\', enabled: true }); const bad: number = Tools.factory.create({ value: \'ok\', enabled: true });\n', diagnostic_file='entry.ts',
         shared_source='interface Extra { active: boolean } declare namespace Tools { interface Options<T> { enabled?: boolean } interface Factory { create<T>(options: Options<T>): T } var factory: Factory }\n'),
    Case('namespace-augmentation-global-field-cycle', {'noLib': True, 'strict': True}, 'interface Extra { active: boolean } declare namespace Tools { interface Factory { create(options?: Options): Formatter } var factory: Factory }\n', ('2322', '2322'),
         source='/// <reference path="./shared.ts" />\nconst good: string = Tools.factory.create({ numeric: true }).format(\'ok\');\nconst bad: number = Tools.factory.create({ numeric: true }).format(\'ok\');\ndeclare const box: Box; const boxGood: boolean = box.extra.active; const boxBad: number = box.extra.active;\n', diagnostic_file='entry.ts',
         shared_source='export {}; declare global {interface Box { extra: Extra } namespace Tools { interface Options { numeric?: boolean } interface Formatter { format(value: string): string } }\n}\n'),
    Case('namespace-root-comment', {'noLib': True}, '', ('2503',),
         source='/// <reference path="./shared.ts" />\nlet value: Ghost.Value;\n',
         shared_source='// namespace Ghost {}\n'),
    Case('namespace-root-string', {'noLib': True}, '', ('2503',),
         source='/// <reference path="./shared.ts" />\nlet value: Ghost.Value;\n',
         shared_source='const text = "namespace Ghost {}";\n'),
    Case('namespace-root-nested', {'noLib': True}, '', ('2503',),
         source='/// <reference path="./shared.ts" />\nlet value: Ghost.Value;\n',
         shared_source='declare namespace Outer { namespace Ghost { interface Value { flag: boolean; } } }\n'),
    Case('namespace-root-quoted-module', {'noLib': True}, '', ('2503',),
         source='/// <reference path="./shared.ts" />\nlet value: Ghost.Value;\n',
         shared_source='declare module "pkg" { namespace Ghost { interface Value { flag: boolean; } } }\n'),
    Case('namespace-root-module-local', {'noLib': True}, '', ('2503',),
         source='/// <reference path="./shared.ts" />\nlet value: Ghost.Value;\n',
         shared_source='export {}; namespace Ghost { export interface Value { flag: boolean; } }\n'),
    Case('namespace-root-augmentation', {'noLib': True}, '',
         source='/// <reference path="./shared.ts" />\nlet value: Real.Value = {flag:true};\n',
         shared_source='export {}; declare global { namespace Real { interface Value { flag: boolean; } } }\n'),
    Case('namespace-root-dotted', {'noLib': True}, '',
         source='/// <reference path="./shared.ts" />\nlet value: Real.Inner.Value = {flag:true};\n',
         shared_source='declare namespace Real.Inner { interface Value { flag: boolean; } }\n'),
    Case('namespace-signature-reverse-admission', {'noLib': True},
         'declare namespace Tools { interface Factory { create(options?: Options): Formatter; } var factory: Factory; }\n', ('2322',),
         source='/// <reference path="./shared.ts" />\nconst good: string = Tools.factory.create({numeric:true}).format("ok"); const bad: number = Tools.factory.create({numeric:true}).format("ok");\n',
         diagnostic_file='entry.ts',
         shared_source='declare namespace Tools { interface Options { numeric?: boolean; } interface Formatter { format(value: string): string; } }\n'),
    Case('namespace-ordinary-global-identity', {'lib': ['ES5']}, 'declare namespace Tools { interface Options { numeric?: boolean; } interface Formatter { format(value: string): string; } }\n', ('2304', '2304'),
         source='import "./shared";\n', installed=True, shared_source='export {}; type Outside = Tools.Options; declare namespace global { namespace Tools { function create(options?: Options): Formatter; } }\n'),
    Case('namespace-ambient-fragments', {'lib': ['ES5']}, 'declare namespace Tools { interface Options { numeric?: boolean; } interface Formatter { format(value: string): string; } }\n', ('2322', '2322'),
         source='import "./shared";\nconst formatter = Tools.create({numeric:true}); const good:string = formatter.format("ok"); const bad:number = formatter.format("ok"); Tools.create({numeric:"bad"});\n', installed=True, shared_source='declare namespace Tools { function create(options?: Options): Formatter; }\n'),
    Case('namespace-qualified-fragments', {'lib': ['ES5']}, 'declare namespace Tools { interface Options { numeric?: boolean; } }\n', ('2322', '2322'),
         source='import "./shared";\nconst good:string = Tools.create({numeric:true}); const bad:number = Tools.create({numeric:true}); Tools.create({numeric:"bad"});\n', installed=True, shared_source='declare namespace Tools { function create(options?: Tools.Options): string; }\n'),
    Case('namespace-module-local-identity', {'lib': ['ES5']}, 'declare namespace Tools { interface Options { numeric?: boolean; } interface Formatter { format(value: string): string; } }\n', ('2304', '2304'),
         source='import "./shared";\n', installed=True, shared_source='export {}; declare namespace Tools { function create(options?: Options): Formatter; }\n'),
    Case('namespace-global-augmentation', {'lib': ['ES5']}, 'declare namespace Tools { interface Options { numeric?: boolean; } }\n', ('2322', '2322'),
         source='import "./shared";\nconst good:string = Tools.create({numeric:true}); const bad:number = Tools.create({numeric:true}); Tools.create({numeric:"bad"});\n', installed=True, shared_source='export {}; declare global { namespace Tools { function create(options?: Options): string; } }\n'),
    Case('source-owned-string-members', {'lib': ['ES5']}, 'interface String { custom(value: number): number; }\n', ('2322', '2345'),
         source='const good:number = "x".custom(1); const bad:string = "x".custom(1); "x".custom("bad");\n', installed=True, shared_source='export const shared = 1;\n\n'),
    Case('combined-union-object-constraint', {'lib': ['ES5']}, '', ('2322',),
         source='type F = <T extends {tag:string}>(value: T) => { a: T };\ntype G = <U extends {tag:string}>(value: U) => { b: U };\ndeclare const call: F | G;\nconst good = call({tag:"fine"});\nconst bad = call({tag:123});\n', installed=True),
    Case('collation-instance-es2020', {'lib': ['ES2020']}, '', (),
         source='interface LocaleShape { baseName:string; language:string; maximize():LocaleShape; minimize():LocaleShape; toString():string; }\ndeclare const locale:LocaleShape;\ndeclare const locales:readonly (string|LocaleShape)[];\n"a".localeCompare("b",locale);\n"a".localeCompare("b",locales);\n', installed=True),
    Case('collation-instance-esnext', {'lib': ['ESNext']}, '', ('2769', '2769'),
         source='interface LocaleShape { baseName:string; language:string; maximize():LocaleShape; minimize():LocaleShape; toString():string; }\ndeclare const locale:LocaleShape;\ndeclare const locales:readonly (string|LocaleShape)[];\n"a".localeCompare("b",locale);\n"a".localeCompare("b",locales);\n', installed=True),
    Case('collation-missing-instance-members', {'lib': ['ES2020']}, '', ('2769',),
         source='"a".localeCompare("b",{baseName:"en"});\n', installed=True),
    Case('collation-invalid-optional-domain', {'lib': ['ES2020']}, '', ('2769',),
         source='interface BadLocale {baseName:string;language:string;maximize():BadLocale;minimize():BadLocale;toString():string;caseFirst:"invalid";}\ndeclare const locale:BadLocale; "a".localeCompare("b",locale);\n', installed=True),
    Case('combined-union-generic-constraint', {'lib': ['ES5']}, '', ('2345',),
         source='type F = <T extends string>(value: T) => { a: T };\ntype G = <U extends string>(value: U) => { b: U };\ndeclare const call: F | G;\nconst good = call("fine");\nconst bad = call(123);\n', installed=True),
    Case('union-array-callback-result', {'lib': ['ES2023']}, '', ('2322',),
         source='type Scalar=string|number|boolean|null; type Value=Scalar|readonly Scalar[];\nfunction test(value:Value){ const candidates=Array.isArray(value)?value:[value]; const good:string[]=candidates.map(candidate=>String(candidate)); const bad:number[]=candidates.map(candidate=>String(candidate)); }\n', installed=True),
    Case('collation-es5-invalid-numeric', {'lib': ['ES5']}, '', ('2322',),
         source='"a".localeCompare("b",undefined,{numeric:"yes"});\n', installed=True),
    Case('collation-es2020-invalid-numeric', {'lib': ['ES2020']}, '', ('2769',),
         source='"a".localeCompare("b",undefined,{numeric:"yes"});\n', installed=True),
    Case('collation-es2020-invalid-sensitivity', {'lib': ['ES2020']}, '', ('2769',),
         source='"a".localeCompare("b",["en"],{sensitivity:"wrong"});\n', installed=True),
    Case('no-lib-promise-any', {'noLib': True}, PROMISE),
    Case('no-lib-symbol-any', {'noLib': True}, SYMBOL),
    Case('no-lib-authored-constructor-control', {'noLib': True},
         'declare var Promise: PromiseConstructor;\ndeclare var Symbol: SymbolConstructor;\n'),
    Case('empty-library-selection-promise-any', {'noLib': False, 'lib': []}, PROMISE),
    Case('no-lib-missing-promise-control', {'noLib': True}, '', ('2468', '2712'),
         'export const value = import("./shared");\n'),
    Case('es5-no-modern-constructors', {'lib': ['ES5']}, PROMISE + SYMBOL, installed=True),
    Case('core-does-not-provide-constructors', {'lib': ['ES5', 'ES2015.Core']}, PROMISE + SYMBOL, installed=True),
    Case('promise-constructor', {'lib': ['ES5', 'ES2015.Promise']}, PROMISE, ('2403',), installed=True),
    Case('iterable-transitive-symbol', {'lib': ['ES5', 'ES2015.Iterable']}, SYMBOL, ('2403',), installed=True),
    Case('promise-constructor-type-alias', {'lib': ['ES5', 'ES2015.Promise']},
         'type Constructor = PromiseConstructor;\ndeclare var Promise: Constructor;\n', installed=True),
    Case('symbol-constructor-type-alias', {'lib': ['ES5', 'ES2015.Symbol']},
         'type Constructor = SymbolConstructor;\ndeclare var Symbol: Constructor;\n', installed=True),
    Case('promise-augmentation-without-constructor', {'lib': ['ES5', 'ES2015.Iterable', 'ES2020.Promise']}, PROMISE, installed=True),
    Case('symbol-alias-without-constructor', {'lib': ['ES5', 'ESNext.Symbol']}, SYMBOL, installed=True),
    Case('es6-constructor-alias', {'lib': ['ES6']}, PROMISE + SYMBOL, ('2403', '2403'), installed=True),
    Case('function-local-symbol', {'lib': ['ES5', 'ES2015.Symbol']}, '',
         source='function local() { var Symbol: any; }\n', installed=True),
    Case('module-local-symbol', {'lib': ['ES5', 'ES2015.Symbol']}, '',
         source='export var Symbol: any;\n', installed=True),
    Case('inferred-shared-conflict', {'noLib': True}, 'declare var Shared: string;\n', ('2403',),
         source='var Shared = 123;\n', diagnostic_file='entry.ts'),
    Case('inferred-shared-compatible', {'noLib': True}, 'declare var Shared: number;\n',
         source='var Shared = 123;\n'),
    Case('inferred-promise-conflict', {'lib': ['ES5', 'ES2015.Promise']}, '', ('2403',),
         source='var Promise = 123;\n', installed=True, diagnostic_file='entry.ts'),
    Case('inferred-symbol-conflict', {'lib': ['ES5', 'ES2015.Symbol']}, '', ('2403',),
         source='var Symbol = 123;\n', installed=True, diagnostic_file='entry.ts'),
    Case('uninitialized-shared-conflict', {'noLib': True}, 'declare var Shared: string;\n', ('2403',),
         source='var Shared;\n', diagnostic_file='entry.ts'),
    Case('uninitialized-first-shared-conflict', {'noLib': True}, 'declare var Shared;\n', ('2403', '7005'),
         source='var Shared: string;\n', diagnostic_file='entry.ts'),
    Case('script-promise-conflict', {'lib': ['ES5', 'ES2015.Promise']}, '', ('2403',),
         source='var Promise: any;\n', installed=True, diagnostic_file='entry.ts'),
    Case('es5-missing-dynamic-promise', {'lib': ['ES5']}, '', ('2468', '2712'),
         source='export const value = import("./shared");\n', installed=True),
    Case('cli-rejects-library-filename', {'lib': ['ES5']}, '', ('6046',), installed=True,
         cli=('--lib', 'lib.es5.d.ts'), exact_output=True),
    Case('config-simple-unicode-lowercase', {'lib': ['ES5', 'ES2015.İTERABLE']}, SYMBOL, ('2403',), installed=True),
    Case('cli-simple-unicode-lowercase', {'lib': ['ES5']}, SYMBOL, ('2403',), installed=True,
         cli=('--lib', 'ES5,ES2015.İTERABLE')),
    Case('invalid-cli-library', {'lib': ['ES5']}, '', ('6046',), installed=True,
         cli=('--lib', 'invalid-library'), exact_output=True),
    Case('standalone-cli-es5', {'lib': []}, PROMISE, installed=True,
         cli=('--lib', 'ES5'), project=False),
    Case('standalone-cli-promise-constructor', {'lib': []}, PROMISE, ('2403',), installed=True,
         cli=('--lib', 'ES5,ES2015.Promise'), project=False),
    Case('cli-adds-constructor', {'lib': ['ES5']}, PROMISE, ('2403',), installed=True,
         cli=('--lib', 'ES5,ES2015.Promise')),
    Case('cli-removes-constructor', {'lib': ['ES5', 'ES2015.Promise']}, PROMISE, installed=True,
         cli=('--lib', 'ES5')),
    Case('cli-disables-no-lib', {'noLib': True}, PROMISE, ('2403',), installed=True,
         cli=('--noLib', 'false', '--lib', 'ES5,ES2015.Promise')),
    Case('strict-default', {'noLib': True}, '', ('7006',),
         source='export function echo(value) { return value; }\n'),
    Case('strict-false', {'noLib': True, 'strict': False}, '',
         source='export function echo(value) { return value; }\n'),
    Case('strict-true', {'noLib': True, 'strict': True}, '', ('7006',),
         source='export function echo(value) { return value; }\n'),
    Case('implicit-any-independent-false', {'noLib': True, 'noImplicitAny': False}, '',
         source='export function echo(value) { return value; }\n'),
    Case('cli-strict-false', {'noLib': True, 'strict': True}, '',
         source='export function echo(value) { return value; }\n', cli=('--strict', 'false')),
    Case('cli-strict-true', {'noLib': True, 'strict': False}, '', ('7006',),
         source='export function echo(value) { return value; }\n', cli=('--strict', 'true')),
    Case('cli-strict-retains-independent-false', {'noLib': True, 'strict': False, 'noImplicitAny': False}, '',
         source='export function echo(value) { return value; }\n', cli=('--strict', 'true')),
    Case('catch-default', {'noLib': True}, '', ('18046',),
         source='try {} catch (error) { error.message; }\n'),
    Case('catch-strict-false', {'noLib': True, 'strict': False}, '',
         source='try {} catch (error) { error.message; }\n'),
    Case('catch-independent-true', {'noLib': True, 'strict': False, 'useUnknownInCatchVariables': True}, '', ('2339',),
         source='try {} catch (error) { error.message; }\n'),
    Case('catch-indexed-strict-false', {'noLib': True, 'strict': False, 'useUnknownInCatchVariables': True}, '',
         source='try {} catch (error) { error["message"]; }\n'),
    Case('always-strict-default', {'noLib': True}, '', ('1100',),
         source='function f(arguments: any) {}\n'),
    Case('always-strict-strict-false', {'noLib': True, 'strict': False}, '', ('1100',),
         source='function f(arguments: any) {}\n'),
    Case('always-strict-explicit-false', {'noLib': True, 'alwaysStrict': False}, '', ('5108',),
         source='function f(arguments: any) {}\n', exact_output=True),
    Case('umd-uninitialized-local', {'lib': ['ES5']},
         'export var x: number;\nexport function fn(): void;\nexport interface Thing { n: typeof x }\nexport as namespace Foo;\n',
         ('2454',), source='Foo.fn();\nlet x: Foo.Thing;\nlet y: number = x.n;\n', installed=True),
    Case('umd-initialized-local', {'lib': ['ES5']},
         'export var x: number;\nexport function fn(): void;\nexport interface Thing { n: typeof x }\nexport as namespace Foo;\n',
         source='Foo.fn();\nlet x: Foo.Thing = { n: 1 };\nlet y: number = x.n;\n', installed=True),
    Case("cli-independent-any-false", {"noLib": True, "strict": True}, "", source="export function echo(value) { return value; }\n", cli=("--noImplicitAny", "false")),
    Case("cli-independent-catch-true", {"noLib": True, "strict": False}, "", ("2339",), source="try {} catch (error) { error.message; }\n", cli=("--useUnknownInCatchVariables", "true")),
    Case("signature-optional-vs-undefined", {"noLib": True, "strict": True}, "declare var Shared: (value?: number) => void;\n", ("2403",), source="declare var Shared: (value: number | undefined) => void;\n", diagnostic_file="entry.ts"),
    Case("signature-unused-generic-vs-plain", {"noLib": True, "strict": True}, "declare var Shared: <T>(value: number) => number;\n", ("2403",), source="declare var Shared: (value: number) => number;\n", diagnostic_file="entry.ts"),
    Case("builtin-iterator-default", {"noLib": True}, "type BuiltinIteratorReturn = intrinsic;\n", ("2322",), source="export const value: number = null as any as BuiltinIteratorReturn;\n"),
    Case("builtin-iterator-false", {"noLib": True, "strictBuiltinIteratorReturn": False}, "type BuiltinIteratorReturn = intrinsic;\n", source="export const value: number = null as any as BuiltinIteratorReturn;\n"),
    Case("generic-alpha-equivalent", {"noLib": True}, "declare var Shared: <T>(value: T) => T;\n", source="declare var Shared: <U>(value: U) => U;\n", diagnostic_file="entry.ts"),
    Case("generic-constraint-equivalent", {"noLib": True}, "declare var Shared: <T extends string>(value: T) => T;\n", source="declare var Shared: <U extends string>(value: U) => U;\n", diagnostic_file="entry.ts"),
    Case("generic-constraint-different", {"noLib": True}, "declare var Shared: <T extends string>(value: T) => T;\n", ("2403",), source="declare var Shared: <U extends number>(value: U) => U;\n", diagnostic_file="entry.ts"),
    Case("signature-predicate-different", {"noLib": True}, "declare var Shared: (value: unknown) => value is string;\n", ("2403",), source="declare var Shared: (value: unknown) => value is number;\n", diagnostic_file="entry.ts"),
    Case("signature-predicate-equivalent", {"noLib": True}, "declare var Shared: (value: unknown) => value is string;\n", source="declare var Shared: (other: unknown) => other is string;\n", diagnostic_file="entry.ts"),
    Case("standalone-strict-default", {}, "", ("7006",), source="export function echo(value) { return value; }\n", cli=("--noLib", "true"), project=False),
    Case("standalone-strict-false", {}, "", source="export function echo(value) { return value; }\n", cli=("--noLib", "true", "--strict", "false"), project=False),
    Case("standalone-independent-any-false", {}, "", source="export function echo(value) { return value; }\n", cli=("--noLib", "true", "--noImplicitAny", "false"), project=False),
    Case("standalone-always-strict-false", {}, "", ("5108",), source="function f(arguments: any) {}\n", cli=("--noLib", "true", "--alwaysStrict", "false"), project=False, exact_output=True),
    Case("nested-optional-alpha", {"noLib": True}, "declare var Shared: <T>(cb: (x?: T) => void) => void;\n", source="declare var Shared: <U>(cb: (x?: U) => void) => void;\n", diagnostic_file="entry.ts"),
    Case("nested-rest-alpha", {"noLib": True}, "declare var Shared: <T>(cb: (...x: T[]) => void) => void;\n", source="declare var Shared: <U>(cb: (...x: U[]) => void) => void;\n", diagnostic_file="entry.ts"),
    Case("nested-predicate-alpha", {"noLib": True}, "declare var Shared: <T>(cb: (x: unknown) => x is T) => void;\n", source="declare var Shared: <U>(cb: (x: unknown) => x is U) => void;\n", diagnostic_file="entry.ts"),
    Case("nested-generic-alpha", {"noLib": True}, "declare var Shared: <T>(cb: <V extends T>(value: V) => V) => T;\n", source="declare var Shared: <U>(cb: <W extends U>(value: W) => W) => U;\n", diagnostic_file="entry.ts"),
    Case("nested-optional-conflict", {"noLib": True}, "declare var Shared: <T>(cb: (x?: T) => void) => void;\n", ("2403",), source="declare var Shared: <U>(cb: (x: U | undefined) => void) => void;\n", diagnostic_file="entry.ts"),
    Case("nested-rest-conflict", {"noLib": True}, "declare var Shared: <T>(cb: (...x: T[]) => void) => void;\n", ("2403",), source="declare var Shared: <U>(cb: (x: U[]) => void) => void;\n", diagnostic_file="entry.ts"),
    Case("nested-predicate-conflict", {"noLib": True}, "declare var Shared: <T>(cb: (x: unknown) => x is T) => void;\n", ("2403",), source="declare var Shared: <U>(cb: (x: unknown) => x is number) => void;\n", diagnostic_file="entry.ts"),
    Case('union-callable-equivalent', {'noLib': True}, 'declare var Shared: ((value: number) => void) | undefined;\n', source='declare var Shared: ((value: number) => void) | undefined;\n', diagnostic_file='entry.ts'),
    Case('union-callable-conflict', {'noLib': True}, 'declare var Shared: ((value: number) => void) | undefined;\n', ('2403',), source='declare var Shared: ((value: string) => void) | undefined;\n', diagnostic_file='entry.ts'),
    Case('intersection-callable-equivalent', {'noLib': True}, 'declare var Shared: ((value: number) => void) & {name: string};\n', source='declare var Shared: ((value: number) => void) & {name: string};\n', diagnostic_file='entry.ts'),
    Case('intersection-callable-conflict', {'noLib': True}, 'declare var Shared: ((value: number) => void) & {name: string};\n', ('2403',), source='declare var Shared: ((value: number) => void) & {name: number};\n', diagnostic_file='entry.ts'),
    Case('union-nested-alpha', {'noLib': True}, 'declare var Shared: <T>(cb: ((value: T) => void) | undefined) => void;\n', source='declare var Shared: <U>(cb: ((value: U) => void) | undefined) => void;\n', diagnostic_file='entry.ts'),
    Case('ambient-function-eval', {'noLib': True}, 'declare function eval(code: string): any;\n'),
    Case('ambient-variable-eval', {'noLib': True}, 'declare var eval: any;\n', ('1100',)),
    Case('ambient-function-arguments', {'noLib': True}, 'declare function f(arguments: any): void;\n'),
    Case('ambient-namespace-eval', {'noLib': True}, 'declare namespace N { function eval(code: string): any; }\n'),
    Case('authored-ambient-function-eval', {'noLib': True}, '', source='declare function eval(code: string): any;\n'),
    Case('runtime-function-eval', {'noLib': True}, '', ('1100',), source='function eval(code: string) { return code; }\n'),
    Case('ambient-eval-implementation', {'noLib': True}, '', ('1183',), source='declare function eval(code: string) { return code; }\n'),
    Case('bodyless-eval-overload', {'noLib': True}, '', ('1100', '2391'), source='function eval(code: string): any;\n'),
    Case('catch-indexed-loose-implicit-any', {'noLib': True, 'strict': False, 'useUnknownInCatchVariables': True, 'noImplicitAny': True}, '', ('7053',), source='try {} catch (error) { error["message"]; }\n', exact_output=True),
    Case('unknown-index-object-key', {'strict': False, 'useUnknownInCatchVariables': True, 'noImplicitAny': True, 'lib': ['ES5']}, '', ('2538',), source='try {} catch (error) { error[{}]; }\n', installed=True, exact_output=True),
    Case('unknown-index-never-key', {'strict': False, 'useUnknownInCatchVariables': True, 'noImplicitAny': True, 'lib': ['ES5']}, '', source='try {} catch (error) { error[null as never]; }\n', installed=True, exact_output=True),
    Case('unknown-index-prototype-method', {'strict': False, 'useUnknownInCatchVariables': True, 'noImplicitAny': True, 'lib': ['ES5']}, '', source='try {} catch (error) { error["toString"](); }\n', installed=True, exact_output=True),
    Case('unknown-member-prototype-method', {'strict': False, 'useUnknownInCatchVariables': True, 'noImplicitAny': True, 'lib': ['ES5']}, '', source='try {} catch (error) { error.toString(); }\n', installed=True, exact_output=True),
    Case('unknown-index-object-key-loose-any', {'strict': False, 'useUnknownInCatchVariables': True, 'noImplicitAny': False, 'lib': ['ES5']}, '', ('2538',), source='try {} catch (error) { error[{}]; }\n', installed=True, exact_output=True),
    Case('unknown-index-symbol-key', {'strict': False, 'useUnknownInCatchVariables': True, 'noImplicitAny': True, 'lib': ['ES5']}, 'declare const key: unique symbol;\n', ('7053',), source='try {} catch (error) { error[key]; }\n', installed=True, exact_output=True),
    Case('unknown-index-prototype-without-library', {'strict': False, 'noLib': True, 'useUnknownInCatchVariables': True, 'noImplicitAny': True}, '', ('7053',), source='try {} catch (error) { error["toString"](); }\n', exact_output=True),
    Case('unknown-member-prototype-without-library', {'strict': False, 'noLib': True, 'useUnknownInCatchVariables': True, 'noImplicitAny': True}, '', ('2339',), source='try {} catch (error) { error.toString(); }\n', exact_output=True),
    Case('generator-strict-builtin-false', {'lib': ['ES6'], 'strict': True, 'strictBuiltinIteratorReturn': False}, 'declare var Promise: any;\ndeclare var Symbol: any;\n', ('2403', '2403'), installed=True),
    Case('generator-strict-functions-false', {'lib': ['ES6'], 'strict': True, 'strictFunctionTypes': False}, 'declare var Promise: any;\ndeclare var Symbol: any;\n', ('2403', '2403'), installed=True),
    Case('generator-loose-builtin-true', {'lib': ['ES6'], 'strict': False, 'strictBuiltinIteratorReturn': True}, 'declare var Promise: any;\ndeclare var Symbol: any;\n', ('2403', '2403'), installed=True),
    Case('generator-strict-null-false', {'lib': ['ES6'], 'strict': True, 'strictNullChecks': False, 'strictPropertyInitialization': False}, 'declare var Promise: any;\ndeclare var Symbol: any;\n', ('2403', '2403'), installed=True),
    Case('method-narrowing', {'noLib': True}, 'interface Parent { next(value: unknown): void }\n', source='interface Child extends Parent { next(value: string): void }\n'),
    Case('property-narrowing-rejected', {'noLib': True}, 'interface Parent { next: (value: unknown) => void }\n', ('2430',), source='interface Child extends Parent { next: (value: string) => void }\n'),
    Case('method-target-property-source', {'noLib': True}, 'interface Parent { next(value: unknown): void }\n', source='interface Child extends Parent { next: (value: string) => void }\n'),
    Case('property-target-method-source', {'noLib': True}, 'interface Parent { next: (value: unknown) => void }\n', ('2430',), source='interface Child extends Parent { next(value: string): void }\n'),
    Case('method-return-conflict', {'noLib': True}, 'interface Parent { next(value: unknown): number }\n', ('2430',), source='interface Child extends Parent { next(value: string): string }\n'),
    Case('generic-method-unrelated-rejected', {'noLib': True}, 'interface Parent<N> { next(value: N): void }\n', ('2430',), source='interface Child<N> extends Parent<N> { next(value: string): void }\n'),
    Case('outer-source-parameter-unrelated', {'noLib': True}, 'interface Parent { next(value: string): void }\n', ('2430',), source='interface Child<N> extends Parent { next(value: N): void }\n'),
    Case('outer-parameters-swapped', {'noLib': True}, 'interface Parent<A, B> { next(value: A): void }\n', ('2430',), source='interface Child<A, B> extends Parent<B, A> { next(value: A): void }\n'),
    Case('owned-generic-source', {'noLib': True}, 'interface Parent { next(value: string): void }\n', source='interface Child extends Parent { next<T>(value: T): void }\n'),
    Case('owned-generic-target', {'noLib': True}, 'interface Parent { next<T>(value: T): void }\n', ('2430',), source='interface Child extends Parent { next(value: string): void }\n'),
    Case('owned-generic-alpha', {'noLib': True}, 'interface Parent { next<T>(value: T): T }\n', source='interface Child extends Parent { next<U>(value: U): U }\n'),
    Case('recursive-neutral-single', {'noLib': True}, 'interface Array<T> { [index: number]: T }\ninterface SymbolConstructor { readonly iterator: unique symbol }\ndeclare var Symbol: SymbolConstructor;\ninterface YieldResult<T> { done?: false; value: T }\ninterface ReturnResult<R> { done: true; value: R }\ntype Result<T, R = any> = YieldResult<T> | ReturnResult<R>;\ninterface Base<T, R = any, N = any> { next(...[value]: [] | [N]): Result<T, R>; return?(value?: R): Result<T, R>; throw?(error?: any): Result<T, R>; }\ninterface Bridge<T, R = unknown, N = unknown> extends Base<T, R, N> { [Symbol.iterator](): Bridge<T, R, N> }\ninterface Child<T = unknown, R = any, N = any> extends Bridge<T, R, N> { [Symbol.iterator](): Child<T, R, N>; next(...[value]: [] | [N]): Result<T, R>; return(value: R): Result<T, R>; throw(error: any): Result<T, R>; }\n', (), source='export const value = 1;\n'),
    Case('recursive-neutral-single-incompatible-return', {'noLib': True}, 'interface Array<T> { [index: number]: T }\ninterface SymbolConstructor { readonly iterator: unique symbol }\ndeclare var Symbol: SymbolConstructor;\ninterface YieldResult<T> { done?: false; value: T }\ninterface ReturnResult<R> { done: true; value: R }\ntype Result<T, R = any> = YieldResult<T> | ReturnResult<R>;\ninterface Base<T, R = any, N = any> { next(...[value]: [] | [N]): Result<T, R>; return?(value?: R): Result<T, R>; throw?(error?: any): Result<T, R>; }\ninterface Bridge<T, R = unknown, N = unknown> extends Base<T, R, N> { [Symbol.iterator](): Bridge<T, R, N> }\ninterface Child<T = unknown, R = any, N = any> extends Bridge<T, R, N> { [Symbol.iterator](): Child<T, string, N>; next(...[value]: [] | [N]): Result<T, R>; return(value: R): Result<T, R>; throw(error: any): Result<T, R>; }\n', ('2430',), source='export const value = 1;\n'),
    Case('recursive-neutral-single-ordinary-method', {'noLib': True}, 'interface Array<T> { [index: number]: T }\ninterface SymbolConstructor { readonly iterator: unique symbol }\ndeclare var Symbol: SymbolConstructor;\ninterface YieldResult<T> { done?: false; value: T }\ninterface ReturnResult<R> { done: true; value: R }\ntype Result<T, R = any> = YieldResult<T> | ReturnResult<R>;\ninterface Base<T, R = any, N = any> { next(...[value]: [] | [N]): Result<T, R>; return?(value?: R): Result<T, R>; throw?(error?: any): Result<T, R>; }\ninterface Bridge<T, R = unknown, N = unknown> extends Base<T, R, N> { self(): Bridge<T, R, N> }\ninterface Child<T = unknown, R = any, N = any> extends Bridge<T, R, N> { self(): Child<T, R, N>; next(...[value]: [] | [N]): Result<T, R>; return(value: R): Result<T, R>; throw(error: any): Result<T, R>; }\n', (), source='export const value = 1;\n'),
    Case('recursive-neutral-split', {'noLib': True}, 'interface Array<T> { [index: number]: T }\ninterface SymbolConstructor { readonly iterator: unique symbol }\ndeclare var Symbol: SymbolConstructor;\ninterface YieldResult<T> { done?: false; value: T }\ninterface ReturnResult<R> { done: true; value: R }\ntype Result<T, R = any> = YieldResult<T> | ReturnResult<R>;\ninterface Base<T, R = any, N = any> { next(...[value]: [] | [N]): Result<T, R>; return?(value?: R): Result<T, R>; throw?(error?: any): Result<T, R>; }\ninterface Bridge<T, R = unknown, N = unknown> extends Base<T, R, N> { [Symbol.iterator](): Bridge<T, R, N> }\n', (), source='interface Child<T = unknown, R = any, N = any> extends Bridge<T, R, N> { [Symbol.iterator](): Child<T, R, N>; next(...[value]: [] | [N]): Result<T, R>; return(value: R): Result<T, R>; throw(error: any): Result<T, R>; }\n'),
    Case('recursive-neutral-split-incompatible-return', {'noLib': True}, 'interface Array<T> { [index: number]: T }\ninterface SymbolConstructor { readonly iterator: unique symbol }\ndeclare var Symbol: SymbolConstructor;\ninterface YieldResult<T> { done?: false; value: T }\ninterface ReturnResult<R> { done: true; value: R }\ntype Result<T, R = any> = YieldResult<T> | ReturnResult<R>;\ninterface Base<T, R = any, N = any> { next(...[value]: [] | [N]): Result<T, R>; return?(value?: R): Result<T, R>; throw?(error?: any): Result<T, R>; }\ninterface Bridge<T, R = unknown, N = unknown> extends Base<T, R, N> { [Symbol.iterator](): Bridge<T, R, N> }\n', ('2430',), source='interface Child<T = unknown, R = any, N = any> extends Bridge<T, R, N> { [Symbol.iterator](): Child<T, string, N>; next(...[value]: [] | [N]): Result<T, R>; return(value: R): Result<T, R>; throw(error: any): Result<T, R>; }\n'),
    Case('recursive-neutral-split-ordinary-method', {'noLib': True}, 'interface Array<T> { [index: number]: T }\ninterface SymbolConstructor { readonly iterator: unique symbol }\ndeclare var Symbol: SymbolConstructor;\ninterface YieldResult<T> { done?: false; value: T }\ninterface ReturnResult<R> { done: true; value: R }\ntype Result<T, R = any> = YieldResult<T> | ReturnResult<R>;\ninterface Base<T, R = any, N = any> { next(...[value]: [] | [N]): Result<T, R>; return?(value?: R): Result<T, R>; throw?(error?: any): Result<T, R>; }\ninterface Bridge<T, R = unknown, N = unknown> extends Base<T, R, N> { self(): Bridge<T, R, N> }\n', (), source='interface Child<T = unknown, R = any, N = any> extends Bridge<T, R, N> { self(): Child<T, R, N>; next(...[value]: [] | [N]): Result<T, R>; return(value: R): Result<T, R>; throw(error: any): Result<T, R>; }\n'),
    Case('recursive-canonical-single', {'noLib': True}, 'interface Array<T> { [index: number]: T }\ninterface SymbolConstructor { readonly iterator: unique symbol }\ndeclare var Symbol: SymbolConstructor;\ninterface YieldResult<T> { done?: false; value: T }\ninterface ReturnResult<R> { done: true; value: R }\ntype Result<T, R = any> = YieldResult<T> | ReturnResult<R>;\ninterface Iterator<T, R = any, N = any> { next(...[value]: [] | [N]): Result<T, R>; return?(value?: R): Result<T, R>; throw?(error?: any): Result<T, R>; }\ninterface IteratorObject<T, R = unknown, N = unknown> extends Iterator<T, R, N> { [Symbol.iterator](): IteratorObject<T, R, N> }\ninterface Generator<T = unknown, R = any, N = any> extends IteratorObject<T, R, N> { [Symbol.iterator](): Generator<T, R, N>; next(...[value]: [] | [N]): Result<T, R>; return(value: R): Result<T, R>; throw(error: any): Result<T, R>; }\n', (), source='export const value = 1;\n'),
    Case('recursive-canonical-split', {'noLib': True}, 'interface Array<T> { [index: number]: T }\ninterface SymbolConstructor { readonly iterator: unique symbol }\ndeclare var Symbol: SymbolConstructor;\ninterface YieldResult<T> { done?: false; value: T }\ninterface ReturnResult<R> { done: true; value: R }\ntype Result<T, R = any> = YieldResult<T> | ReturnResult<R>;\ninterface Iterator<T, R = any, N = any> { next(...[value]: [] | [N]): Result<T, R>; return?(value?: R): Result<T, R>; throw?(error?: any): Result<T, R>; }\ninterface IteratorObject<T, R = unknown, N = unknown> extends Iterator<T, R, N> { [Symbol.iterator](): IteratorObject<T, R, N> }\n', (), source='interface Generator<T = unknown, R = any, N = any> extends IteratorObject<T, R, N> { [Symbol.iterator](): Generator<T, R, N>; next(...[value]: [] | [N]): Result<T, R>; return(value: R): Result<T, R>; throw(error: any): Result<T, R>; }\n'),
    Case('generic-source-nested-callback', {"noLib": True}, "", (), source='declare const source: <T>(cb: (value: T) => T) => T;\nconst target: (cb: (value: number) => number) => number = source;\n'),
    Case('generic-source-nested-array', {"noLib": True}, "", (), source='interface Array<T> { [index: number]: T }\ndeclare const source: <T>(values: T[]) => T;\nconst target: (values: number[]) => number = source;\n'),
    Case('generic-source-nested-object', {"noLib": True}, "", (), source='declare const source: <T>(value: { item: T }) => T;\nconst target: (value: { item: number }) => number = source;\n'),
    Case('generic-source-nested-callback-incompatible', {"noLib": True}, "", ('2322',), source='declare const source: <T>(cb: (value: T) => T) => string;\nconst target: (cb: (value: number) => number) => number = source;\n'),
    Case('own-global-object-method', {'noLib': True, 'strict': False, 'noImplicitAny': True, 'useUnknownInCatchVariables': True}, '', (), source='interface Object { toString(): string }\ntry {} catch (error) { const text: string = error.toString(); const indexed: string = error["toString"](); }\n'),
    Case('own-global-object-method-result', {'noLib': True, 'strict': False, 'noImplicitAny': True, 'useUnknownInCatchVariables': True}, '', ('2322', '2322'), source='interface Object { toString(): number }\ntry {} catch (error) { const text: string = error.toString(); const indexed: string = error["toString"](); }\n'),
    Case('module-object-method-is-private', {'noLib': True, 'strict': False, 'noImplicitAny': True, 'useUnknownInCatchVariables': True}, '', ('2339', '7053'), source='export {};\ninterface Object { toString(): string }\ntry {} catch (error) { error.toString(); error["toString"](); }\n'),
    Case('module-object-global-augmentation', {'noLib': True, 'strict': False, 'noImplicitAny': True, 'useUnknownInCatchVariables': True}, '', (), source='export {};\ndeclare global { interface Object { toString(): string } }\ntry {} catch (error) { const text: string = error.toString(); const indexed: string = error["toString"](); }\n'),
    Case('heritage-intersection-constraint', {"noLib": True}, "", (), source='interface Parent<T> { next(): T }\ninterface Child<T, S extends T & { x: number }> extends Parent<T> { next(): S }\n'),
    Case('heritage-transitive-intersection-constraint', {"noLib": True}, "", (), source='interface Parent<T> { next(): T }\ninterface Child<T, S extends T, U extends S & { x: number }> extends Parent<T> { next(): U }\n'),
    Case('heritage-unrelated-object-constraint', {"noLib": True}, "", ('2430',), source='interface Parent<T> { next(): T }\ninterface Child<T, S extends { x: number }> extends Parent<T> { next(): S }\n'),
    Case('heritage-union-constraint', {"noLib": True}, "", ('2430',), source='interface Parent<T> { next(): T }\ninterface Child<T, S extends T | { x: number }> extends Parent<T> { next(): S }\n'),
    Case('mapped-method-this-context', {'lib': ['ES5'], 'strict': False, 'noImplicitAny': True, 'strictNullChecks': True}, "", (), source='type Proto<T> = { [K in keyof T]?: T[K] extends (...args: infer A) => infer R ? (...args: A) => R : T[K] } & ThisType<T>;\ninterface Shape { clone(def?: number): this }\ndeclare function build<T>(proto: Proto<T>): void;\nbuild<Shape>({ clone(def) { return this; } });\n', installed=True),
    Case('mapped-method-this-concrete-return', {'lib': ['ES5'], 'strict': False, 'noImplicitAny': True, 'strictNullChecks': True}, "", (), source='type Proto<T> = { [K in keyof T]?: T[K] extends (...args: infer A) => infer R ? (...args: A) => R : T[K] } & ThisType<T>;\ninterface Shape { clone(def?: number): this }\ndeclare function build<T>(proto: Proto<T>): void;\ndeclare const shape: Shape;\nbuild<Shape>({ clone(def) { return shape; } });\n', installed=True),
    Case('mapped-method-this-invalid-return', {'lib': ['ES5'], 'strict': False, 'noImplicitAny': True, 'strictNullChecks': True}, "", ('2322',), source='type Proto<T> = { [K in keyof T]?: T[K] extends (...args: infer A) => infer R ? (...args: A) => R : T[K] } & ThisType<T>;\ninterface Shape { clone(def?: number): this }\ndeclare function build<T>(proto: Proto<T>): void;\nbuild<Shape>({ clone(def) { return "wrong"; } });\n', installed=True),
    Case('recursive-interface-default-result', {"noLib": True}, 'interface Box<T = string> { value: T; create(): Box }\n', (), source='declare const box: Box<number>;\nconst text: string = box.create().value;\n'),
    Case('recursive-interface-default-incompatible', {"noLib": True}, 'interface Box<T = string> { value: T; create(): Box }\n', ('2322',), source='declare const box: Box<number>;\nconst value: number = box.create().value;\n'),
    Case('recursive-interface-dependent-default', {"noLib": True}, 'interface Box<T = string, U = T> { first: T; second: U; create(): Box }\n', (), source='declare const box: Box<number, boolean>;\nconst text: string = box.create().second;\n'),
    Case('recursive-interface-required-argument', {"noLib": True}, 'interface Box<T> { create(): Box }\n', ('2314',), source='export const value = 1;\n'),
    Case('open-receiver-holder-compatible', {"noLib": True}, 'interface Box<T> { value: T; clone(): this }\ninterface Holder<U> { box: Box<U> }\n', (), source='declare const holder: Holder<string>;\nconst value: string = holder.box.clone().value;\n'),
    Case('open-receiver-factory-compatible', {"noLib": True}, 'interface Box<T> { value: T; clone(): this }\ndeclare function make<T>(): Box<T>;\n', (), source='const box = make<string>();\nconst value: string = box.clone().value;\n'),
    Case('open-receiver-nested-compatible', {"noLib": True}, 'interface Box<T> { value: T; clone(): this }\ninterface Holder<U> { box: Box<{ nested: U }> }\n', (), source='declare const holder: Holder<string>;\nconst value: string = holder.box.clone().value.nested;\n'),
    Case('open-receiver-holder-incompatible', {"noLib": True}, 'interface Box<T> { value: T; clone(): this }\ninterface Holder<U> { box: Box<U> }\n', ('2322',), source='declare const holder: Holder<string>;\nconst value: number = holder.box.clone().value;\n'),
    Case('open-receiver-factory-incompatible', {"noLib": True}, 'interface Box<T> { value: T; clone(): this }\ndeclare function make<T>(): Box<T>;\n', ('2322',), source='const box = make<string>();\nconst value: number = box.clone().value;\n'),
    Case('open-receiver-nested-incompatible', {"noLib": True}, 'interface Box<T> { value: T; clone(): this }\ninterface Holder<U> { box: Box<{ nested: U }> }\n', ('2322',), source='declare const holder: Holder<string>;\nconst value: number = holder.box.clone().value.nested;\n'),
    Case('inherited-generic-this', {"noLib": True}, 'interface Box<T> { value: T; clone(): this; factory(): Box<T>; pair(): [this, Box<T>] }\n', (), source='interface Child extends Box<string> { extra: number }\ndeclare const child: Child;\nconst extra: number = child.clone().extra;\n'),
    Case('inherited-explicit-factory', {"noLib": True}, 'interface Box<T> { value: T; clone(): this; factory(): Box<T>; pair(): [this, Box<T>] }\n', ('2339',), source='interface Child extends Box<string> { extra: number }\ndeclare const child: Child;\nconst extra = child.factory().extra;\n'),
    Case('inherited-pair-this', {"noLib": True}, 'interface Box<T> { value: T; clone(): this; factory(): Box<T>; pair(): [this, Box<T>] }\n', (), source='interface Child extends Box<string> { extra: number }\ndeclare const child: Child;\nconst extra: number = child.pair()[0].extra;\n'),
    Case('inherited-pair-explicit-factory', {"noLib": True}, 'interface Box<T> { value: T; clone(): this; factory(): Box<T>; pair(): [this, Box<T>] }\n', ('2339',), source='interface Child extends Box<string> { extra: number }\ndeclare const child: Child;\nconst extra = child.pair()[1].clone().extra;\n'),
    Case('class-inherited-generic-this', {"noLib": True}, '', (), source='class Box<T> { constructor(readonly value: T) {} clone(): this { return this; } }\nclass Child extends Box<string> { extra = 123; }\nconst child = new Child("value");\nconst extra: number = child.clone().extra;\n'),
    Case('native-generic-call-signature-constraints-compare-directionally', {'lib': ['ES5'], 'strict': False}, "", ('2322',), source='interface I2<T> { p: T }\ndeclare var x: <T extends I2<T>>(z: T) => void;\ndeclare var y: <T extends I2<I2<T>>>(z: T) => void;\nx = y;\ny = x;\n', installed=True, diagnostic_file="entry.ts"),
    Case('native-generic-interface-callbacks-preserve-nested-and-separate-receiver-types', {'lib': ['ES5'], 'strict': False, 'strictNullChecks': True, 'strictFunctionTypes': True, 'noImplicitAny': True}, "", ('2322', '2322', '2322'), source='interface Mapper<T> {\n  project<U>(callback: (value: T) => U): U;\n  nested<U>(callback: (value: T) => (suffix: string) => U): U;\n}\ndeclare const text: Mapper<{ label: string }>;\ndeclare const numeric: Mapper<{ label: number }>;\nconst textResult = text.project(value => value.label);\nconst numericResult = numeric.project(value => value.label);\nconst nestedResult = text.nested(value => suffix => value.label + suffix);\nconst goodText: string = textResult;\nconst goodNumeric: number = numericResult;\nconst goodNested: string = nestedResult;\nconst badText: number = textResult;\nconst badNumeric: string = numericResult;\nconst badNested: number = nestedResult;\n', installed=True, diagnostic_file="entry.ts"),
    Case('native-scalar-candidates-precede-contextual-callback-inference', {'lib': ['ES5'], 'strict': False}, "", ('2345',), source='function foo<T, U>(x: T, cb: (a: T) => U, y: U) { return cb(x); }\nfoo(1, <Z>(a: Z) => "", "");\nfoo(1, function (a) { return ""; }, 1);\nfunction constrained<T extends "foo">(f: (x: T) => T) { return f; }\nconstrained((y: "foo" | "bar") => y === "foo" ? y : "foo");\n', installed=True, diagnostic_file="entry.ts"),
    Case('native-generic-rest-inference-prefers-array-union-branch', {'lib': ['ES5'], 'strict': False}, "", (), source='type Maybe<T> = T | undefined;\ndeclare function concatMaybe<T>(...args: (Maybe<T> | Maybe<T>[])[]): T[];\nconst r = concatMaybe([1, 2, 3], 4);\n', installed=True, diagnostic_file="entry.ts"),
    Case('native-discriminated-unions-retain-generic-nullish-truthy-and-intersected-variants', {'lib': ['ES5'], 'strict': False, 'strictNullChecks': True}, "", ('2353', '2339'), source='function excess(x: { a: null; b: string } | { a: string; c: number }) {\n  x = { a: null, b: "foo", c: 4 };\n}\nfunction generic<T>(x: { a: 0; b: string } | { a: T; c: number }) {\n  if (x.a === 0) x.b;\n}\ntype Result<T> = { error?: undefined; value: T } | { error: Error };\nfunction result(x: Result<number>) {\n  if (!x.error) x.value;\n  else x.error.message;\n}\ninterface WithError { error: Error; data: null }\ninterface WithoutError<Data> { error: null; data: Data }\ntype DataCarrier<Data> = WithError | WithoutError<Data>;\nfunction carrier<Data>(x: DataCarrier<Data>) {\n  if (x.error === null) {\n    const data: Data = x.data;\n  } else {\n    const data: null = x.data;\n  }\n}\ntype A = { type: "a"; data: string };\ntype B = { type: "b"; name: string };\ntype C = { type: "c"; other: string };\ntype ABC = A | B | C;\nfunction intersected(problem: ABC & (B | C)) {\n  if (problem.type === "b") problem.name;\n  else problem.other;\n}\n', installed=True, diagnostic_file="entry.ts"),
    Case('native-template-expression-satisfies-matching-generic-template-parameter', {'lib': ['ES5'], 'strict': False, 'strictNullChecks': True}, "", (), source='type Registry = { a: { a1: {} }; b: { b1: {} } };\ntype Keyof<T> = keyof T & string;\ndeclare function f1<Scope extends Keyof<Registry>, Event extends Keyof<Registry[Scope]>>(eventPath: `${Scope}:${Event}`): void;\nfunction f2<Scope extends Keyof<Registry>, Event extends Keyof<Registry[Scope]>>(scope: Scope, event: Event) {\n  f1(`${scope}:${event}`);\n}\n', installed=True, diagnostic_file="entry.ts"),
    Case('native-unannotated-override-may-refine-before-comparing-this-return-base-method', {'lib': ['ES5'], 'strict': False}, "", (), source='class Base {\n  returnThis() { return this; }\n}\nclass Derived extends Base {\n  returnThis() { return super.returnThis(); }\n}\nlet instance = new Derived();\ninstance.returnThis();\n', installed=True, diagnostic_file="entry.ts", exact_output=True),
    Case('native-class-like-expression-heritage-validates-constructor-type-args-and-returns', {'lib': ['ES5'], 'strict': False}, "", ('2508', '2510'), source='interface Base<T, U> { x: T; y: U; }\ninterface BaseConstructor {\n  new (x: string, y: string): Base<string, string>;\n  new <T>(x: T): Base<T, T>;\n  new <T>(x: T, y: T): Base<T, T>;\n  new <T, U>(x: T, y: U): Base<T, U>;\n}\ndeclare function getBase(): BaseConstructor;\nclass D1 extends getBase() {}\nclass D2 extends getBase()<number> {}\nclass D3 extends getBase()<string, number> {}\nclass D4 extends getBase()<string, string, string> {}\ninterface BadBaseConstructor {\n  new (x: string): Base<string, string>;\n  new (x: number): Base<number, number>;\n}\ndeclare function getBadBase(): BadBaseConstructor;\nclass D5 extends getBadBase() {}\n', installed=True, diagnostic_file="entry.ts", exact_output=True),
    Case("native-constrained-parameter-instanceof", {"lib": ["ES5"], "strict": False, "strictNullChecks": True}, "", (), source='class C { }\nfunction f<T extends C>(v: T | string): void {\n  if (v instanceof C) {\n    const x: T = v;\n  }\n}\n', installed=True),
    Case("native-unrelated-parameters-and-instanceof", {'lib': ['ES5'], 'strict': False, 'strictNullChecks': True}, "", ("2322", "2695", "2695", "2695"), source='function unrelated<T1, T2>(x: T1, y: T2) {\n  let result: T1 = (x, y);\n}\nfunction same<T>(x: T, y: T) {\n  let result: T = (x, y);\n}\nfunction constrained<T1, T2 extends T1>(x: T1, y: T2) {\n  let result: T1 = (x, y);\n}\nfunction narrowed<T>(x: T) {\n  if (typeof x === "string") {\n    let result: T = x;\n  }\n}\nfunction indexed<T extends U, U>(values: { [x: number]: T }) {\n  let result: U = values[1];\n}\nclass C { }\nclass D { }\nfunction sibling<T extends C, U extends D>(value: T | U) {\n  if (value instanceof C) {\n    let result: T = value;\n  }\n}\n', installed=True, diagnostic_file="entry.ts", exact_output=True),
    Case('native-annotated-this-override', {'lib': ['ES5'], 'strict': False}, '', (), source='class Base { clone(): this { return this; } } class Child extends Base { clone(): this { return this; } }', installed=True, exact_output=True),
    Case('native-annotated-concrete-override', {'lib': ['ES5'], 'strict': False}, '', ('2416',), source='class Base { clone(): this { return this; } } class Child extends Base { clone(): Child { return this; } }', installed=True),
    Case('native-recursive-generic-class-keyof-receiver', {'lib': ['ES5'], 'strict': False}, '', (), source='declare class STModel<TAttrs extends {} = any, TCreate extends {} = TAttrs> {\n  $add: (propertyKey: string) => void;\n  $set: (propertyKey: keyof this) => void;\n  data: TAttrs;\n  newAttrs: TCreate;\n}\ninterface IBase { id: string }\ntype Attrs<T extends {}> = { [K in keyof T]: T[K] } & IBase;\ntype CreateAttrs<T extends {}> = Partial<Attrs<T>>;\nabstract class BaseModel<MA extends {}> extends STModel<Attrs<MA>, CreateAttrs<MA>> {}\nclass Foo extends BaseModel<Foo> { declare name: string; }\nconst ctor: new () => STModel = Foo;\nvoid ctor;\n', installed=True, exact_output=True),
    Case('native-generic-class-keyof-union-controls', {'lib': ['ES5'], 'strict': False}, '', ('2345',), source='declare class Base<T> { data: T; choose: (key: keyof this | "extra") => void; }\nclass Child extends Base<{ value: number }> { declare name: string; }\ndeclare const child: Child;\nchild.choose("data");\nchild.choose("extra");\nchild.choose("name");\nchild.choose("missing");\n', installed=True),
    Case("native-same-owner-maker-clone-arguments", {"lib": ["ES5"], "strict": False}, 'export declare class Box<T> { value: T; clone(): this; identity(): Box<T>; maker(): Box<number>; otherMaker(): Box<boolean>; }\n', ("2322", "2322", "2322"), source='import { Box } from "./globals";\ndeclare const strings: Box<string>;\nconst numbers = strings.maker();\nconst numberValue: number = numbers.clone().value;\nconst identityValue: number = numbers.identity().value;\nconst booleanValue: boolean = strings.otherMaker().clone().value;\nconst stringValue: string = strings.clone().value;\nconst badNumber: string = numbers.clone().value;\nconst badOriginal: number = strings.clone().value;\nconst badIdentity: string = numbers.identity().value;\n', installed=True),
    Case("native-returned-callable-read-contracts", {"lib": ["ES5"], "strict": True}, 'export interface IssueBase { readonly code?: string; readonly path: PropertyKey[]; readonly message: string; }\nexport interface InvalidType extends IssueBase { readonly code: "invalid_type"; readonly expected: string; }\nexport interface InvalidValue extends IssueBase { readonly code: "invalid_value"; readonly values: string[]; }\nexport type Issue = InvalidType | InvalidValue;\ntype MakePartial<T, K extends keyof T> = Omit<T, K> & Partial<Pick<T, K>>;\ntype Flatten<T> = { [K in keyof T]: T[K] } & {};\ntype InternalIssue<T extends IssueBase = Issue> = T extends any ? RawIssue<T> : never;\ntype RawIssue<T extends IssueBase> = T extends any\n  ? Flatten<MakePartial<T, "message" | "path"> & { readonly input: unknown } & Record<string, unknown>>\n  : never;\nexport interface ErrorMap<T extends IssueBase = Issue> {\n  (issue: InternalIssue<T>): { message: string } | string | undefined | null;\n}\n', ('2322', '2322'), source='import type * as errors from "./globals";\nimport type { ErrorMap } from "./globals";\nexport const qualified: () => errors.ErrorMap = () => (issue) => issue.code;\nexport const direct: () => ErrorMap = () => (issue) => issue.code;\nexport const missingProperty: () => ErrorMap = () => (issue) => issue.missing;\nexport const wrongReturn: () => ErrorMap = () => (issue) => 42;\nfunction localShadow(): void {\n  interface ErrorMap { (value: number): number; }\n  const local: () => ErrorMap = () => (value) => value + 1;\n  void local;\n}\n', installed=True),
    Case("native-returned-homomorphic-read-contracts", {"lib": ["ES5"], "strict": True}, 'import type * as util from "./shared";\ninterface IssueBase { readonly code?: string; readonly path: PropertyKey[]; readonly message: string; }\ninterface NoMatch extends IssueBase { readonly code: "invalid_union"; readonly options?: util.Primitive[]; readonly inclusive?: true; }\ninterface MultipleMatch extends IssueBase { readonly code: "invalid_union"; readonly inclusive: false; readonly matches: number[]; }\ninterface Custom extends IssueBase { readonly code: "custom"; }\ntype Issue = NoMatch | MultipleMatch | Custom;\ntype RawIssue<T extends IssueBase> = T extends any\n  ? util.Flatten<util.MakePartial<T, "message" | "path"> & { readonly input: unknown } & Record<string, unknown>>\n  : never;\nexport type ErrorMap<T extends IssueBase = Issue> = (issue: RawIssue<T>) => string | undefined;\n', ('2322',), source='import type { ErrorMap } from "./globals";\nimport type { Primitive } from "./shared";\nexport const error: () => ErrorMap = () => (issue) => {\n  if (issue.code === "invalid_union" && issue.options && Array.isArray(issue.options) && issue.options.length > 0) {\n    return issue.options.map((value) => {\n      const exact: Primitive = value;\n      const wrong: never = value;\n      void exact; void wrong;\n      return `${value}`;\n    }).join(" | ");\n  }\n  return undefined;\n};\n', installed=True, shared_source='export type Primitive = string | number | symbol | bigint | boolean | null | undefined;\nexport type Omit<T, K extends keyof T> = Pick<T, Exclude<keyof T, K>>;\nexport type InexactPartial<T> = { [P in keyof T]?: T[P] | undefined };\nexport type MakePartial<T, K extends keyof T> = Omit<T, K> & InexactPartial<Pick<T, K>>;\nexport type Identity<T> = T;\nexport type Flatten<T> = Identity<{ [K in keyof T]: T[K] }>;\n'),
)


CASES += (Case('native-indexed-writing-mapped-projection',
               {'lib': ['ES5'], 'strict': True}, '', ('2322', '2322', '2322'),
               source='type S2 = { a: string; b: string };\nfunction concrete<K extends keyof S2>() {\n  let value: S2[K] = "hello";\n}\nfunction arrays<K extends number>() {\n  let mutable: Array<string>[K] = "hello";\n  let readonly: ReadonlyArray<string>[K] = "hello";\n}\nfunction mapped<T, K extends keyof T>() {\n  let once: Partial<Record<keyof T, string>>[K] = "hello";\n  let nested: Partial<Partial<Partial<Record<keyof T, string>>>>[K] = "hello";\n}\nfunction dependent<T extends { [key: string]: number }, P extends keyof T>(text: string) {\n  let value: T[P] = text;\n}\nfunction dictionary<T extends { [key: string]: number }, K extends string>(numberValue: number) {\n  let value: T[K] = numberValue;\n}\ntype Mixed = { a: string; b: number };\nfunction mixed<K extends keyof Mixed>() {\n  let value: Mixed[K] = "hello";\n}\n',
               installed=True, diagnostic_file='entry.ts'),)

CASES += (
    Case('native-call-binder-ownership', {'lib': ['ES5'], 'strict': True}, '',
         ('2322', '2322', '2322'), source='function enclosing<T>(value: T) {\n  const read = (): T => value;\n  const badRead: string = read();\n}\ninterface Capsule { invoke<U>(value: U): U; }\ndeclare function make(): Capsule;\nconst goodCapsule: Capsule = make();\nconst badCapsule: number = make();\nfunction identity<U>(value: U): U { return value; }\nconst goodIdentity: string = identity("ok");\nconst badIdentity: number = identity("bad");\n', installed=True, diagnostic_file='entry.ts'),
    Case('native-inherited-promise-async-iterator',
         {'lib': ['ES5', 'ES2015.Promise', 'ES2018.AsyncIterable'], 'strict': True},
         'interface Box<T> { value: T }', ('2322',),
         source='declare const value: Derived<string>; const good: Promise<Box<string>> = value.next(); const bad: number = value.next();', installed=True, diagnostic_file='entry.ts',
         extra_sources=(('base.d.ts', 'interface Parent<T> { next(): Promise<Box<T>> } interface Base<T> extends Parent<T> {}'), ('own.d.ts', 'interface Derived<T> extends Base<T> { next(): Promise<Box<T>> }'))),
)

CASES += (Case('native-fixed-generic-promise-producer',
               {'lib': ['ES5', 'ES2015.Promise', 'ES2018.AsyncIterable'], 'strict': True},
               'interface Box<T> { value: T }', ('2322',),
               source='declare function produce<T>(): Promise<Box<T>>;\nconst contextual: Promise<Box<string>> = produce();\nconst explicit: Promise<Box<number>> = produce<number>();\nconst bad: number = produce<string>();\n', installed=True, diagnostic_file='entry.ts',
               extra_sources=(('base.d.ts', 'interface Parent<T> { next(): Promise<Box<T>> } interface Base<T> extends Parent<T> {}'), ('own.d.ts', 'interface Derived<T> extends Base<T> { next(): Promise<Box<T>> }'))),)

CASES += (Case('native-phantom-call-binder-ownership',
               {'lib': ['ES5'], 'strict': True}, '', ('2322', '2322'),
               source='interface Capsule { invoke<U>(value: U): U; }\ndeclare function make<T>(): Capsule;\nconst good: Capsule = make();\nconst bad: number = make();\nfunction enclosing<T>(value: T) {\n  const read = <U>(): T => value;\n  const goodRead: T = read();\n  const badRead: string = read();\n}\ndeclare function inferred<T>(): T;\nconst goodInferred: string = inferred();\n',
               installed=True, diagnostic_file='entry.ts'),)

def mapped_modifier_case(name: str, input_type: str, mapping: str, body: str,
                         codes: tuple[str, ...], exact_optional: bool = False) -> Case:
    return Case('native-mapped-modifier-' + name,
                {'lib': ['ES5'], 'strict': True, 'exactOptionalPropertyTypes': exact_optional},
                f'export type Input = {input_type};\nexport type Copy<T> = {mapping};\n', codes,
                source='import type { Copy, Input } from "./globals";\n'
                       'declare const key: symbol; declare let value: Copy<Input>;\n' + body + '\n',
                installed=True, diagnostic_file='entry.ts')


CASES += (
    mapped_modifier_case('readonly-union', '{ readonly code: string } | { code: number }',
                         '{ [P in keyof T]: T[P] }', 'value.code = 1;', ('2540',)),
    mapped_modifier_case('mutable-intersection', '{ readonly code: string } & { code: string }',
                         '{ [P in keyof T]: T[P] }', 'value.code = "ok";', ()),
)
for domain, access in (('string', 'value.missing'), ('number', 'value[42]'), ('symbol', 'value[key]')):
    mutable_input = f'{{ code: number; [index: {domain}]: number }}'
    readonly_input = f'{{ code: number; readonly [index: {domain}]: number }}'
    read_and_write = f'const named: number | null = value.code; const read: number | null = {access}; value.code = 1; {access} = 1;'
    CASES += (
        mapped_modifier_case('inherited-' + domain, readonly_input, '{ [P in keyof T]: T[P] | null }',
                             read_and_write, ('2542',)),
        mapped_modifier_case('readonly-add-' + domain, mutable_input, '{ readonly [P in keyof T]: T[P] | null }',
                             read_and_write, ('2540', '2542')),
        mapped_modifier_case('readonly-remove-' + domain, readonly_input, '{ -readonly [P in keyof T]: T[P] | null }',
                             read_and_write, ()),
        mapped_modifier_case('required-partial-' + domain, mutable_input, 'Required<Partial<T>>',
                             f'const named: number = value.code; const read: number | undefined = {access}; const bad: number = {access};', ('2322',)),
        mapped_modifier_case('required-explicit-undefined-' + domain,
                             f'{{ code: number; [index: {domain}]: number | undefined }}', 'Required<T>',
                             f'const named: number = value.code; const read: number | undefined = {access}; const bad: number = {access};', ('2322',)),
    )
    for exact_optional in (False, True):
        CASES += (mapped_modifier_case('optional-' + domain + ('-exact' if exact_optional else ''),
                                      mutable_input, '{ [P in keyof T]?: T[P] }',
                                      f'const named: number | undefined = value.code; const read: number | undefined = {access}; const bad: number = {access};',
                                      ('2322',), exact_optional),)
    mixed_input = '{ code: number; ' + '; '.join(
        ('readonly ' if key_domain == domain else '') + f'[index: {key_domain}]: number'
        for key_domain in ('string', 'number', 'symbol')) + ' }'
    CASES += (mapped_modifier_case('mixed-' + domain, mixed_input, '{ [P in keyof T]: T[P] | null }',
                                  'value.code = 1; value.missing = 1; value[42] = 1; value[key] = 1;', ('2542',)),)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--home', type=Path, required=True)
    parser.add_argument('--reference', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=False)
    binaries = [('reference', args.reference.resolve()), ('home', args.home.resolve())]
    package = reference_library_package(args.reference)
    provider_files = sorted(path for path in package.rglob('*') if path.is_file())
    provider_hashes = {str(path.relative_to(package)): digest(path) for path in provider_files}
    report = dict(binaries={name: dict(path=str(binary), sha256=digest(binary)) for name, binary in binaries},
                  provider=dict(path=str(package), hashes=provider_hashes), observations=[], comparisons=[], complete=False, passed=False)

    def save_report() -> None:
        # Keep a valid partial report if the enclosing process guard stops us.
        temporary = root / 'report.json.tmp'
        temporary.write_text(json.dumps(report, indent=2) + '\n')
        temporary.replace(root / 'report.json')

    save_report()
    try:
        for case in CASES:
            rows = []
            for engine, binary in binaries:
                directory = root / case.name / engine
                directory.mkdir(parents=True)
                if case.installed:
                    (directory / 'node_modules').mkdir()
                    (directory / 'node_modules/typescript').symlink_to(package, target_is_directory=True)
                (directory / 'globals.d.ts').write_text(('' if case.installed else GLOBALS) + case.declaration)
                (directory / case.source_filename).write_text(case.source)
                (directory / 'shared.ts').write_text(case.shared_source)
                for filename, source in case.extra_sources:
                    (directory / filename).write_text(source)
                input_files = ['globals.d.ts', case.source_filename, *(filename for filename, _ in case.extra_sources)]
                options = dict(noEmit=True, target='ESNext', module='ESNext', types=[], **case.options)
                (directory / 'tsconfig.json').write_text(json.dumps(dict(files=input_files, compilerOptions=options)) + '\n')
                inputs = {str(path.relative_to(directory)): digest(path) for path in directory.rglob('*') if path.is_file() and 'node_modules' not in path.relative_to(directory).parts}
                inputs_or_project = ['-p', 'tsconfig.json'] if case.project else [
                    '--ignoreConfig', '--noEmit', '--target', 'ESNext', '--module', 'ESNext', *input_files,
                ]
                command = [str(binary), *inputs_or_project, '--pretty', 'false', *case.cli]
                timed_out = False
                try:
                    result = _run_process_group(command, cwd=directory, capture_output=True, text=True, timeout=30)
                except subprocess.TimeoutExpired as error:
                    timed_out = True
                    decode = lambda value: value.decode(errors='replace') if isinstance(value, bytes) else value or ''
                    result = subprocess.CompletedProcess(command, None, decode(error.stdout), decode(error.stderr))
                codes = re.findall(r'error TS(\d+):', result.stdout)
                diagnostic_lines = [line for line in result.stdout.splitlines() if 'error TS' in line]
                anchors_valid = all(case.diagnostic_file + '(' in line for line in diagnostic_lines if 'error TS2403:' in line)
                unchanged = inputs == {str(path.relative_to(directory)): digest(path) for path in directory.rglob('*') if path.is_file() and 'node_modules' not in path.relative_to(directory).parts}
                provider_link_valid = not case.installed or (directory / 'node_modules/typescript').resolve() == package
                row = dict(case=case.name, engine=engine, command=command, cwd=str(directory), exit=result.returncode,
                           stdout=result.stdout, stderr=result.stderr, codes=codes, timedOut=timed_out, anchorsValid=anchors_valid,
                           inputHashes=inputs, inputsUnchanged=unchanged, providerLinkUnchanged=provider_link_valid)
                report['observations'].append(row)
                save_report()
                assert unchanged and provider_link_valid, row
                rows.append(row)
            reference, home = rows
            from _ts_exit_contract import compiler_major, no_emit_exit
            _ref_major = compiler_major(args.reference)
            is_cli_option_error = any(code in ('6046', '5023', '5024', '5025') for code in case.codes)
            expected_ref_exit = 1 if is_cli_option_error else no_emit_exit('reference', bool(case.codes), ref_major=_ref_major)
            expected_home_exit = 1 if is_cli_option_error else no_emit_exit('home', bool(case.codes), ref_major=_ref_major)
            reference_valid = reference['exit'] == expected_ref_exit and reference['codes'] == list(case.codes) and reference['stderr'] == '' and reference['anchorsValid']
            report['comparisons'].append(dict(case=case.name, referenceValid=reference_valid,
                                             parity=reference_valid and home['exit'] == expected_home_exit and home['codes'] == reference['codes'] and home['stderr'] == '' and home['anchorsValid'] and (not case.exact_output or home['stdout'] == reference['stdout'])))
            save_report()
        report['binariesUnchanged'] = all(digest(binary) == report['binaries'][name]['sha256'] for name, binary in binaries)
        report['providerUnchanged'] = provider_hashes == {str(path.relative_to(package)): digest(path) for path in sorted(package.rglob('*')) if path.is_file()}
        report['complete'] = True
        report['passed'] = report['binariesUnchanged'] and report['providerUnchanged'] and all(row['parity'] for row in report['comparisons'])
    finally:
        save_report()
        print(json.dumps(dict(passed=report['passed'], comparisons=report['comparisons'])))
    raise SystemExit(0 if report['passed'] else 1)


if __name__ == '__main__':
    main()
