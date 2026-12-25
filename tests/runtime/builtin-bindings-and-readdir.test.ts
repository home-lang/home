import { expect, test } from 'bun:test'
import { mkdirSync, mkdtempSync, readdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import fs, { existsSync } from 'node:fs'
import buffer, { INSPECT_MAX_BYTES } from 'node:buffer'
import { syncBuiltinESMExports } from 'node:module'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

function scratch(run: (dir: string) => void) {
  const dir = mkdtempSync(join(tmpdir(), 'home-bindings-'))
  try { run(dir) }
  finally { rmSync(dir, { recursive: true, force: true }) }
}

test('assigning to a builtin does not rebind its named imports', () => {
  const original = fs.existsSync
  const limit = INSPECT_MAX_BYTES
  try {
    fs.existsSync = (() => 'patched') as unknown as typeof fs.existsSync
    buffer.INSPECT_MAX_BYTES = 1000
    expect(existsSync(import.meta.path)).toBe(true)
    expect(INSPECT_MAX_BYTES).toBe(limit)
    // Node rebinds the imports here; in Bun this does nothing.
    syncBuiltinESMExports()
  }
  finally {
    fs.existsSync = original
    buffer.INSPECT_MAX_BYTES = limit
    syncBuiltinESMExports()
  }
  expect(existsSync(import.meta.path)).toBe(true)
})

test('fs does not export FSWatcher', () => {
  expect('FSWatcher' in fs).toBe(false)
})

test('recursive readdir follows directory symlinks and reports loops', () => {
  scratch((dir) => {
    mkdirSync(join(dir, 'd'))
    writeFileSync(join(dir, 'd', 'f'), '')
    symlinkSync('d', join(dir, 'link'))
    symlinkSync('nowhere', join(dir, 'dangling'))
    symlinkSync('d/f', join(dir, 'file'))
    expect(readdirSync(dir, { recursive: true }).sort()).toEqual(['d', 'd/f', 'dangling', 'file', 'link', 'link/f'])

    symlinkSync('self', join(dir, 'self'))
    for (const withFileTypes of [false, true]) {
      let error: any
      try { readdirSync(dir, { recursive: true, withFileTypes: withFileTypes as true }) }
      catch (caught) { error = caught }
      expect(error).toMatchObject({ code: 'ELOOP', syscall: 'scandir', path: dir })
      expect(error.message).toBe(`ELOOP: too many symbolic links encountered, scandir '${dir}'`)
      expect(error.errno).toBeLessThan(0)
    }
  })
})
