import { describe, expect, test } from 'bun:test'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import zlib from 'node:zlib'

describe('Wave 26: multi-chunk zlib _processChunk close, modern MIME types, and bunfig package boundary', () => {
  test('multi-chunk Unzip/Gunzip _processChunk preserves handle when close is overridden (minizlib pattern)', () => {
    const payload = Buffer.from('hello wave26 multi-chunk minizlib tar extraction '.repeat(512))
    const gz = zlib.gzipSync(payload)

    const unzip: any = zlib.createUnzip()
    const parts: Buffer[] = []
    const step = Math.max(1, Math.floor(gz.length / 4))
    const steps: Array<[Buffer, number]> = []
    for (let off = 0; off < gz.length; off += step) {
      steps.push([gz.subarray(off, Math.min(gz.length, off + step)), zlib.constants.Z_NO_FLUSH])
    }
    steps.push([Buffer.alloc(0), zlib.constants.Z_FINISH])

    for (const [slice, flushFlag] of steps) {
      const nativeHandle = unzip._handle
      const origClose = unzip.close
      const origHandleClose = nativeHandle.close
      unzip.close = () => {}
      nativeHandle.close = () => {}
      try {
        const out = unzip._processChunk(slice, flushFlag)
        if (out && out.length > 0) parts.push(Buffer.from(out))
      } finally {
        unzip._handle = nativeHandle
        nativeHandle.close = origHandleClose
        unzip.close = origClose
      }
    }

    expect(Buffer.concat(parts).equals(payload)).toBe(true)
    unzip.close()
  })

  test('one-shot _processChunk closes the handle when close is not overridden', () => {
    const gz = zlib.gzipSync(Buffer.from('one-shot'))
    const gunzip: any = zlib.createGunzip()
    const out = gunzip._processChunk(gz, zlib.constants.Z_FINISH)
    expect(out.toString('utf8')).toBe('one-shot')
    expect(() => gunzip._processChunk(Buffer.alloc(0), zlib.constants.Z_FINISH)).toThrow()
  })

  test('Bun.file reports standard MIME types for avif, webp, heic, heif, mp4, and webm', () => {
    expect(Bun.file('hero.avif').type).toBe('image/avif')
    expect(Bun.file('hero.webp').type).toBe('image/webp')
    expect(Bun.file('photo.heic').type).toBe('image/heic')
    expect(Bun.file('photo.heif').type).toBe('image/heif')
    expect(Bun.file('clip.mp4').type).toBe('video/mp4')
    expect(Bun.file('clip.webm').type).toBe('video/webm')
    expect(new Response(Bun.file('hero.avif')).headers.get('content-type')).toBe('image/avif')
  })

  test('bun test stops bunfig.toml discovery at a subpackage package.json boundary', () => {
    const root = mkdtempSync(join(tmpdir(), 'home-wave26-bunfig-boundary-'))
    try {
      const subPkg = join(root, 'packages', 'core')
      mkdirSync(subPkg, { recursive: true })
      writeFileSync(join(root, 'package.json'), JSON.stringify({ name: 'monorepo-root', workspaces: ['packages/*'] }))
      writeFileSync(join(root, 'root-preload.ts'), '(globalThis as any).__monorepoPreloadRan = true;\n')
      writeFileSync(join(root, 'bunfig.toml'), '[test]\npreload = ["./root-preload.ts"]\n')
      writeFileSync(join(root, 'root.test.ts'), `
        import { expect, test } from 'bun:test'
        test('root inherits own bunfig preload', () => {
          expect((globalThis as any).__monorepoPreloadRan).toBe(true)
        })
      `)
      writeFileSync(join(subPkg, 'package.json'), JSON.stringify({ name: '@mono/core', private: true }))
      writeFileSync(join(subPkg, 'sub.test.ts'), `
        import { expect, test } from 'bun:test'
        test('subpackage with package.json does not load parent bunfig preload', () => {
          expect((globalThis as any).__monorepoPreloadRan).toBeUndefined()
        })
      `)

      const rRoot = Bun.spawnSync([process.execPath, 'test', 'root.test.ts'], { cwd: root, stdout: 'pipe', stderr: 'pipe' })
      expect(rRoot.exitCode, new TextDecoder().decode(rRoot.stderr)).toBe(0)

      const rSub = Bun.spawnSync([process.execPath, 'test', 'sub.test.ts'], { cwd: subPkg, stdout: 'pipe', stderr: 'pipe' })
      expect(rSub.exitCode, new TextDecoder().decode(rSub.stderr)).toBe(0)
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  })
})
