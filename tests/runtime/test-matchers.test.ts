// What failing matchers say, how values are compared, and how mocks behave.
// The expected texts were recorded from Bun.
import { afterAll, describe, expect, mock, spyOn, test } from 'bun:test'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const dir = mkdtempSync(join(tmpdir(), 'home-matchers-'))
afterAll(() => rmSync(dir, { recursive: true, force: true }))
// eslint-disable-next-line no-control-regex
const plain = (text: string) => text.replace(/\x1B\[\d+m/g, '')

function failure(run: () => unknown): string {
  try {
    run()
  }
  catch (error: any) {
    return `${error.name}: ${plain(error.message)}`
  }
  return 'passed'
}
async function rejection(run: () => unknown): Promise<string> {
  try {
    await run()
  }
  catch (error: any) {
    return `${error.name}: ${plain(error.message)}`
  }
  return 'passed'
}

describe('messages', () => {
  const called = mock((value: any) => value)
  called(1)
  called('two')
  const cases: [string, () => unknown, string][] = [
    ['toBe', () => expect(1).toBe(2), 'expect(received).toBe(expected)\n\nExpected: 2\nReceived: 1\n'],
    ['not.toBe', () => expect('a').not.toBe('a'), 'expect(received).not.toBe(expected)\n\nExpected: not "a"\n'],
    ['toBe of an equal object', () => expect({ a: 1 }).toBe({ a: 1 } as any), 'expect(received).toBe(expected)\n\nExpected: {\n  a: 1,\n}\nReceived: serializes to the same string\n'],
    ['toEqual', () => expect({ a: 1, b: [1, 2] }).toEqual({ a: 1, b: [1, 3] }), 'expect(received).toEqual(expected)\n\n  {\n    "a": 1,\n    "b": [\n      1,\n-     3,\n+     2,\n    ],\n  }\n\n- Expected  - 1\n+ Received  + 1\n'],
    ['toBe of long texts', () => expect('a\nb').toBe('a\nc'), 'expect(received).toBe(expected)\n\n  "a\n- c"\n+ b"\n\n- Expected  - 1\n+ Received  + 1\n'],
    ['toHaveLength', () => expect([1]).toHaveLength(2), 'expect(received).toHaveLength(expected)\n\nExpected length: 2\nReceived length: 1\n'],
    ['toContain', () => expect([1]).toContain(2), 'expect(received).toContain(expected)\n\nExpected to contain: 2\nReceived: [ 1 ]\n'],
    ['toMatch', () => expect('abc').toMatch(/z/), 'expect(received).toMatch(expected)\n\nExpected substring or pattern: /z/\nReceived: "abc"\n'],
    ['toBeCloseTo', () => expect(1).toBeCloseTo(1.1), 'expect(received).toBeCloseTo(expected, precision)\n\nExpected: 1.1\nReceived: 1\n\nExpected precision: 2\nExpected difference: < 0.005\nReceived difference: 0.10000000000000009\n'],
    ['toHaveProperty', () => expect({ a: { b: 1 } }).toHaveProperty('a.c'), 'expect(received).toHaveProperty(path)\n\nExpected path: "a.c"\n\nUnable to find property\n'],
    ['toThrow', () => expect(() => { throw new Error('a') }).toThrow('q'), 'expect(received).toThrow(expected)\n\nExpected substring: "q"\nReceived message: "a"\n'],
    ['toThrow a class', () => expect(() => { throw new TypeError('x') }).toThrow(RangeError), 'expect(received).toThrow(expected)\n\nExpected constructor: RangeError\nReceived constructor: TypeError\n\nReceived message: "x"\n'],
    ['toThrow of nothing', () => expect(() => 1).toThrow(), 'expect(received).toThrow()\n\nReceived function did not throw\nReceived value: 1\n'],
    ['toHaveBeenCalledTimes', () => expect(called).toHaveBeenCalledTimes(3), 'expect(received).toHaveBeenCalledTimes(expected)\n\nExpected number of calls: 3\nReceived number of calls: 2\n'],
    ['toHaveBeenLastCalledWith', () => expect(called).toHaveBeenLastCalledWith('one'), 'expect(received).toHaveBeenLastCalledWith(...expected)\n\n  [\n-   "one",\n+   "two",\n  ]\n\n- Expected  - 1\n+ Received  + 1\n'],
    ['an asymmetric matcher', () => expect('a').toEqual(expect.any(Number) as any), 'expect(received).toEqual(expected)\n\nExpected: Any<Number>\nReceived: "a"\n'],
    ['a label', () => expect(1, 'the count').toBe(2), 'the count\n\nExpected: 2\nReceived: 1\n'],
  ]
  for (const [name, run, message] of cases) test(name, () => expect(failure(run)).toBe(`Error: ${message}`))

  test('a missing or wrong argument is a TypeError', () => {
    expect(failure(() => (expect(1) as any).toBe())).toBe('TypeError: toBe() takes 1 argument')
    expect(failure(() => (expect({}) as any).toContainKeys(1))).toBe("TypeError: Expected expected to be a array for 'toContainKeys'.")
  })
})

describe('equality', () => {
  class Point { x = 1 }
  const pairs: [string, any, any, boolean, boolean][] = [
    ['undefined properties', { a: undefined }, {}, true, false],
    ['holes', [, 1], [undefined, 1], true, false],
    ['class instances', new Point(), { x: 1 }, true, false],
    ['NaN', [Number.NaN], [Number.NaN], true, true],
    ['signed zeros', [0], [-0], false, false],
    ['sets of objects', new Set([{ a: 1 }]), new Set([{ a: 1 }]), true, true],
    ['maps with object keys', new Map([[{ a: 1 }, 1]]), new Map([[{ a: 1 }, 1]]), true, true],
    ['errors by message', new Error('a'), new Error('b'), false, false],
    ['errors by cause', new Error('a', { cause: 1 }), new Error('a', { cause: 2 }), false, false],
    ['typed arrays of other types', new Uint8Array([1]), new Int8Array([1]), false, false],
    ['symbol keys', { [Symbol.for('k')]: 1 }, { [Symbol.for('k')]: 2 }, false, false],
    ['URLs', new URL('http://a/b'), new URL('http://a/c'), false, false],
  ]
  for (const [name, a, b, loose, strict] of pairs) {
    test(name, () => {
      expect([failure(() => expect(a).toEqual(b)) === 'passed', failure(() => expect(a).toStrictEqual(b)) === 'passed']).toEqual([loose, strict])
    })
  }

  test('cycles', () => {
    const [a, b]: any[] = [{ n: 1 }, { n: 1 }]
    a.self = a
    b.self = b
    expect(a).toEqual(b)
  })
  test('subsets', () => {
    expect({ a: 1, b: { c: 1, d: 2 } }).toMatchObject({ b: { c: 1 } })
    expect({ a: [1, 2] }).not.toMatchObject({ a: [1] })
    expect({ a: {} }).not.toMatchObject({ a: [] })
    expect({ a: { b: 1, c: 2 } }).not.toEqual(expect.objectContaining({ a: { b: 1 } }))
  })
  test('matchers inside values, negated and settled', async () => {
    expect({ id: 5, tags: ['a', 'b'], at: new Date() }).toEqual({ id: expect.any(Number), tags: expect.arrayContaining(['b']), at: expect.any(Date) })
    expect('abc').toEqual(expect.not.stringContaining('z') as any)
    const settled = Promise.resolve('abc')
    await settled
    expect(settled).toEqual((expect as any).resolvesTo.stringContaining('b'))
  })
})

describe('promises', () => {
  test('what they settle to', async () => {
    await expect(Promise.resolve(1)).resolves.toBe(1)
    await expect(Promise.reject(new Error('no'))).rejects.toThrow('no')
    expect(await rejection(() => expect(Promise.resolve(1)).rejects.toBe(1))).toContain('Expected promise that rejects\nReceived promise that resolved: Promise { <resolved> }\n')
    expect(await rejection(() => (expect(1) as any).resolves.toBe(1))).toBe('Error: expect(received).resolves.toBe(expected)\n\nExpected promise\nReceived: 1\n')
  })
  test('a matcher nobody waits for still fails its test', () => {
    writeFileSync(join(dir, 'unawaited.test.ts'), `import { expect, test } from 'bun:test'
test('forgotten', () => { expect(Promise.resolve(1)).resolves.toBe(2) })
test('next', () => {})
`)
    const { exitCode, stderr } = Bun.spawnSync({ cmd: [process.execPath, 'test', 'unawaited.test.ts'], cwd: dir, env: { ...process.env, NO_COLOR: '1' }, stdout: 'pipe', stderr: 'pipe' })
    expect(stderr.toString()).toContain('Expected: 2\nReceived: 1\n')
    expect(stderr.toString()).toContain(' 1 pass\n 1 fail\n')
    expect(exitCode).toBe(1)
  })
})

describe('expect.extend', () => {
  expect.extend({
    toBeEvenly(received: any, by: number) {
      return { pass: received % by === 0, message: () => `${this.utils.printReceived(received)} by ${by}, ${this.isNot}` }
    },
    async toArrive(received: any) {
      return { pass: received === 1, message: () => 'late' }
    },
  } as any)
  const extended = expect as any
  test('as a matcher', async () => {
    extended(4).toBeEvenly(2)
    extended(5).not.toBeEvenly(2)
    expect(failure(() => extended(5).toBeEvenly(2))).toBe('Error: expect(received).toBeEvenly(by)\n\n5 by 2, false')
    await extended(1).toArrive()
    expect(await rejection(() => extended(2).toArrive())).toContain('late')
  })
  test('inside a value', () => {
    expect({ a: 4 }).toEqual({ a: extended.toBeEvenly(2) })
    expect({ a: 5 }).toEqual({ a: extended.not.toBeEvenly(2) })
  })
})

describe('mocks', () => {
  test('are constructible', () => {
    const Fake: any = mock(function (this: any, a: number) { this.a = a })
    // eslint-disable-next-line no-new
    new Fake(3)
    expect(Fake.mock.calls).toEqual([[3]])
  })
  test('queue single values before the lasting one', () => {
    const fn = mock(() => 'z').mockReturnValueOnce('a').mockImplementationOnce(() => 'b')
    expect([fn(), fn(), fn(), fn()]).toEqual(['a', 'b', 'z', 'z'])
  })
  test('take another implementation for a while', async () => {
    const fn = mock(() => 'a')
    let inside
    fn.withImplementation(() => 'b', () => { inside = fn() })
    expect([inside, fn()]).toEqual(['b', 'a'])
    await fn.withImplementation(() => 'c', async () => { await 1; inside = fn() })
    expect([inside, fn()]).toEqual(['c', 'a'])
  })
  test('spy on values that are not functions', () => {
    const target: any = { size: 5 }
    const spy = spyOn(target, 'size')
    expect(target.size).toBe(5)
    target.size = 7
    expect(spy.mock.calls as any).toEqual([[], [7]])
    spy.mockRestore()
    expect(target).toEqual({ size: 5 })
  })
  test('restore spies only', () => {
    const target = { run: () => 1 }
    spyOn(target, 'run').mockReturnValue(2)
    const fn = mock(() => 4)
    mock.restore()
    expect([target.run(), fn()]).toEqual([1, 4])
  })
})
