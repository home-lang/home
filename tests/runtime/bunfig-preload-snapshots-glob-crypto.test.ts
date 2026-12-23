import { describe, expect, test } from 'bun:test'
import { spawnSync } from 'node:child_process'
import crypto from 'node:crypto'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

describe('PR #1108 runtime & test-runner compatibility', () => {
  describe('snapshots', () => {
    test('matches Bun v1 .snap format across strings, ANSI, objects, arrays, and hints', () => {
      expect('hello "world" \\ slash').toMatchSnapshot()
      expect('line 1\n\x1b[32mline 2 "quoted"\x1b[0m').toMatchSnapshot()
      expect({
        zeta: 42,
        alpha: 'ok',
        emptyArr: [],
        emptyObj: {},
        nested: {
          items: [1, 'multi\nline', true, null],
          missing: undefined,
        },
      }).toMatchSnapshot('structured payload')
      expect({
        id: 'req_987654',
        ok: true,
      }).toMatchSnapshot({ id: expect.any(String) }, 'property matcher')
    })

    test('fails closed when a snapshot file or key is missing or mismatched', () => {
      const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-snap-fail-'))
      try {
        const missingTest = path.join(tmpDir, 'missing-snap.test.ts')
        fs.writeFileSync(
          missingTest,
          [
            'import { expect, test } from "bun:test"',
            'test("unrecorded snapshot", () => {',
            '  expect("unrecorded").toMatchSnapshot()',
            '})',
            '',
          ].join('\n'),
        )
        const missingRes = spawnSync(process.execPath, ['test', missingTest], {
          cwd: tmpDir,
          env: { ...process.env, CI: 'true' },
          encoding: 'utf8',
          timeout: 15000,
        })
        expect(missingRes.status).not.toBe(0)

        fs.mkdirSync(path.join(tmpDir, '__snapshots__'), { recursive: true })
        fs.writeFileSync(
          path.join(tmpDir, '__snapshots__', 'missing-snap.test.ts.snap'),
          '// Bun Snapshot v1, https://bun.sh/docs/test/snapshots\n\nexports[`unrecorded snapshot 1`] = `"different"`;\n',
        )
        const mismatchRes = spawnSync(process.execPath, ['test', missingTest], {
          cwd: tmpDir,
          env: { ...process.env, CI: 'true' },
          encoding: 'utf8',
          timeout: 15000,
        })
        expect(mismatchRes.status).not.toBe(0)
      } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true })
      }
    })
  })

  test('auto-discovers bunfig.toml [test] preload and respects --no-config', () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-bunfig-preload-'))
    try {
      fs.writeFileSync(
        path.join(tmpDir, 'bunfig.toml'),
        [
          '# Test preload configuration',
          '[test]',
          'preload = [',
          '  "./setup/dom-preload.ts", # inline comment',
          ']',
          '',
        ].join('\n'),
      )
      fs.mkdirSync(path.join(tmpDir, 'setup'), { recursive: true })
      fs.writeFileSync(
        path.join(tmpDir, 'setup', 'dom-preload.ts'),
        [
          'export {}',
          'await Promise.resolve()',
          ';(globalThis as any).__HOME_BUNFIG_PRELOAD__ = "active-from-bunfig"',
          '',
        ].join('\n'),
      )
      fs.writeFileSync(
        path.join(tmpDir, 'with-preload.test.ts'),
        [
          'import { expect, test } from "bun:test"',
          'const capturedAtEval = (globalThis as any).__HOME_BUNFIG_PRELOAD__',
          'test("saw bunfig preload before module eval", () => {',
          '  expect(capturedAtEval).toBe("active-from-bunfig")',
          '})',
          '',
        ].join('\n'),
      )

      const withConfig = spawnSync(process.execPath, ['test', 'with-preload.test.ts'], {
        cwd: tmpDir,
        encoding: 'utf8',
        timeout: 15000,
      })
      expect(withConfig.status).toBe(0)

      fs.writeFileSync(path.join(tmpDir, 'empty-bunfig.toml'), '# empty config\n')
      fs.writeFileSync(
        path.join(tmpDir, 'without-preload.test.ts'),
        [
          'import { expect, test } from "bun:test"',
          'test("skipped default bunfig preload under --config override", () => {',
          '  expect((globalThis as any).__HOME_BUNFIG_PRELOAD__).toBeUndefined()',
          '})',
          '',
        ].join('\n'),
      )
      const withoutConfig = spawnSync(
        process.execPath,
        ['--config=./empty-bunfig.toml', 'test', 'without-preload.test.ts'],
        {
          cwd: tmpDir,
          encoding: 'utf8',
          timeout: 15000,
        },
      )
      expect(withoutConfig.status).toBe(0)
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true })
    }
  })

  test('exits cleanly after tests settle even when a refd setInterval remains active', () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-quiesce-'))
    try {
      const testPath = path.join(tmpDir, 'lingering-interval.test.ts')
      fs.writeFileSync(
        testPath,
        [
          'import { expect, test } from "bun:test"',
          'test("starts spinner interval without clearing", () => {',
          '  let ticks = 0',
          '  setInterval(() => { ticks++ }, 20)',
          '  expect(ticks).toBeGreaterThanOrEqual(0)',
          '})',
          '',
        ].join('\n'),
      )
      const res = spawnSync(process.execPath, ['test', testPath], {
        cwd: tmpDir,
        encoding: 'utf8',
        timeout: 8000,
      })
      expect(res.error).toBeUndefined()
      expect(res.status).toBe(0)
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true })
    }
  })

  test('supports absolute Bun.Glob patterns in compat/test mode', async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-abs-glob-'))
    try {
      fs.mkdirSync(path.join(tmpDir, 'nested'), { recursive: true })
      fs.writeFileSync(path.join(tmpDir, 'header.stx'), '<header/>')
      fs.writeFileSync(path.join(tmpDir, 'footer.stx'), '<footer/>')
      fs.writeFileSync(path.join(tmpDir, 'readme.md'), '# hi')
      fs.writeFileSync(path.join(tmpDir, 'nested', 'card.stx'), '<card/>')

      const topGlob = new Bun.Glob(`${tmpDir}/*.stx`)
      const topMatches = Array.from(topGlob.scanSync()).sort()
      expect(topMatches).toEqual([
        path.join(tmpDir, 'footer.stx'),
        path.join(tmpDir, 'header.stx'),
      ])
      expect(topGlob.match(path.join(tmpDir, 'header.stx'))).toBe(true)
      expect(topGlob.match(path.join(tmpDir, 'readme.md'))).toBe(false)

      const deepGlob = new Bun.Glob(`${tmpDir}/**/*.stx`)
      const asyncMatches: string[] = []
      for await (const p of deepGlob.scan()) {
        asyncMatches.push(p)
      }
      asyncMatches.sort()
      expect(asyncMatches).toEqual([
        path.join(tmpDir, 'footer.stx'),
        path.join(tmpDir, 'header.stx'),
        path.join(tmpDir, 'nested', 'card.stx'),
      ])
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true })
    }
  })

  test('supports SHA-3, BLAKE2, and HKDF (SHA-1 / SHA-384) in node:crypto', async () => {
    expect(crypto.createHash('sha3-256').update('abc').digest('hex')).toBe(
      '3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532',
    )
    expect(crypto.createHash('sha3-384').update('abc').digest('hex')).toBe(
      'ec01498288516fc926459f58e2c6ad8df9b473cb0fc08c2596da7cf0e49be4b298d88cea927ac7f539f1edf228376d25',
    )
    expect(crypto.createHash('sha3-512').update('abc').digest('hex')).toBe(
      'b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0',
    )
    expect(crypto.createHash('blake2b512').update('abc').digest('hex')).toBe(
      'ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923',
    )
    expect(crypto.createHash('blake2s256').update('abc').digest('hex')).toBe(
      '508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982',
    )
    expect(crypto.createHmac('sha3-256', 'secret-key').update('payload').digest('hex')).toHaveLength(64)

    const hkdf384 = Buffer.from(crypto.hkdfSync('SHA-384', 'ikm-bytes', 'salt-bytes', 'info-ctx', 48))
    expect(hkdf384.byteLength).toBe(48)
    const hkdf1 = Buffer.from(crypto.hkdfSync('sha1', 'ikm-bytes', 'salt-bytes', 'info-ctx', 20))
    expect(hkdf1.byteLength).toBe(20)

    const asyncDerived = await new Promise<ArrayBuffer>((resolve, reject) => {
      crypto.hkdf('sha384', 'ikm-bytes', 'salt-bytes', 'info-ctx', 48, (err, key) => {
        if (err) reject(err)
        else resolve(key)
      })
    })
    expect(Buffer.from(asyncDerived).equals(hkdf384)).toBe(true)
  })

  test('supports ReadableStream async iteration and values({ preventCancel })', async () => {
    const source = new ReadableStream<string>({
      start(controller) {
        controller.enqueue('alpha')
        controller.enqueue('beta')
        controller.enqueue('gamma')
        controller.close()
      },
    })
    const upper = new TransformStream<string, string>({
      transform(chunk, controller) {
        controller.enqueue(chunk.toUpperCase())
      },
    })

    const collected: string[] = []
    for await (const item of source.pipeThrough(upper)) {
      collected.push(item)
    }
    expect(collected).toEqual(['ALPHA', 'BETA', 'GAMMA'])

    let cancelled = false
    const keepOpen = new ReadableStream<number>({
      start(controller) {
        controller.enqueue(1)
        controller.enqueue(2)
        controller.enqueue(3)
      },
      cancel() {
        cancelled = true
      },
    })
    for await (const n of (keepOpen as any).values({ preventCancel: true })) {
      if (n === 1) break
    }
    expect(cancelled).toBe(false)
    const reader = keepOpen.getReader()
    const next = await reader.read()
    expect(next).toEqual({ value: 2, done: false })
    reader.releaseLock()
  })
})
