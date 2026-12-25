import { afterAll, describe, expect, test } from 'bun:test'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'

const root = mkdtempSync(join(tmpdir(), 'home-ts-imports-'))
afterAll(() => rmSync(root, { recursive: true, force: true }))

let projects = 0
function project(files: Record<string, string>): string {
  const directory = join(root, String(projects++))
  for (const [name, content] of Object.entries(files)) {
    mkdirSync(dirname(join(directory, name)), { recursive: true })
    writeFileSync(join(directory, name), content)
  }
  return directory
}
function run(files: Record<string, string>, entry = 'a.ts'): string {
  const { stdout, stderr } = Bun.spawnSync([process.execPath, entry], { cwd: project(files) })
  return stdout.toString() + stderr.toString().split('\n').filter(line => line.includes('rror')).join('\n')
}

describe('TypeScript imports', () => {
  test('are not loaded for their types', () => {
    expect(run({
      'a.ts': `
        import { type A } from './missing-1'
        import { B } from './missing-2'
        import * as c from './missing-3'
        import d from './missing-4'
        import { I } from './missing-5'
        import { e } from './missing-6'
        import type F from './missing-7'
        class C implements I {}
        const value: B | c.T | d<string> = new C() as unknown as A
        function f(x: typeof e.y): F { return x }
        console.log(typeof value, typeof f)`,
    })).toBe('object function\n')
  })

  test('are loaded for a value, wherever it is used', () => {
    expect(run({
      'b.ts': 'export const b = 1, unused = 2; export type T = number; console.log("b")',
      'c.ts': 'export default class {}; console.log("c")',
      'd.ts': 'export enum D { x = 7 }; console.log("d")',
      'e.ts': 'console.log("e")',
      'a.ts': `
        import { b, type T, Missing } from './b'
        import C from './c'
        import { D } from './d'
        import {} from './e'
        class A extends C {}
        const shorthand: T | Missing = { b } as any
        console.log(JSON.stringify(shorthand), D.x, new A() instanceof C)`,
    })).toBe('b\nc\nd\ne\n{"b":1} 7 true\n')
  })

  test('follow the scopes of their names', () => {
    expect(run({
      'b.ts': 'export const x = 1; console.log("b")',
      'a.ts': 'import { x } from "./missing"; function f(x: number) { return x } console.log(f(2))',
    })).toBe('2\n')
    expect(run({
      'b.ts': 'export const x = 1; console.log("b")',
      'a.ts': 'import { x } from "./b"; function f(x: number) { return x } console.log(f(2), x)',
    })).toBe('b\n2 1\n')
  })

  test('of JavaScript files are all loaded', () => {
    expect(run({ 'b.js': 'export const b = 1; console.log("b")', 'a.js': 'import { b } from "./b.js"; console.log("a")' }, 'a.js')).toBe('b\na\n')
  })

  test('and exports of types take no part in a build', async () => {
    const directory = project({
      'a.ts': 'import { type A } from "./missing"; import { B } from "./missing"; import { f } from "./b"; export { type T, f } from "./b"; const x: A | B = 1; console.log(x, f())',
      'b.ts': 'export type T = number; export const f = () => 2',
    })
    const { success, outputs, logs } = await Bun.build({ entrypoints: [join(directory, 'a.ts')] })
    expect(logs).toEqual([])
    expect(success).toBe(true)
    expect(await outputs[0].text()).not.toContain('missing')
  })
})

describe('using', () => {
  const resource = 'const r = (n: any) => ({ n, [Symbol.dispose]() { console.log("-" + n) }, async [Symbol.asyncDispose]() { await 1; console.log("~" + n) } });\n'
  test('disposes of what it declares, last first', () => {
    expect(run({ 'a.ts': `${resource}{ using a = r(1), b = r(2); console.log(a.n + b.n) } console.log("end")` })).toBe('3\n-2\n-1\nend\n')
    expect(run({ 'a.ts': `${resource}function f() { using a = r(1); return a.n } console.log(f())` })).toBe('-1\n1\n')
    expect(run({ 'a.ts': `${resource}try { using a = r(1); throw new Error("x") } catch (e: any) { console.log(e.message) }` })).toBe('-1\nx\n')
    expect(run({ 'a.ts': `${resource}await using a = r(1); { await using b = r(2); console.log(b.n) } console.log("end")` })).toBe('2\n~2\nend\n~1\n')
  })
  test('disposes in every turn of a loop', () => {
    expect(run({ 'a.ts': `${resource}for (using a of [r(1), r(2)]) console.log(a.n)` })).toBe('1\n-1\n2\n-2\n')
    expect(run({ 'a.ts': `${resource}for (using a of [r(1), r(2)]) { const n = a.n; if (n === 1) continue; console.log(n) }` })).toBe('-1\n2\n-2\n')
    expect(run({ 'a.ts': `${resource}for (await using a of [r(1), r(2)]) { console.log(a.n) }` })).toBe('1\n~1\n2\n~2\n')
  })
})

describe('JSX', () => {
  test('finds an imported factory', () => {
    const factory = 'export default { createElement: (...a: any[]) => a }; export const h = (...a: any[]) => a'
    expect(run({ 'f.ts': factory, 'a.tsx': '/** @jsxRuntime classic */\nimport React from "./f"; console.log(JSON.stringify(<a b="1">  x  y </a>))' }, 'a.tsx')).toBe('["a",{"b":"1"},"  x  y "]\n')
    expect(run({ 'f.ts': factory, 'a.tsx': '/** @jsxRuntime classic */\n/** @jsx h */\nimport { h } from "./f"; console.log(JSON.stringify(<a>{1} b</a>))' }, 'a.tsx')).toBe('["a",null,1," b"]\n')
  })
})
