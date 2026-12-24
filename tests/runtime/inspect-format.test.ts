import { describe, expect, test } from 'bun:test'
import { spawnSync } from 'node:child_process'
import util from 'node:util'

// Expected strings were recorded from Bun 1.4.4.

class Point {
  x = 1
}
class Child extends Point {
  get y() {
    return 2
  }

  m() {}
}
class List extends Array {}
function named() {}
const circular: any = { n: 1 }
circular.self = circular

function failure(message: string, props: object = {}, options?: ErrorOptions, Type: any = Error) {
  const error = new Type(message, options)
  Object.assign(error, props)
  // An assigned stack keeps source snippets and machine paths out of the output.
  Object.defineProperty(error, 'stack', { value: `${Type.name}\n    at run (/app/main.js:3:4)`, configurable: true })
  return error
}

function element(type: any, props: any = {}, key: string | null = null) {
  return { $$typeof: Symbol.for('react.element'), type, key, props, ref: null }
}

describe('Bun.inspect', () => {
  const cases: [string, () => unknown, any, string][] = [
    ['undefined and null', () => ([undefined, null]), undefined, '[ undefined, null ]'],
    ['numbers', () => ([1, -0, 1.5, Number.NaN, -Infinity]), undefined, '[ 1, -0, 1.5, NaN, -Infinity ]'],
    ['bigint', () => (12n), undefined, '12n'],
    ['booleans', () => ([true, false]), undefined, '[ true, false ]'],
    ['symbols', () => ([Symbol('a'), Symbol.iterator, Symbol()]), undefined, '[ Symbol(a), Symbol(Symbol.iterator), Symbol() ]'],
    ['string', () => ('a"b'), undefined, '"a\\"b"'],
    ['string escapes', () => ('\n\t\\\x1B\u2028'), undefined, '"\\n\\t\\\\\\u001b\u2028"'],
    ['non-latin1 string', () => ('日本\x1B'), undefined, '"日本\\u001b"'],
    ['string in an object', () => ({ s: 'it\'s' }), undefined, `{
  s: "it's",
}`],
    ['empty object', () => ({}), undefined, '{}'],
    ['object keys', () => ({ a: 1, 'b-c': 2, 3: 4, ünï: 5, [Symbol('k')]: 6 }), undefined, `{
  "3": 4,
  a: 1,
  "b-c": 2,
  "ünï": 5,
  [Symbol(k)]: 6,
}`],
    ['nested object', () => ({ a: 1, b: { c: [1, { d: 2 }] } }), undefined, `{
  a: 1,
  b: {
    c: [ 1, {
        d: 2,
      } ],
  },
}`],
    ['null prototype', () => (Object.assign(Object.create(null), { a: 1 })), undefined, `[Object: null prototype] {
  a: 1,
}`],
    ['class instance', () => (new Point()), undefined, `Point {
  x: 1,
}`],
    ['inherited members', () => (new Child()), undefined, `Child {
  x: 1,
  y: [Getter],
  m: [Function: m],
}`],
    ['accessors', () => ({ get g() { return 1 }, set s(_v) {}, get gs() { return 1 }, set gs(_v) {} }), undefined, `{
  g: [Getter],
  s: [Setter],
  gs: [Getter/Setter],
}`],
    ['toStringTag', () => ({ [Symbol.toStringTag]: 'Tagged', a: 1 }), undefined, `Tagged {
  a: 1,
}`],
    ['circular object', () => (circular), undefined, `{
  n: 1,
  self: [Circular],
}`],
    ['empty array', () => ([]), undefined, '[]'],
    ['array of primitives', () => ([1, 'two', null]), undefined, '[ 1, "two", null ]'],
    ['array of objects', () => ([{ a: 1 }, { b: 2 }]), undefined, `[
  {
    a: 1,
  }, {
    b: 2,
  }
]`],
    ['holes', () => ([, 1, , , 2, ,]), undefined, '[ empty item, 1, 2 x empty items, 2, empty item ]'],
    ['array with extra properties', () => (Object.assign([1], { extra: true })), undefined, '[ 1, extra: true ]'],
    ['array subclass', () => (List.from([1, 2])), undefined, '[ 1, 2 ]'],
    ['long array', () => (Array.from({ length: 120 }, (_, i) => i)), undefined, `[
  0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22,
  23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42,
  43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62,
  63, 64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82,
  83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95, 96, 97, 98, 99,
  ... 20 more items
]`],
    ['array wrapping', () => (Array.from({ length: 5 }, (_, i) => `item number ${i} padded out`)), undefined, `[ "item number 0 padded out", "item number 1 padded out", "item number 2 padded out",
  "item number 3 padded out", "item number 4 padded out"
]`],
    ['functions', () => ([named, () => {}, async function later() {}, function* gen() {}]), undefined, `[
  [Function: named], [Function], [AsyncFunction: later], [GeneratorFunction: gen]
]`],
    ['classes', () => ([Point, Child, class {}]), undefined, `[
  [class Point], [class Child extends Point], [class (anonymous)]
]`],
    ['builtin class', () => ([Map, TypeError]), undefined, `[
  [class Map], [class TypeError extends Error]
]`],
    ['bound function', () => (named.bind(null)), undefined, '[Function: named]'],
    ['map', () => (new Map<any, any>([['a', 1], [{ b: 1 }, [2]]])), undefined, `Map(2) {
  "a": 1,
  {
    b: 1,
  }: [ 2 ],
}`],
    ['set', () => (new Set([1, 'a'])), undefined, `Set(2) {
  1,
  "a",
}`],
    ['empty collections', () => ([new Map(), new Set(), new WeakMap(), new WeakSet()]), undefined, `[
  Map {}, Set {}, WeakMap {}, WeakSet {}
]`],
    ['typed arrays', () => ([new Uint8Array([1, 2]), new Float32Array([1.5]), new BigInt64Array([1n])]), undefined, `[
  Uint8Array(2) [ 1, 2 ], Float32Array(1) [ 1.5 ], BigInt64Array(1) [ 1n ]
]`],
    ['ArrayBuffer and DataView', () => ([new ArrayBuffer(2), new DataView(new ArrayBuffer(1))]), undefined, `[
  ArrayBuffer(2) [ 0, 0 ], DataView(1) [ 0 ]
]`],
    ['Buffer', () => (Buffer.from('ab')), undefined, '<Buffer 61 62>'],
    ['date', () => (new Date(0)), undefined, '1970-01-01T00:00:00.000Z'],
    ['invalid date', () => (new Date(Number.NaN)), undefined, 'Invalid Date'],
    ['regexp', () => (/x/gi), undefined, '/x/gi'],
    ['boxed primitives', () => ([new Number(1), new String('s'), new Boolean(false)]), undefined, '[ [Number: 1], "s", [Boolean: false] ]'],
    ['promises', () => ([Promise.resolve(1), new Promise(() => {})]), undefined, `[
  Promise { <resolved> }, Promise { <pending> }
]`],
    ['proxy', () => (new Proxy({ a: 1 }, { get: () => 2 })), undefined, `{
  a: 1,
}`],
    ['generator object', () => ((function* () {})()), undefined, '{}'],
    ['arguments', () => ((function (..._args: any[]) { return arguments })(1, 2)), undefined, '[ 1, 2 ]'],
    ['depth', () => ({ a: { b: { c: 1 } }, l: [[1]] }), { depth: 1 }, `{
  a: {
    b: [Object ...],
  },
  l: [
    [Array ...]
  ],
}`],
    ['sorted', () => ({ b: 1, a: 2 }), { sorted: true }, `{
  a: 2,
  b: 1,
}`],
    ['compact', () => ({ a: 1, b: [1, { c: 2 }] }), { compact: true }, '{ a: 1, b: [ 1, { c: 2 } ] }'],
    ['colors', () => ({ a: 'x', b: 1, c: null, d: Symbol('q'), 'e-f': [undefined, true] }), { colors: true }, '{\n  \x1b[0ma\x1b[2m:\x1b[0m \x1b[0m\x1b[32m\x1b[0m\x1b[32m"x"\x1b[0m\x1b[0m\x1b[0m\x1b[2m,\x1b[0m\n  \x1b[0mb\x1b[2m:\x1b[0m \x1b[0m\x1b[33m1\x1b[0m\x1b[0m\x1b[2m,\x1b[0m\n  \x1b[0mc\x1b[2m:\x1b[0m \x1b[0m\x1b[33mnull\x1b[0m\x1b[0m\x1b[2m,\x1b[0m\n  \x1b[0md\x1b[2m:\x1b[0m \x1b[0m\x1b[34mSymbol(q)\x1b[0m\x1b[0m\x1b[2m,\x1b[0m\n  \x1b[0m\x1b[32m"e-f"\x1b[0m\x1b[2m:\x1b[0m [ \x1b[0m\x1b[2mundefined\x1b[0m\x1b[0m\x1b[2m,\x1b[0m \x1b[0m\x1b[33mtrue\x1b[0m ]\x1b[0m\x1b[2m,\x1b[0m\n}'],
    ['custom inspector', () => ({ [Bun.inspect.custom]: (depth: number, options: any) => `custom ${depth} ${Object.keys(options)}` }), undefined, 'custom 8 stylize,depth,colors'],
    ['custom inspector returning an object', () => ({ v: { [Bun.inspect.custom]: () => ({ inner: 1 }) } }), undefined, `{
  v: {
    inner: 1,
  },
}`],
    ['Headers', () => (new Headers({ 'x-a': '1', accept: '*' })), undefined, `Headers {
  "accept": "*",
  "x-a": "1",
}`],
    ['URLSearchParams', () => (new URLSearchParams('a=1&b=2&a=3')), undefined, `URLSearchParams {
  "a": [ "1", "3" ],
  "b": "2",
}`],
    ['Response', () => (new Response('hello', { status: 201, headers: { a: 'b' } })), undefined, `Response (5 bytes) {
  ok: true,
  url: "",
  status: 201,
  statusText: "",
  headers: Headers {
    "a": "b",
  },
  redirected: false,
  bodyUsed: false,
  Blob (5 bytes)
}`],
    ['Request', () => (new Request('http://example.com/', { method: 'POST', body: 'abc' })), undefined, `Request (3 bytes) {
  method: "POST",
  url: "http://example.com/",
  headers: Headers {}
  Blob (3 bytes)
}`],
    ['Blob and File', () => ([new Blob(['abc']), new File(['abc'], 'x.txt', { lastModified: 5 })]), undefined, `[
  Blob (3 bytes), File (3 bytes) {
    name: "x.txt",
    lastModified: 5
  }
]`],
    ['URL', () => (new URL('http://a.b/c?d=1')), undefined, `URL {
  href: 'http://a.b/c?d=1',
  origin: 'http://a.b',
  protocol: 'http:',
  username: '',
  password: '',
  host: 'a.b',
  hostname: 'a.b',
  port: '',
  pathname: '/c',
  search: '?d=1',
  searchParams: URLSearchParams { 'd' => '1' },
  hash: ''
}`],
    ['MessageEvent', () => (new MessageEvent('message', { data: { a: 1 } })), undefined, `MessageEvent {
  type: "message",
  data: {
    a: 1,
  },
}`],
    ['FormData', () => ((() => { const form = new FormData(); form.append('a', '1'); form.append('a', '2'); return form })()), undefined, `FormData {
  "a": [ "1", "2" ],
}`],
    ['JSX element', () => (element('div', { id: 'x', n: 1, children: 'text' }, 'k')), undefined, '<div key="k" id="x" n=1>text</div>'],
    ['JSX children', () => (element('ul', { children: [element('li', { children: 'a' }), 'b'] })), undefined, `<ul>
  <li>a</li>
  b
</ul>`],
    ['JSX component', () => (element(Point, { a: { b: 1 } })), undefined, `<Point a={
    b: 1,
  } />`],
    ['error', () => (failure('boom')), undefined, `error: boom
      at run (/app/main.js:3:4)
`],
    ['error properties', () => (failure('boom', { a: 1, longer: 'x', code: 'E_CODE' })), undefined, `error: boom
      a: 1,
 longer: "x",
   code: "E_CODE"

      at run (/app/main.js:3:4)
`],
    ['error subclass', () => (failure('bad', {}, undefined, TypeError)), undefined, `TypeError: bad
      at run (/app/main.js:3:4)
`],
    ['error without a message', () => (failure('')), undefined, `Error: 
      at run (/app/main.js:3:4)
`],
    ['error cause', () => (failure('outer', {}, { cause: failure('inner') })), undefined, `error: outer
      at run (/app/main.js:3:4)

error: inner
      at run (/app/main.js:3:4)
`],
    ['AggregateError', () => (Object.defineProperty(new AggregateError([failure('one'), failure('two')], 'many'), 'stack', { value: '' })), undefined, `error: one
      at run (/app/main.js:3:4)
error: two
      at run (/app/main.js:3:4)
`],
    ['error in an object', () => ({ e: failure('nested') }), undefined, `{
  e: error: nested
      at run (/app/main.js:3:4)
,
}`],
  ]
  for (const [name, value, options, expected] of cases) test(name, () => expect(Bun.inspect(value(), options)).toBe(expected))

  test('rejects a depth that is not a positive integer', () => {
    expect(() => Bun.inspect({}, { depth: -1 })).toThrow('expected depth to be greater than or equal to 0, got -1')
    expect(() => Bun.inspect({}, { depth: 1.5 })).toThrow('expected depth to be an integer, got 1.5')
  })

  test('long typed arrays are cut off', () => {
    expect(Bun.inspect(new Uint8Array(600))).toEndWith(' 0, 0, ... 87 more ]')
  })

  test('does not run getters or proxy traps', () => {
    let calls = 0
    const count = () => ++calls
    Bun.inspect({ get a() { return count() } })
    Bun.inspect(new Proxy({ a: 1 }, { get: count, ownKeys: () => (count(), []) }))
    expect(calls).toBe(0)
  })
})

describe('util.inspect', () => {
  const cases: [string, () => unknown, any, string][] = [
    ['strings', () => (["it's", 'a"b', '\n']), undefined, '[ "it\'s", \'a"b\', \'\\n\' ]'],
    ['numbers', () => ([1, -0, 12n]), undefined, '[ 1, -0, 12n ]'],
    ['object keys', () => ({ a: 1, 'b-c': 2, [Symbol('k')]: 3 }), undefined, '{ a: 1, \'b-c\': 2, Symbol(k): 3 }'],
    ['circular object', () => (circular), undefined, '<ref *1> { n: 1, self: [Circular *1] }'],
    ['class instance', () => (new Point()), undefined, 'Point { x: 1 }'],
    ['null prototype', () => (Object.create(null)), undefined, '[Object: null prototype] {}'],
    ['holes', () => ([, 1]), undefined, '[ <1 empty item>, 1 ]'],
    ['map and set', () => ([new Map([['a', 1]]), new Set([1])]), undefined, '[ Map(1) { \'a\' => 1 }, Set(1) { 1 } ]'],
    ['depth', () => ({ a: { b: { c: { d: 1 } } } }), undefined, '{ a: { b: { c: [Object] } } }'],
    ['depth option', () => ({ a: { b: { c: 1 } } }), { depth: 0 }, '{ a: [Object] }'],
    ['colors', () => ({ a: 'x', b: 1, c: null }), { colors: true }, '{ a: \x1b[32m\'x\'\x1b[39m, b: \x1b[33m1\x1b[39m, c: \x1b[1mnull\x1b[22m }'],
    ['numeric grouping', () => (Array.from({ length: 30 }, (_, i) => i)), undefined, `[
   0,  1,  2,  3,  4,  5,  6,  7,  8,
   9, 10, 11, 12, 13, 14, 15, 16, 17,
  18, 19, 20, 21, 22, 23, 24, 25, 26,
  27, 28, 29
]`],
    ['maxArrayLength', () => ([1, 2, 3]), { maxArrayLength: 1 }, '[ 1, ... 2 more items ]'],
    ['showHidden', () => ([1]), { showHidden: true }, '[ 1, [length]: 1 ]'],
    ['sorted', () => ({ b: 1, a: 2 }), { sorted: true }, '{ a: 2, b: 1 }'],
    ['compact false', () => ({ a: [1] }), { compact: false }, `{
  a: [
    1
  ]
}`],
    ['getters', () => ({ get a() { return { b: 1 } } }), { getters: true }, '{ a: [Getter] { b: 1 } }'],
    ['boxed primitives', () => ([new Number(1), new String('s')]), undefined, '[ [Number: 1], [String: \'s\'] ]'],
    ['promise', () => (Promise.resolve(1)), undefined, 'Promise { 1 }'],
    ['proxy', () => (new Proxy({ a: 1 }, {})), { showProxy: true }, 'Proxy [ { a: 1 }, {} ]'],
    ['ArrayBuffer', () => (new ArrayBuffer(3)), undefined, 'ArrayBuffer { [Uint8Contents]: <00 00 00>, [byteLength]: 3 }'],
    ['typed array', () => (new Uint8Array([1, 2])), undefined, 'Uint8Array(2) [ 1, 2 ]'],
    ['functions and classes', () => ([named, () => {}, Point, Child]), undefined, `[
  [Function: named],
  [Function (anonymous)],
  [class Point],
  [class Child extends Point]
]`],
    ['multi-line strings', () => ({ a: 'x'.repeat(40) + '\n' + 'y'.repeat(60) }), undefined, `{
  a: 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n' +
    'yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy'
}`],
    ['custom inspector', () => ({ [util.inspect.custom]: (depth: number) => `depth ${depth}` }), undefined, 'depth 2'],
  ]
  for (const [name, value, options, expected] of cases) test(name, () => expect(util.inspect(value(), options)).toBe(expected))
})

describe('util.format', () => {
  const cases: [unknown[], string][] = [
    [['%s is %d and %i', 'x', 4.5, '42.9'], 'x is 4.5 and 42'],
    [['%f %j %%', '1.5', { a: 1 }], '1.5 {"a":1} %'],
    [['%o %O', [1], { a: { b: 1 } }], '[ 1, [length]: 1 ] { a: { b: 1 } }'],
    [['%c styled', 'color: red'], ' styled'],
    [['%s', Symbol('a')], 'Symbol(a)'],
    [['%d', 5n], '5n'],
    [['%s', { a: 1 }], '{ a: 1 }'],
    [['a', 'b', { c: 'd' }], 'a b { c: \'d\' }'],
    [['%s'], '%s'],
    [[1, 'x', -0], '1 x -0'],
    [['%x %s', 1], '%x 1'],
  ]
  for (const [args, expected] of cases) test(expected, () => expect(util.format(...args)).toBe(expected))

  test('formatWithOptions', () => {
    expect(util.formatWithOptions({ colors: true }, '%s %O', 'a', { b: 1 })).toBe('a { b: \x1b[33m1\x1b[39m }')
  })

  test('stripVTControlCharacters', () => {
    expect(util.stripVTControlCharacters('\x1B[31mred\x1B[39m')).toBe('red')
  })
})

describe('Bun.inspect.table', () => {
  const cases: [any[], string][] = [
    [[[{ a: 1, b: 'x' }, { a: 2, c: [1] }]], `┌───┬───┬───┬───────┐
│   │ a │ b │ c     │
├───┼───┼───┼───────┤
│ 0 │ 1 │ x │       │
│ 1 │ 2 │   │ [ 1 ] │
└───┴───┴───┴───────┘
`],
    [[[1, 'a', null]], `┌───┬────────┐
│   │ Values │
├───┼────────┤
│ 0 │ 1      │
│ 1 │ a      │
│ 2 │ null   │
└───┴────────┘
`],
    [[new Map<string, any>([['k', { a: 1 }], ['j', 's']])], `┌───┬─────┬──────────┐
│   │ Key │ Values   │
├───┼─────┼──────────┤
│ 0 │ k   │ { a: 1 } │
│ 1 │ j   │ s        │
└───┴─────┴──────────┘
`],
    [[{ r1: { a: 1 }, r2: 5 }], `┌────┬───┬────────┐
│    │ a │ Values │
├────┼───┼────────┤
│ r1 │ 1 │        │
│ r2 │   │ 5      │
└────┴───┴────────┘
`],
    [[[{ a: 1, b: 2 }], ['b', 'zz']], `┌───┬───┬────┐
│   │ b │ zz │
├───┼───┼────┤
│ 0 │ 2 │    │
└───┴───┴────┘
`],
    [[[{ 日本: '字' }]], `┌───┬──────┐
│   │ 日本 │
├───┼──────┤
│ 0 │ 字   │
└───┴──────┘
`],
    [[[]], `┌───┐
│   │
├───┤
└───┘
`],
    [['not a table'], ''],
    [[[{ a: 1 }], { colors: true }], '┌───┬───┐\n│ \x1b[0m\x1b[1m \x1b[0m │ \x1b[0m\x1b[1ma\x1b[0m │\n├───┼───┤\n│ 0 │ \x1b[0m\x1b[33m1\x1b[0m │\n└───┴───┘\n'],
  ]
  for (const [args, expected] of cases) test(Bun.inspect(args[0], { compact: true }), () => expect((Bun.inspect as any).table(...args)).toBe(expected))
})

describe('console', () => {
  function run(code: string) {
    const env = { ...process.env, NO_COLOR: '1' } as Record<string, string | undefined>
    delete env.FORCE_COLOR
    const { stdout, stderr, status } = spawnSync(process.execPath, ['-e', code], { encoding: 'utf8', env, timeout: 30_000 })
    return { stdout, stderr, status }
  }

  const cases: [string, string, string, string][] = [
    ['values', 'console.log(\'s\', 1, -0, null, undefined, true, 5n, Symbol(\'q\'), [\'s\'], { a: 1 })', `s 1 -0 null undefined true 5n Symbol(q) [ "s" ] {
  a: 1,
}
`, ''],
    ['no arguments', 'console.log(); console.info(); console.debug()', `


`, ''],
    ['depth', 'console.log({ a: { b: { c: { d: 1 } } } })', `{
  a: {
    b: {
      c: [Object ...],
    },
  },
}
`, ''],
    ['format specifiers', 'console.log(\'%s is %d and %o %j\', \'x\', 4, { a: 1 }, { b: 2 }); console.log(\'%i %f %c.\', 1.9, \'1.5\', \'css\'); console.log(\'100%\', 1); console.log(\'%s\'); console.log(\'%% %s\', \'x\')', `x is 4 and {
  a: 1,
} {"b":2}
1 1.5 .
100% 1
%s
% x
`, ''],
    ['strings and boxed strings', 'console.log(\'a\\nb\'); console.log(new String(\'b\'))', `a
b
[String: "b"]
`, ''],
    ['error level goes to stderr', 'console.error(\'e\', { a: 1 }); console.warn(\'w\')', '', `e {
  a: 1,
}
w
`],
    ['error with a stack', 'const e = new Error(\'m\'); e.stack = \'Error\\n    at f (/x.js:1:2)\'; console.log(e); console.error(e); console.warn(e)', `error: m
      at f (/x.js:1:2)

`, `error: m
      at f (/x.js:1:2)

warn: m
      at f (/x.js:1:2)

`],
    ['group', 'console.group(\'A\'); console.log({ a: 1 }); console.group(); console.log(\'deep\'); console.groupEnd(); console.groupEnd(); console.groupEnd(); console.log(\'out\')', `A
  {
    a: 1,
  }
    deep
out
`, ''],
    ['count', 'console.count(); console.count(\'x\'); console.count(\'x\'); console.countReset(\'x\'); console.count(\'x\')', `default: 1
x: 1
x: 2
x: 1
`, ''],
    ['assert', 'console.assert(true, \'no\'); console.assert(false); console.assert(false, \'x %s\', \'y\', { a: 1 })', '', `Assertion failed
x y {
  a: 1,
}
`],
    ['dir', 'console.dir({ a: { b: { c: { d: 1 } } } }, { depth: 0 }); console.dir({ a: { b: { c: { d: 1 } } } }, { depth: null }); console.dir(\'%s\', 1)', `{
  a: [Object ...],
}
{
  a: {
    b: {
      c: {
        d: 1,
      },
    },
  },
}
%s
`, ''],
    ['table', 'console.table([{ a: 1, b: { c: 1 } }, { a: 3 }]); console.table([{ a: 1, b: 2 }], [\'b\']); console.table(5)', `┌───┬───┬──────────┐
│   │ a │ b        │
├───┼───┼──────────┤
│ 0 │ 1 │ { c: 1 } │
│ 1 │ 3 │          │
└───┴───┴──────────┘
┌───┬───┐
│   │ b │
├───┼───┤
│ 0 │ 2 │
└───┴───┘
5
`, ''],
    ['write', 'console.log(console.write(\'a\', \'é\\n\'))', `aé
4
`, ''],
    ['timers ignore unknown labels', 'console.timeEnd(\'nope\'); console.timeLog(\'nope\')', '', ''],
    ['nested logging keeps the order', 'console.log(\'a\', { get [Symbol.for(\'nodejs.util.inspect.custom\')]() { console.log(\'inner\'); return () => \'b\' } })', `a inner
b
`, ''],
  ]
  for (const [name, code, stdout, stderr] of cases) test(name, () => expect(run(code)).toEqual({ stdout, stderr, status: 0 }))

  test('time, timeLog and timeEnd', () => {
    const { stdout, stderr } = run("console.time('t'); console.timeLog('t', 'x', { a: 1 }); console.timeEnd('t'); console.timeEnd('t')")
    expect(stdout).toBe('')
    expect(stderr.replace(/\[\d+\.\d\dm?s\]/g, '[T]')).toBe('[T] t x {\n  a: 1,\n}\n[T] t\n')
  })

  test('works after builtins are replaced', () => {
    const { stdout, status } = run("Array.prototype.push = String.prototype.slice = Object.keys = JSON.stringify = null; console.log({ a: [1, 'x'] })")
    expect(stdout).toBe('{\n  a: [ 1, "x" ],\n}\n')
    expect(status).toBe(0)
  })
})
