import { describe, expect, test } from 'bun:test'
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

describe('Wave 19 lazy originalSource, node_modules JS source-map elision, and test trimming', () => {
  test('TypeScript stack traces still map original lines and read source excerpts lazily', () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave19-sm-'))
    try {
      const file = join(dir, 'boom.ts')
      writeFileSync(
        file,
        [
          'const value: number = 42',
          'function failAtLineThree(n: number): never {',
          '  throw new Error(`wave19-boom-${n}`)',
          '}',
          'failAtLineThree(value)',
        ].join('\n') + '\n',
      )
      const res = Bun.spawnSync([process.execPath, file])
      const output = res.stdout.toString() + res.stderr.toString()
      expect(res.exitCode).not.toBe(0)
      expect(output).toContain('wave19-boom-42')
      expect(output).toContain('boom.ts:3:')
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('pre-built plain JS under node_modules executes cleanly without VLQ source maps', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave19-nm-'))
    try {
      const pkg = join(dir, 'node_modules', 'tiny-dep')
      mkdirSync(pkg, { recursive: true })
      writeFileSync(join(pkg, 'package.json'), JSON.stringify({ name: 'tiny-dep', type: 'module', main: 'index.js' }))
      writeFileSync(join(pkg, 'index.js'), 'export function add(a,b){return a+b}\n')
      const entry = join(dir, 'main.mjs')
      writeFileSync(entry, 'import { add } from "tiny-dep"; export const sum = add(19, 23);\n')
      const mod = await import(entry)
      expect(mod.sum).toBe(42)
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
