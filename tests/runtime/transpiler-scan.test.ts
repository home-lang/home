import { expect, test } from 'bun:test'

const source = `import type { T } from './t'
import d, { a as b } from "./dep"
import * as ns from './ns'
import './side'
const s = "export const fake = 1; import('nope')"
// export const commented = 2
/* import x from 'commentimport' */
export type Ty = 1
export interface I {}
export { a, b as c } from './re'
export * as k from './k'
export * from './star'
export default class Foo {}
const n = 1, { p, q: [r] } = {}
export { n, n as 'str-name' }
export const { x1, y1: z1 } = {}, w1 = 2
export enum E { A }
export async function* gen() {}
const l = await import('./lazy')
const m = require('./req')
b; ns; d; T
`
const statics = ['./dep', './ns', './side', './re', './k', './star'].map(path => ({ kind: 'import-statement', path }))
const lazy = { kind: 'dynamic-import', path: './lazy' }

test('scan reads the program, not its text', () => {
  const transpiler = new Bun.Transpiler({ loader: 'ts' })
  expect(transpiler.scan(source) as unknown).toEqual({
    exports: ['E', 'a', 'c', 'default', 'gen', 'k', 'n', 'str-name', 'w1', 'x1', 'z1'],
    imports: [...statics, lazy],
  })
  expect(transpiler.scanImports(source) as unknown).toEqual([...statics, lazy, { kind: 'require-call', path: './req' }])
  expect(transpiler.scan(new TextEncoder().encode('export const é = 1'))).toEqual({ exports: ['é'], imports: [] })
})

test('scan takes JSX and reports what it cannot read', () => {
  for (const loader of ['tsx', 'jsx'] as const)
    expect(new Bun.Transpiler({ loader }).scan('export const View = () => <a href="x">export const no = 1</a>').exports).toEqual(['View'])
  const transpiler = new Bun.Transpiler({ loader: 'ts' })
  expect(() => transpiler.scan('export const = 1')).toThrow()
  expect(() => transpiler.scan(5 as never)).toThrow("Expected code to be a string or Uint8Array for 'scan'.")
})
