#!/usr/bin/env python3
"""End-to-end parity suite for console.log, Bun.inspect, and util.inspect (#1142)."""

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


def run_home(args: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
    proc = _run_process_group(
        [str(HOME_BIN), *args],
        cwd=str(cwd),
        text=True,
        capture_output=True,
        timeout=30,
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"home {' '.join(args)} failed (rc={proc.returncode})\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc


def assert_eq(actual: object, expected: object, label: str) -> None:
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


PROBE_JS = r"""
import util from 'node:util';

class Foo {
  a = 1;
  get g() { return 2; }
}
class Bar extends Foo {
  b = 3;
}
const circ = { a: 1 };
circ.self = circ;
const circArr = [1];
circArr.push(circArr);
const sparse = [1, , , 4];
const hole1 = [1, , 3];
const symKey = Symbol('k');
const objWithSym = { a: 1, [symKey]: 2 };
const nullProto = Object.assign(Object.create(null), { x: 1 });
const emptyNullProto = Object.create(null);
const getterObj = {};
Object.defineProperty(getterObj, 'g', { get() { return 1; }, enumerable: true });
Object.defineProperty(getterObj, 's', { set(_) {}, enumerable: true });
Object.defineProperty(getterObj, 'gs', { get() { return 2; }, set(_) {}, enumerable: true });
const customObj = { [Symbol.for('nodejs.util.inspect.custom')]() { return 'CUSTOM!'; } };
const longArr = Array.from({ length: 20 }, (_, i) => i);
const longObj = { alpha: 1, beta: 2, gamma: 3, delta: 4, epsilon: 5, zeta: 6, eta: 7, theta: 8 };
const hiddenObj = Object.defineProperty({ a: 1 }, 'h', { value: 2, enumerable: false });

const probes = [
  ['undef', undefined],
  ['nullVal', null],
  ['bool', true],
  ['num', 42],
  ['neg0', -0],
  ['nan', NaN],
  ['inf', Infinity],
  ['bigint', 123n],
  ['sym', Symbol('foo')],
  ['str', 'hello'],
  ['strQuote', "a'b\"c"],
  ['strEsc', 'a\nb\tc\x00d'],
  ['fn', function myFn() {}],
  ['anonFn', () => {}],
  ['asyncFn', async function myAsync() {}],
  ['anonAsync', async () => {}],
  ['genFn', function* myGen() {}],
  ['anonGen', function*() {}],
  ['asyncGen', async function* ag() {}],
  ['cls', Foo],
  ['subCls', Bar],
  ['anonCls', class {}],
  ['inst', new Foo()],
  ['subInst', new Bar()],
  ['nullProto', nullProto],
  ['emptyNullProto', emptyNullProto],
  ['plainObj', { a: 1, b: 'two' }],
  ['emptyObj', {}],
  ['arr', [1, 2, 3]],
  ['emptyArr', []],
  ['hole1', hole1],
  ['sparse', sparse],
  ['arrProp', Object.assign([1, 2], { foo: 'bar' })],
  ['typedArr', new Uint8Array([1, 2, 3])],
  ['bigTyped', new BigInt64Array([1n, -2n])],
  ['buf', Buffer.from([0xde, 0xad, 0xbe, 0xef])],
  ['ab', new ArrayBuffer(4)],
  ['dv', new DataView(new ArrayBuffer(4))],
  ['date', new Date('2024-01-02T03:04:05.000Z')],
  ['badDate', new Date(NaN)],
  ['regex', /abc/gi],
  ['map', new Map([['a', 1], ['b', 2]])],
  ['emptyMap', new Map()],
  ['set', new Set([1, 2, 3])],
  ['emptySet', new Set()],
  ['weakMap', new WeakMap()],
  ['weakSet', new WeakSet()],
  ['promisePending', new Promise(() => {})],
  ['url', new URL('https://example.com/a?b=1')],
  ['usp', new URLSearchParams('a=1&b=2')],
  ['emptyUsp', new URLSearchParams()],
  ['headers', new Headers({ 'x-a': '1', 'content-type': 'text/plain' })],
  ['emptyHeaders', new Headers()],
  ['getters', getterObj],
  ['symKey', objWithSym],
  ['circObj', circ],
  ['circArr', circArr],
  ['custom', customObj],
  ['boxedNum', new Number(7)],
  ['boxedStr', new String('hi')],
  ['boxedBool', new Boolean(false)],
  ['longArr', longArr],
  ['longObj', longObj],
];

const out = { bun: {}, util: {}, opts: {} };
for (const [k, v] of probes) {
  out.bun[k] = Bun.inspect(v);
  out.util[k] = util.inspect(v);
}
out.opts = {
  bunSorted: Bun.inspect({ b: 1, a: 2 }, { sorted: true }),
  bunDepth0: Bun.inspect({ a: { b: 1 } }, { depth: 0 }),
  bunDepth1: Bun.inspect({ a: { b: { c: 1 } } }, { depth: 1 }),
  bunColorsHasAnsi: /\x1b\[/.test(Bun.inspect({ a: 1, b: 'hi' }, { colors: true })),
  bunCustomSym: Bun.inspect.custom === Symbol.for('nodejs.util.inspect.custom'),
  utilSorted: util.inspect({ b: 1, a: 2 }, { sorted: true }),
  utilDepth0: util.inspect({ a: { b: 1 } }, { depth: 0 }),
  utilDepth1: util.inspect({ a: { b: { c: 1 } } }, { depth: 1 }),
  utilFooDepth0: util.inspect({ x: new Foo() }, { depth: 0 }),
  utilShowHidden: util.inspect(hiddenObj, { showHidden: true }),
  utilGetters: util.inspect({ get x() { return 5; } }, { getters: true }),
  utilNumSep: util.inspect(1234567.8901, { numericSeparator: true }),
  utilColors: util.inspect({ a: 1, b: 'hi', c: true, d: null, e: undefined, f: 2n, g: Symbol('s'), h: /r/ }, { colors: true }),
};
process.stdout.write(JSON.stringify(out));
"""


def test_inspect_parity() -> None:
    with tempfile.TemporaryDirectory(prefix="home-inspect-1142-") as td:
        d = Path(td)
        probe_file = d / "probe.mjs"
        probe_file.write_text(PROBE_JS, encoding="utf-8")
        res = run_home(["run", str(probe_file)], d)
        data = json.loads(res.stdout)

        expected_bun = {
            "undef": "undefined",
            "nullVal": "null",
            "bool": "true",
            "num": "42",
            "neg0": "-0",
            "nan": "NaN",
            "inf": "Infinity",
            "bigint": "123n",
            "sym": "Symbol(foo)",
            "str": '"hello"',
            "strQuote": '"a\'b\\"c"',
            "strEsc": '"a\\nb\\tc\\u0000d"',
            "fn": "[Function: myFn]",
            "anonFn": "[Function]",
            "asyncFn": "[AsyncFunction: myAsync]",
            "anonAsync": "[AsyncFunction]",
            "genFn": "[GeneratorFunction: myGen]",
            "anonGen": "[GeneratorFunction]",
            "asyncGen": "[AsyncGeneratorFunction: ag]",
            "cls": "[class Foo]",
            "subCls": "[class Bar extends Foo]",
            "anonCls": "[class (anonymous)]",
            "inst": "Foo {\n  a: 1,\n  g: [Getter],\n}",
            "subInst": "Bar {\n  a: 1,\n  b: 3,\n  g: [Getter],\n}",
            "nullProto": "[Object: null prototype] {\n  x: 1,\n}",
            "emptyNullProto": "[Object: null prototype] {}",
            "plainObj": '{\n  a: 1,\n  b: "two",\n}',
            "emptyObj": "{}",
            "arr": "[ 1, 2, 3 ]",
            "emptyArr": "[]",
            "hole1": "[ 1, empty item, 3 ]",
            "sparse": "[ 1, 2 x empty items, 4 ]",
            "arrProp": '[ 1, 2, foo: "bar" ]',
            "typedArr": "Uint8Array(3) [ 1, 2, 3 ]",
            "bigTyped": "BigInt64Array(2) [ 1n, -2n ]",
            "buf": "<Buffer de ad be ef>",
            "ab": "ArrayBuffer(4) [ 0, 0, 0, 0 ]",
            "dv": "DataView(4) [ 0, 0, 0, 0 ]",
            "date": "2024-01-02T03:04:05.000Z",
            "badDate": "Invalid Date",
            "regex": "/abc/gi",
            "map": 'Map(2) {\n  "a": 1,\n  "b": 2,\n}',
            "emptyMap": "Map {}",
            "set": "Set(3) {\n  1,\n  2,\n  3,\n}",
            "emptySet": "Set {}",
            "weakMap": "WeakMap {}",
            "weakSet": "WeakSet {}",
            "promisePending": "Promise { <pending> }",
            "url": (
                "URL {\n"
                "  href: 'https://example.com/a?b=1',\n"
                "  origin: 'https://example.com',\n"
                "  protocol: 'https:',\n"
                "  username: '',\n"
                "  password: '',\n"
                "  host: 'example.com',\n"
                "  hostname: 'example.com',\n"
                "  port: '',\n"
                "  pathname: '/a',\n"
                "  search: '?b=1',\n"
                "  searchParams: URLSearchParams { 'b' => '1' },\n"
                "  hash: ''\n"
                "}"
            ),
            "usp": 'URLSearchParams {\n  "a": "1",\n  "b": "2",\n}',
            "emptyUsp": "URLSearchParams {}",
            "headers": 'Headers {\n  "content-type": "text/plain",\n  "x-a": "1",\n}',
            "emptyHeaders": "Headers {}",
            "getters": "{\n  g: [Getter],\n  s: [Setter],\n  gs: [Getter/Setter],\n}",
            "symKey": "{\n  a: 1,\n  [Symbol(k)]: 2,\n}",
            "circObj": "{\n  a: 1,\n  self: [Circular],\n}",
            "circArr": "[ 1, [Circular] ]",
            "custom": "CUSTOM!",
            "boxedNum": "[Number: 7]",
            "boxedStr": '"hi"',
            "boxedBool": "[Boolean: false]",
            "longArr": "[\n  0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19\n]",
            "longObj": "{\n  alpha: 1,\n  beta: 2,\n  gamma: 3,\n  delta: 4,\n  epsilon: 5,\n  zeta: 6,\n  eta: 7,\n  theta: 8,\n}",
        }

        expected_util = dict(expected_bun)
        expected_util.update(
            {
                "str": "'hello'",
                "strQuote": "`a'b\"c`",
                "strEsc": "'a\\nb\\tc\\x00d'",
                "anonFn": "[Function (anonymous)]",
                "anonAsync": "[AsyncFunction (anonymous)]",
                "anonGen": "[GeneratorFunction (anonymous)]",
                "inst": "Foo { a: 1 }",
                "subInst": "Bar { a: 1, b: 3 }",
                "nullProto": "[Object: null prototype] { x: 1 }",
                "plainObj": "{ a: 1, b: 'two' }",
                "hole1": "[ 1, <1 empty item>, 3 ]",
                "sparse": "[ 1, <2 empty items>, 4 ]",
                "arrProp": "[ 1, 2, foo: 'bar' ]",
                "ab": "ArrayBuffer { [Uint8Contents]: <00 00 00 00>, [byteLength]: 4 }",
                "dv": "DataView {\n  [byteLength]: 4,\n  [byteOffset]: 0,\n  [buffer]: ArrayBuffer { [Uint8Contents]: <00 00 00 00>, [byteLength]: 4 }\n}",
                "map": "Map(2) { 'a' => 1, 'b' => 2 }",
                "emptyMap": "Map(0) {}",
                "set": "Set(3) { 1, 2, 3 }",
                "emptySet": "Set(0) {}",
                "weakMap": "WeakMap { <items unknown> }",
                "weakSet": "WeakSet { <items unknown> }",
                "usp": "URLSearchParams { 'a' => '1', 'b' => '2' }",
                "headers": "Headers {}",
                "getters": "{ g: [Getter], s: [Setter], gs: [Getter/Setter] }",
                "symKey": "{ a: 1, Symbol(k): 2 }",
                "circObj": "<ref *1> { a: 1, self: [Circular *1] }",
                "circArr": "<ref *1> [ 1, [Circular *1] ]",
                "boxedStr": "[String: 'hi']",
                "longArr": "[\n   0,  1,  2,  3,  4,  5,  6,\n   7,  8,  9, 10, 11, 12, 13,\n  14, 15, 16, 17, 18, 19\n]",
                "longObj": "{\n  alpha: 1,\n  beta: 2,\n  gamma: 3,\n  delta: 4,\n  epsilon: 5,\n  zeta: 6,\n  eta: 7,\n  theta: 8\n}",
            }
        )

        for k, exp in expected_bun.items():
            assert_eq(data["bun"][k], exp, f"Bun.inspect({k})")
        for k, exp in expected_util.items():
            assert_eq(data["util"][k], exp, f"util.inspect({k})")

        opts = data["opts"]
        assert_eq(opts["bunSorted"], "{\n  a: 2,\n  b: 1,\n}", "Bun.inspect sorted")
        assert_eq(opts["bunDepth0"], "{\n  a: [Object ...],\n}", "Bun.inspect depth 0")
        assert_eq(opts["bunDepth1"], "{\n  a: {\n    b: [Object ...],\n  },\n}", "Bun.inspect depth 1")
        assert_eq(opts["bunColorsHasAnsi"], True, "Bun.inspect colors")
        assert_eq(opts["bunCustomSym"], True, "Bun.inspect.custom symbol")
        assert_eq(opts["utilSorted"], "{ a: 2, b: 1 }", "util.inspect sorted")
        assert_eq(opts["utilDepth0"], "{ a: [Object] }", "util.inspect depth 0")
        assert_eq(opts["utilDepth1"], "{ a: { b: [Object] } }", "util.inspect depth 1")
        assert_eq(opts["utilFooDepth0"], "{ x: [Foo] }", "util.inspect class depth 0")
        assert_eq(opts["utilShowHidden"], "{ a: 1, [h]: 2 }", "util.inspect showHidden")
        assert_eq(opts["utilGetters"], "{ x: [Getter: 5] }", "util.inspect getters")
        assert_eq(opts["utilNumSep"], "1_234_567.890_1", "util.inspect numericSeparator")
        assert_eq(
            opts["utilColors"],
            "{\n"
            "  a: \x1b[33m1\x1b[39m,\n"
            "  b: \x1b[32m'hi'\x1b[39m,\n"
            "  c: \x1b[33mtrue\x1b[39m,\n"
            "  d: \x1b[1mnull\x1b[22m,\n"
            "  e: \x1b[90mundefined\x1b[39m,\n"
            "  f: \x1b[33m2n\x1b[39m,\n"
            "  g: \x1b[32mSymbol(s)\x1b[39m,\n"
            "  h: \x1b[32m/\x1b[39m\x1b[33mr\x1b[39m\x1b[32m/\x1b[39m\n"
            "}",
            "util.inspect colors",
        )


def test_console_log_and_methods() -> None:
    with tempfile.TemporaryDirectory(prefix="home-console-1142-") as td:
        d = Path(td)
        script = d / "console.mjs"
        script.write_text(
            "console.log({ a: 1 });\n"
            "console.log([1, 2, 3]);\n"
            "console.log('%s %d %i %f %j %o %O %%', 'hi', 42.9, 42.9, 3.14, { a: 1 }, { b: 2 }, { c: 3 }, 'extra');\n"
            "console.log(10n, Symbol('x'), -0, null, undefined, true);\n"
            "console.log('plain string', { a: 1 });\n"
            "console.group('grp');\n"
            "console.log('inside');\n"
            "console.groupEnd();\n"
            "console.count('c');\n"
            "console.count('c');\n"
            "console.countReset('c');\n"
            "console.count('c');\n"
            "console.assert(false, 'obj %o', { ok: true });\n",
            encoding="utf-8",
        )
        res = run_home(["run", str(script)], d)
        expected_stdout = (
            "{\n  a: 1,\n}\n"
            "[ 1, 2, 3 ]\n"
            'hi 42.9 42 3.14 {"a":1} {\n  b: 2,\n} {\n  c: 3,\n} % extra\n'
            "10n Symbol(x) -0 null undefined true\n"
            "plain string {\n  a: 1,\n}\n"
            "grp\n"
            "  inside\n"
            "c: 1\n"
            "c: 2\n"
            "c: 1\n"
        )
        assert_eq(res.stdout, expected_stdout, "console.log / group / count stdout")
        assert_eq(res.stderr, "Assertion failed: obj {\n  ok: true,\n}\n", "console.assert object inspection stderr")


def test_console_assert_node_oracle() -> None:
    fixture = ROOT / "packages" / "runtime" / "test" / "tool_console_assert_fixture.py"
    script = ROOT / "packages" / "runtime" / "test" / "tool_modules" / "console_assert.cjs"
    proc = _run_process_group(
        ["python3", str(fixture), str(HOME_BIN), str(script)],
        cwd=str(ROOT),
        text=True,
        capture_output=True,
        timeout=60,
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"console_assert oracle failed (rc={proc.returncode})\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )


def main() -> int:
    if not HOME_BIN.exists():
        print(f"error: home binary not found at {HOME_BIN}", file=sys.stderr)
        return 1
    for fn in (test_inspect_parity, test_console_log_and_methods, test_console_assert_node_oracle):
        fn()
        print(f"PASS {fn.__name__}")
    print("All #1142 console, Bun.inspect, and util.inspect suites passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
