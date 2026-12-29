import { describe, expect, it, jest } from 'bun:test'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

describe('Wave 20: test runner timers, process isolation, path filters, and lazy Bun.build', () => {
  it('invokeWithTimeout uses real timers when a test monkey-patches globalThis.setTimeout', async () => {
    const delays: number[] = []
    const original = globalThis.setTimeout
    globalThis.setTimeout = ((fn: (...a: any[]) => void, delay?: number, ...rest: any[]) => {
      const ms = delay ?? 0
      delays.push(ms)
      if (ms >= 60000)
        return (original as any)(fn, ms, ...rest)
      queueMicrotask(() => fn())
      return 0
    }) as unknown as typeof globalThis.setTimeout

    try {
      let ticks = 0
      for (let i = 0; i < 3; i++) {
        await new Promise<void>(resolve => {
          globalThis.setTimeout(() => {
            ticks++
            resolve()
          }, 500 * (i + 1))
        })
      }
      expect(ticks).toBe(3)
      // Runner's 10000ms test timeout guard must NOT fire via or pollute the patched setTimeout.
      expect(delays).toEqual([500, 1000, 1500])
    } finally {
      globalThis.setTimeout = original
    }
  }, 10000)

  it('invokeWithTimeout uses real timers when jest.useFakeTimers advances past test timeout', async () => {
    jest.useFakeTimers()
    try {
      let fired = false
      setTimeout(() => { fired = true }, 30000)
      jest.advanceTimersByTime(60000)
      await Promise.resolve()
      expect(fired).toBe(true)
    } finally {
      jest.useRealTimers()
    }
  }, 10000)

  it('isolates multi-file home test runs across processes and preserves --outcome-file and --bail', () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave20-iso-'))
    const outcomeFile = join(dir, 'outcomes.jsonl')
    try {
      writeFileSync(
        join(dir, '01-mutate.test.ts'),
        `import { it, expect } from 'bun:test';
         import { tmpdir } from 'node:os';
         it('mutates env and cwd', () => {
           process.env.WAVE20_LEAK_MARKER = 'leaked';
           process.chdir(tmpdir());
           expect(process.env.WAVE20_LEAK_MARKER).toBe('leaked');
         });\n`,
      )
      writeFileSync(
        join(dir, '02-clean.test.ts'),
        `import { it, expect } from 'bun:test';
         it('starts with clean env and cwd', () => {
           expect(process.env.WAVE20_LEAK_MARKER).toBeUndefined();
           expect(process.cwd()).toContain('home-wave20-iso-');
         });\n`,
      )

      const res = spawnSync(process.execPath, ['test', '--outcome-file', outcomeFile, dir], {
        cwd: dir,
        encoding: 'utf8',
      })
      expect(res.status).toBe(0)
      const lines = readFileSync(outcomeFile, 'utf8').trim().split('\n').map(l => JSON.parse(l))
      expect(lines.length).toBe(2)
      expect(lines[0].pass).toBe(1)
      expect(lines[1].pass).toBe(1)

      // Verify --bail stops after first failing file
      writeFileSync(
        join(dir, '00-fail.test.ts'),
        `import { it, expect } from 'bun:test';
         it('fails', () => { expect(1).toBe(2); });\n`,
      )
      const bailOutcome = join(dir, 'bail.jsonl')
      const bailRes = spawnSync(process.execPath, ['test', '--bail', '--outcome-file', bailOutcome, dir], {
        cwd: dir,
        encoding: 'utf8',
      })
      expect(bailRes.status).toBe(1)
      const bailLines = readFileSync(bailOutcome, 'utf8').trim().split('\n').map(l => JSON.parse(l))
      expect(bailLines.length).toBe(1)
      expect(bailLines[0].fail).toBe(1)
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('supports substring path filters in home test and fails cleanly when unmatched', () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-wave20-filter-'))
    try {
      writeFileSync(join(dir, 'alpha.test.ts'), `import { it, expect } from 'bun:test'; it('a', () => expect(1).toBe(1));\n`)
      writeFileSync(join(dir, 'beta.test.ts'), `import { it, expect } from 'bun:test'; it('b', () => expect(1).toBe(2));\n`)

      // Substring filter 'alpha' runs only alpha.test.ts (skipping failing beta.test.ts)
      const matched = spawnSync(process.execPath, ['test', 'alpha'], { cwd: dir, encoding: 'utf8' })
      expect(matched.status).toBe(0)
      expect(matched.stdout).toContain('alpha.test.ts')
      expect(matched.stdout).not.toContain('beta.test.ts')

      // Unmatched filter fails cleanly without booting JS Cannot find module
      const unmatched = spawnSync(process.execPath, ['test', './nonexistent-tests'], { cwd: dir, encoding: 'utf8' })
      expect(unmatched.status).toBe(1)
      expect(unmatched.stderr).not.toContain('Cannot find module')

      // --pass-with-no-tests exits 0 for unmatched filter
      const passEmpty = spawnSync(process.execPath, ['test', '--pass-with-no-tests', './nonexistent-tests'], { cwd: dir, encoding: 'utf8' })
      expect(passEmpty.status).toBe(0)
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  it('lazy-loads Bun.build cleanly without leaking internal globals', async () => {
    expect(typeof Bun.build).toBe('function')
    expect(Bun.build.name).toBe('bunBuild')
    expect((globalThis as any).__home_tool_load_bundler).toBeUndefined()
    expect((globalThis as any).__home_tool_bundle_transpile).toBeUndefined()
    expect((globalThis as any).__home_tool_resolve_module).toBeUndefined()

    const { build } = Bun
    const dir = mkdtempSync(join(tmpdir(), 'home-wave20-build-'))
    try {
      writeFileSync(join(dir, 'dep.ts'), 'export const answer: number = 42;\n')
      writeFileSync(join(dir, 'entry.ts'), 'import { answer } from "./dep";\nconsole.log(answer);\n')
      const out1 = await build({ entrypoints: [join(dir, 'entry.ts')] })
      expect(out1.success).toBe(true)
      expect(out1.outputs.length).toBe(1)
      expect(await out1.outputs[0].text()).toContain('42')

      // Subsequent call through both Bun.build and destructured reference works
      const out2 = await Bun.build({ entrypoints: [join(dir, 'entry.ts')] })
      expect(out2.success).toBe(true)
      expect((globalThis as any).__home_tool_bundle_transpile).toBeUndefined()
      expect((globalThis as any).__home_tool_resolve_module).toBeUndefined()
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
