import { describe, expect, test } from 'bun:test'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

describe('Wave 15 runtime fixes: top-level --preload/-r and file:// mock.module', () => {
  test('top-level --preload, -r, --require, and run --preload execute ESM preloads with import.meta.resolve() mock.module', () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave15-preload-'))
    try {
      const targetPath = join(dir, 'dep.ts')
      const preloadPath = join(dir, 'preload.ts')
      const scriptPath = join(dir, 'entry.ts')

      writeFileSync(
        targetPath,
        `export function greet() { return 'real' }\n`,
      )
      writeFileSync(
        preloadPath,
        `import { mock } from 'bun:test'
         ;(globalThis as any).__preloaded = true
         mock.module(import.meta.resolve('./dep.ts'), () => ({
           greet: () => 'mocked-by-preload',
         }))
        `,
      )
      writeFileSync(
        scriptPath,
        `import { greet } from './dep.ts'
         console.log(JSON.stringify({
           preloaded: Boolean((globalThis as any).__preloaded),
           value: greet(),
           arg: process.argv[2] || '',
         }))
        `,
      )

      const forms = [
        [process.execPath, '--preload', preloadPath, scriptPath, 'arg1'],
        [process.execPath, `--preload=${preloadPath}`, scriptPath, 'arg2'],
        [process.execPath, '-r', preloadPath, scriptPath, 'arg3'],
        [process.execPath, '--require', preloadPath, scriptPath, 'arg4'],
        [process.execPath, 'run', '--preload', preloadPath, scriptPath, 'arg5'],
      ]

      for (const [idx, cmd] of forms.entries()) {
        const res = Bun.spawnSync(cmd, { cwd: dir, stdout: 'pipe', stderr: 'pipe' })
        const stderr = new TextDecoder().decode(res.stderr)
        const stdout = new TextDecoder().decode(res.stdout).trim()
        expect(res.exitCode, `cmd=${cmd.join(' ')} stderr=${stderr}`).toBe(0)
        expect(JSON.parse(stdout)).toEqual({
          preloaded: true,
          value: 'mocked-by-preload',
          arg: `arg${idx + 1}`,
        })
      }
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
