import { describe, expect, spyOn, test } from 'bun:test'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

describe('Wave 16 bun:test fixes: spyOn re-install, toMatchInlineSnapshot, parent bunfig preloads', () => {
  test('spyOn cleanly replaces a spy after external property overwrite without clobbering on stale restore', () => {
    const calls: string[] = []
    const orig = (msg: string) => `orig:${msg}`
    const target = { log: orig }

    const first = spyOn(target, 'log').mockImplementation((msg: string) => {
      calls.push(`first:${msg}`)
      return 'first'
    })
    expect(target.log('a')).toBe('first')

    // Simulate afterEach restoring directly without calling first.mockRestore()
    target.log = orig
    expect(target.log('b')).toBe('orig:b')

    const second = spyOn(target, 'log').mockImplementation((msg: string) => {
      calls.push(`second:${msg}`)
      return 'second'
    })
    expect(target.log('c')).toBe('second')

    // Stale restore on `first` must not disturb `second`
    first.mockRestore()
    expect(target.log('d')).toBe('second')

    second.mockRestore()
    expect(target.log).toBe(orig)
    expect(calls).toEqual(['first:a', 'second:c', 'second:d'])
  })

  test('toMatchInlineSnapshot formats objects and arrays with sorted keys and indentation', () => {
    const rows = [
      { timestampStart: 0, timestampEnd: 10, noStart: 0, noEnd: 1, title: '[start]' },
      { timestampStart: 10, timestampEnd: 610, noStart: 1, noEnd: 5 },
    ]
    expect(rows).toMatchInlineSnapshot(`
      [
        {
          "noEnd": 1,
          "noStart": 0,
          "timestampEnd": 10,
          "timestampStart": 0,
          "title": "[start]",
        },
        {
          "noEnd": 5,
          "noStart": 1,
          "timestampEnd": 610,
          "timestampStart": 10,
        },
      ]
    `)
  })

  test('bun test resolves ESM-only and parent-directory bunfig.toml preloads', () => {
    const root = mkdtempSync(join(tmpdir(), 'home-wave16-bunfig-'))
    try {
      const pkgDir = join(root, 'packages', 'sub')
      const depDir = join(root, 'node_modules', 'fake-dom-preload')
      mkdirSync(pkgDir, { recursive: true })
      mkdirSync(depDir, { recursive: true })
      writeFileSync(join(depDir, 'package.json'), JSON.stringify({
        name: 'fake-dom-preload',
        type: 'module',
        exports: { '.': { import: './index.mjs' } },
      }))
      writeFileSync(join(depDir, 'index.mjs'), 'globalThis.__esmPreloadRan = true;\n')
      writeFileSync(join(root, 'root-setup.ts'), '(globalThis as any).__rootPreloadRan = true;\n')
      writeFileSync(join(root, 'bunfig.toml'), '[test]\npreload = ["./root-setup.ts"]\n')
      writeFileSync(join(pkgDir, 'parent.test.ts'), `
        import { expect, test } from 'bun:test'
        test('parent bunfig preload ran', () => {
          expect((globalThis as any).__rootPreloadRan).toBe(true)
        })
      `)

      const r1 = Bun.spawnSync([process.execPath, 'test', 'parent.test.ts'], { cwd: pkgDir, stdout: 'pipe', stderr: 'pipe' })
      expect(r1.exitCode, new TextDecoder().decode(r1.stderr)).toBe(0)

      // Now add local bunfig.toml pointing at ESM-only package in hoisted root node_modules
      writeFileSync(join(pkgDir, 'bunfig.toml'), '[test]\npreload = ["fake-dom-preload"]\n')
      writeFileSync(join(pkgDir, 'esm.test.ts'), `
        import { expect, test } from 'bun:test'
        test('esm bunfig preload ran', () => {
          expect((globalThis as any).__esmPreloadRan).toBe(true)
        })
      `)
      const r2 = Bun.spawnSync([process.execPath, 'test', 'esm.test.ts'], { cwd: pkgDir, stdout: 'pipe', stderr: 'pipe' })
      expect(r2.exitCode, new TextDecoder().decode(r2.stderr)).toBe(0)
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  })
})
