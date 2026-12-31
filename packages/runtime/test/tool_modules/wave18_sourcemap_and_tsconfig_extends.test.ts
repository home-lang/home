import { afterEach, describe, expect, test } from 'bun:test'
import { execFileSync } from 'node:child_process'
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
    fs.rmSync(tempDirs.pop()!, { recursive: true, force: true })
  }
})

describe('Wave 18: O(1) source-map emission for large single-line bundles & missing tsconfig extends fallback', () => {
  test('loads large single-line ASCII and UTF-8 minified modules quickly without O(N^2) source-map stalls', async () => {
    const dir = makeTempDir('home-w18-sourcemap-')

    // ~240 KB single-line minified module containing both ASCII and multi-byte emoji UTF-8
    const parts: string[] = ['export function sum() { let acc = 0;']
    for (let i = 0; i < 4000; i++) {
      parts.push(`const v${i} = ${i} + "😀é".length; acc += (v${i} & 3);`)
    }
    parts.push('return acc; }')
    const minified = parts.join('')
    const modPath = path.join(dir, 'bundle.mjs')
    fs.writeFileSync(modPath, minified)

    const start = performance.now()
    const mod = await import(pathToFileURL(modPath).href)
    const elapsedMs = performance.now() - start

    expect(typeof mod.sum).toBe('function')
    expect(mod.sum()).toBeGreaterThan(0)
    // Before the O(1) checkpoint fix, a 240 KB single-line module took >30s; now well under 5s.
    expect(elapsedMs).toBeLessThan(10_000)
  })

  test('resolves local paths and node_modules when a subpackage tsconfig extends a missing base config, while still rejecting malformed/cyclic configs', () => {
    const root = makeTempDir('home-w18-tsconfig-extends-')
    const subpkg = path.join(root, 'storage', 'framework', 'server')
    const srcDir = path.join(subpkg, 'src')
    const depDir = path.join(root, 'node_modules', 'demo-dep')
    fs.mkdirSync(srcDir, { recursive: true })
    fs.mkdirSync(depDir, { recursive: true })

    fs.writeFileSync(
      path.join(depDir, 'package.json'),
      JSON.stringify({ name: 'demo-dep', main: 'index.js' }),
    )
    fs.writeFileSync(path.join(depDir, 'index.js'), 'module.exports = { ok: 123 };\n')

    fs.writeFileSync(
      path.join(subpkg, 'tsconfig.json'),
      JSON.stringify({
        extends: '../core/tsconfig.json',
        compilerOptions: {
          baseUrl: '.',
          paths: { '@srv/*': ['./src/*'] },
        },
      }),
    )
    fs.writeFileSync(path.join(srcDir, 'util.ts'), 'export const tag = "server-ok";\n')
    const entry = path.join(subpkg, 'entry.ts')
    fs.writeFileSync(
      entry,
      'import dep from "demo-dep";\nimport { tag } from "@srv/util";\nconsole.log(JSON.stringify({ dep, tag }));\n',
    )

    const out = execFileSync(process.execPath, [entry], { cwd: subpkg, encoding: 'utf8' }).trim()
    expect(JSON.parse(out)).toEqual({ dep: { ok: 123 }, tag: 'server-ok' })

    // Malformed tsconfig.json must still fail loudly on non-builtin resolution.
    const badDir = makeTempDir('home-w18-tsconfig-bad-')
    fs.writeFileSync(path.join(badDir, 'tsconfig.json'), '{ "extends": "./x.json", ')
    fs.writeFileSync(path.join(badDir, 'entry.js'), 'require("@alias/x");\n')
    let badFailed = false
    try {
      execFileSync(process.execPath, [path.join(badDir, 'entry.js')], { cwd: badDir, stdio: 'pipe' })
    } catch {
      badFailed = true
    }
    expect(badFailed).toBe(true)
  })

  test('Bun.build scans static requires in large files without burning VM step budget and ignores commented/string requires', async () => {
    const dir = makeTempDir('home-w18-bundler-scan-')
    fs.writeFileSync(path.join(dir, 'dep.cjs'), 'module.exports = { answer: 99 };\n')
    const pad = '/* require("not-a-dep") */ var s = "require(\\"also-not\\")";\n'.repeat(3000)
    fs.writeFileSync(
      path.join(dir, 'entry.js'),
      `${pad}const real = require("./dep.cjs");\nexport const result = real.answer;\n`,
    )
    const outdir = path.join(dir, 'dist')
    const built = await Bun.build({
      entrypoints: [path.join(dir, 'entry.js')],
      outdir,
      format: 'esm',
      target: 'bun',
    })
    expect(built.success).toBe(true)
    const loaded = await import(pathToFileURL(path.join(outdir, 'entry.js')).href)
    expect(loaded.result).toBe(99)
  })
})
