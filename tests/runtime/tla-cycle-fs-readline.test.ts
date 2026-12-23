import { describe, expect, it } from 'bun:test'
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import * as readline from 'node:readline'
import { Readable, Writable } from 'node:stream'
import { pathToFileURL } from 'node:url'

// 1. Multi-tick top-level await before test suite registration
const tlaScratch = mkdtempSync(join(tmpdir(), 'home-tla-cycle-'))
writeFileSync(
  join(tlaScratch, 'loader.ts'),
  `export async function loadDynamic(url: string) {
  await new Promise((r) => setTimeout(r, 10))
  await Promise.resolve()
  const mod = await import(url)
  return mod.default
}
`,
)
writeFileSync(
  join(tlaScratch, 'config.ts'),
  `import { loadDynamic } from './loader'
export const defaultConfig = { title: 'Default', theme: 'light', port: 3000 }
const loaded = await loadDynamic(${JSON.stringify(pathToFileURL(join(tlaScratch, 'user.config.ts')).href)})
export const resolvedConfig = { ...defaultConfig, ...loaded }
`,
)
writeFileSync(
  join(tlaScratch, 'user.config.ts'),
  `import { defaultConfig } from './config'
export default {
  title: defaultConfig.title + ' Override',
  theme: 'dark',
}
`,
)

const configMod = await import(pathToFileURL(join(tlaScratch, 'config.ts')).href)
rmSync(tlaScratch, { recursive: true, force: true })

describe('TLA dynamic-to-static cycle, async test entry, fs errnos, and readline', () => {
  it('settles multi-tick top-level await and resolves TLA dynamic-to-static ancestor cycles', () => {
    expect(configMod.resolvedConfig).toEqual({
      title: 'Default Override',
      theme: 'dark',
      port: 3000,
    })
  })

  it('preserves POSIX errno codes (ENOENT, EACCES, EISDIR) on writeFileSync failures', () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-fs-errno-'))
    try {
      // Missing parent directory -> ENOENT
      let missingCode = ''
      try {
        writeFileSync(join(dir, 'missing-dir', 'file.json'), '{}')
      } catch (err: any) {
        missingCode = err.code
      }
      expect(missingCode).toBe('ENOENT')

      // Directory path -> EISDIR
      let isDirCode = ''
      try {
        writeFileSync(dir, '{}')
      } catch (err: any) {
        isDirCode = err.code
      }
      expect(isDirCode).toBe('EISDIR')

      // Read-only file (non-root) -> EACCES
      if (typeof process.getuid === 'function' && process.getuid() !== 0) {
        const roFile = join(dir, 'readonly.json')
        writeFileSync(roFile, '{"version":"1.0.0"}')
        chmodSync(roFile, 0o444)
        let roCode = ''
        try {
          writeFileSync(roFile, '{"version":"1.0.1"}')
        } catch (err: any) {
          roCode = err.code
        } finally {
          chmodSync(roFile, 0o644)
        }
        expect(roCode).toBe('EACCES')
      }
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('defers readline.moveCursor and clearLine stream callbacks via Writable tick', () => {
    class MockWritable extends Writable {
      public chunks: string[] = []
      _write(chunk: any, _enc: BufferEncoding, cb: (err?: Error | null) => void) {
        this.chunks.push(chunk.toString())
        cb()
      }
    }
    class MockReadable extends Readable {
      _read() {}
    }

    const input = new MockReadable()
    const output = new MockWritable()
    const rl = readline.createInterface({ input, output, prompt: '', tabSize: 1 })
    readline.emitKeypressEvents(input, rl)

    output.write('HIDE')
    readline.moveCursor(output, -1, 0, () => {
      readline.clearLine(output, 1)
    })
    output.write('SHOW')
    rl.close()

    // Synchronously before nextTick, clearLine inside moveCursor callback has not fired yet
    expect(output.chunks).toEqual(['HIDE', '\x1b[1D', 'SHOW'])
  })
})
