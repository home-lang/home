import { afterEach, describe, expect, test } from 'bun:test'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

const tempDirs: string[] = []

function makeTempDir(prefix: string): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix))
  tempDirs.push(dir)
  return dir
}

afterEach(() => {
  while (tempDirs.length > 0) {
    const dir = tempDirs.pop()!
    fs.rmSync(dir, { recursive: true, force: true })
  }
})

describe('Bun.build circular ESM live bindings and function hoisting', () => {
  test('bundles mutually recursive default function exports across ESM and CJS formats', async () => {
    const dir = makeTempDir('home-bundler-cycle-default-')
    fs.writeFileSync(
      path.join(dir, 'value.ts'),
      `import obj from './object.ts'\n` +
      `export default function value(a: any, b: any): (t: number) => any {\n` +
      `  if (typeof b === 'object' && b !== null) return obj(a, b)\n` +
      `  return (t: number) => a + (b - a) * t\n` +
      `}\n`,
    )
    fs.writeFileSync(
      path.join(dir, 'object.ts'),
      `import value from './value.ts'\n` +
      `export default function obj(a: Record<string, any>, b: Record<string, any>): (t: number) => Record<string, any> {\n` +
      `  const interp = value(a.x, b.x)\n` +
      `  return (t: number) => ({ x: interp(t) })\n` +
      `}\n`,
    )
    fs.writeFileSync(
      path.join(dir, 'index.ts'),
      `export { default as interpolate } from './value.ts'\n` +
      `export { default as interpolateObject } from './object.ts'\n`,
    )

    for (const format of ['esm', 'cjs'] as const) {
      const outdir = path.join(dir, `dist-${format}`)
      const built = await Bun.build({
        entrypoints: [path.join(dir, 'index.ts')],
        outdir,
        format,
        target: 'bun',
      })
      expect(built.success).toBe(true)
      const outPath = path.join(outdir, 'index.js')
      const loaded = await import(pathToFileURL(outPath).href)
      expect(loaded.interpolate({ x: 0 }, { x: 100 })(0.42)).toEqual({ x: 42 })
      expect(loaded.interpolateObject({ x: 10 }, { x: 20 })(0.5)).toEqual({ x: 15 })
    }
  })

  test('hoists cyclic exported functions called at top level and through re-export barrels', async () => {
    const dir = makeTempDir('home-bundler-cycle-hoist-')
    fs.writeFileSync(
      path.join(dir, 'a.ts'),
      `import { fromB } from './barrel.ts'\n` +
      `export function fromA() { return 'A' }\n` +
      `export const seenInA = fromB()\n`,
    )
    fs.writeFileSync(
      path.join(dir, 'b.ts'),
      `import { fromA } from './barrel.ts'\n` +
      `export function fromB() { return 'B' }\n` +
      `export const seenInB = fromA()\n`,
    )
    fs.writeFileSync(
      path.join(dir, 'barrel.ts'),
      `export * from './a.ts'\n` +
      `export * from './b.ts'\n`,
    )

    const outdir = path.join(dir, 'dist')
    const built = await Bun.build({
      entrypoints: [path.join(dir, 'barrel.ts')],
      outdir,
      format: 'esm',
      target: 'bun',
    })
    expect(built.success).toBe(true)
    const loaded = await import(pathToFileURL(path.join(outdir, 'barrel.js')).href)
    expect(loaded.seenInA).toBe('B')
    expect(loaded.seenInB).toBe('A')
  })
})
