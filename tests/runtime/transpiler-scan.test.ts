import { describe, expect, test } from 'bun:test'

const ts = new Bun.Transpiler({ loader: 'ts' })
const paths = (list: { kind: string, path: string }[]) => list.map(({ kind, path }) => `${kind} ${path}`)

describe('scanImports', () => {
  const imports = (code: string, options: any = { loader: 'ts' }) => paths(new Bun.Transpiler(options).scanImports(code))

  test('lists every request in source order', () => {
    expect(imports(`require('a'); import 'b'; const c = await import('c'); import { d } from 'd'; d; require('e'); export * from 'f'; export { g } from 'g'`))
      .toEqual(['require-call a', 'import-statement b', 'dynamic-import c', 'import-statement d', 'require-call e', 'import-statement f', 'import-statement g'])
  })
  test('is not fooled by strings, comments and expressions', () => {
    expect(imports(`const s = "import x from 'no'"; // import 'no'\n/* require('no') */ const r = /import 'no'/; const t = \`import('no')\`; a.require('no'); import.meta.url`)).toEqual([])
  })
  test('finds requests inside functions and blocks', () => {
    expect(imports(`function f() { return import('a') } class B { c() { return require('b') } } if (x) { require('c') } import(\`./d\`)`))
      .toEqual(['dynamic-import a', 'require-call b', 'require-call c', 'dynamic-import ./d'])
  })
  test('leaves types out', () => {
    expect(imports(`import type { A } from 'a'; export type { B } from 'b'; import { type C } from 'c'; import { type D, e } from 'd'; e`)).toEqual(['import-statement d'])
    expect(imports(`import fs = require('fs'); fs.x`)).toEqual(['require-call fs'])
  })
  test('can leave out imports that are not used', () => {
    const code = `import { a } from 'a'; import b from 'b'; import * as c from 'c'; import 'd'; b()`
    expect(imports(code)).toHaveLength(4)
    expect(imports(code, { loader: 'ts', trimUnusedImports: true })).toEqual(['import-statement b', 'import-statement d'])
  })
  test('takes bytes, and another loader', () => {
    expect(paths(new Bun.Transpiler().scanImports(Buffer.from('import "é"')))).toEqual(['import-statement é'])
    expect(() => new Bun.Transpiler().scanImports(5 as any)).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_TYPE' }))
    expect(() => new Bun.Transpiler({ loader: 'css' as any }).scanImports('a {}')).toThrow()
  })
})

describe('scan', () => {
  const exported = (code: string) => ts.scan(code).exports

  test('names every exported value, sorted', () => {
    expect(exported(`export const a = 1, b = 2; export function g() {} export class H {} export default 1; export { a as i }; export type T = 1; export interface I {} export enum E { A }`))
      .toEqual(['E', 'H', 'a', 'b', 'default', 'g', 'i'])
    expect(exported(`export const { a, b: { c }, ...rest } = o, [d, , e = 1, ...f] = p`)).toEqual(['a', 'c', 'd', 'e', 'f', 'rest'])
    expect(exported(`export * as q from 'q'; export { z } from 'z'; export * from 'all'`)).toEqual(['q', 'z'])
  })
  test('leaves out what has no value', () => {
    expect(exported(`export declare const a: number; export namespace N { export const q = 1 } export namespace T { export type z = 1 } export const enum C { A } type U = 1; const v = 1; export { type U, v }`))
      .toEqual(['C', 'N', 'v'])
    expect(exported(`module.exports = { a: 1 }; exports.b = 2`)).toEqual([])
  })
  test('puts static imports first and skips code that cannot run', () => {
    expect(paths(ts.scan(`import 'a'; await import('b'); import 'c'; if (false) { import('no') } require.resolve('d')`).imports))
      .toEqual(['import-statement a', 'import-statement c', 'dynamic-import b', 'require-resolve d'])
  })
  test('reports syntax errors', () => {
    expect(() => ts.scan('let a = ;')).toThrow()
  })
})

describe('transformSync', () => {
  test('removes types and keeps imports', () => {
    const out = ts.transformSync(`import { a } from 'a'; import type { B } from 'b'; export const c: B = a as B`)
    expect(out).toContain('from "a"')
    expect(out).not.toContain('"b"')
    expect(out).toMatch(/export const c = a;\n$/)
  })
  test('replaces defines, but not in strings, keys or members', () => {
    const define = { 'A': '1', 'process.env.NODE_ENV': '"production"' }
    const out = new Bun.Transpiler({ loader: 'js', define }).transformSync('f(A, "A", o.A, process.env.NODE_ENV)')
    expect(out).toContain('f(1, "A", o.A, "production")')
    expect(() => new Bun.Transpiler({ define: { A: 5 as any } })).toThrow('must be a JSON string')
  })
  test('removes unused imports only when asked', () => {
    const code = `import { a, b } from 'x'; import c from 'c'; b()`
    expect(ts.transformSync(code)).toContain('"c"')
    const trimmed = new Bun.Transpiler({ loader: 'ts', trimUnusedImports: true }).transformSync(code)
    expect(trimmed).toContain('import { b } from "x"')
    expect(trimmed).not.toContain('"c"')
  })
  test('takes a loader for one call, and checks it', () => {
    expect(new Bun.Transpiler({ loader: 'js' }).transformSync('let a: 1', 'ts')).toBe('let a;\n')
    expect(() => ts.transformSync('a', 'zz' as any)).toThrow('invalid loader')
    expect(() => new Bun.Transpiler({ loader: 'zz' as any })).toThrow('invalid loader')
    expect(() => ts.transformSync(5 as any)).toThrow(expect.objectContaining({ code: 'ERR_INVALID_ARG_TYPE' }))
    expect(ts.transformSync('')).toBe('')
  })
  test('tells where a syntax error is', () => {
    let error: any
    try { ts.transformSync('ok()\nlet = = 1') }
    catch (thrown) { error = thrown.errors?.[0] ?? thrown }
    expect(error.name).toBe('BuildMessage')
    expect(error.position).toMatchObject({ line: 2, lineText: 'let = = 1', file: 'input.ts' })
  })
  test('lowers JSX as the tsconfig says', () => {
    const jsx = (compilerOptions?: object) => new Bun.Transpiler({ loader: 'tsx', ...(compilerOptions && { tsconfig: { compilerOptions } as any }) }).transformSync('x = <a b="1">t</a>')
    expect(jsx()).toMatch(/jsxDEV/)
    expect(jsx({ jsx: 'react-jsx' })).toMatch(/jsx\w*\("a", \{\s*b: "1",\s*children: "t"\s*\}\)/)
    expect(jsx({ jsx: 'react' })).toMatch(/React\.createElement\("a", \{\s*b: "1"\s*\}, "t"\)/)
    expect(jsx({ jsx: 'react', jsxFactory: 'h' })).toMatch(/\bh\("a"/)
  })
})
