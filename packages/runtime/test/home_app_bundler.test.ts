import { Buffer } from 'node:buffer'
import { describe, expect, test } from 'bun:test'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import {
  bundleForHomeApp,
  crc32,
  HOME_APP_TRAILER_SIZE,
  patchPeSubsystemGui,
  writeStandaloneHomeApp,
} from '../js/home-app-bundler'

function makeSyntheticPe(subsystem = 3): Buffer {
  const peOff = 0x80
  const buf = Buffer.alloc(peOff + 24 + 96)
  buf[0] = 0x4D
  buf[1] = 0x5A
  buf.writeUInt32LE(peOff, 0x3C)
  buf[peOff] = 0x50
  buf[peOff + 1] = 0x45
  const optOff = peOff + 24
  buf.writeUInt16LE(0x20B, optOff)
  buf.writeUInt32LE(0x12345678, optOff + 64)
  buf.writeUInt16LE(subsystem, optOff + 68)
  return buf
}

describe('home-app-bundler', () => {
  test('crc32 matches IEEE 802.3 standard vector', () => {
    expect(crc32(new TextEncoder().encode('123456789'))).toBe(0xCBF43926)
  })

  test('patchPeSubsystemGui sets Windows GUI subsystem and zeros checksum', () => {
    const pe = makeSyntheticPe(3)
    expect(patchPeSubsystemGui(pe)).toBe(true)
    expect(pe.readUInt16LE(0x80 + 24 + 68)).toBe(2)
    expect(pe.readUInt32LE(0x80 + 24 + 64)).toBe(0)
  })

  test('writeStandaloneHomeApp packs HOMEAPP1 trailer and strips prior trailers', () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-app-bundler-'))
    try {
      const runtime = join(dir, 'home-app.exe')
      const out1 = join(dir, 'out1.exe')
      const out2 = join(dir, 'out2.exe')
      const pe = makeSyntheticPe(3)
      writeFileSync(runtime, pe)
      writeStandaloneHomeApp(runtime, 'console.log(1)', out1, { windowsGui: true })
      const b1 = readFileSync(out1)
      expect(b1.subarray(b1.length - 8).toString('ascii')).toBe('HOMEAPP1')
      expect(Number(b1.readBigUInt64LE(b1.length - HOME_APP_TRAILER_SIZE))).toBe(14)
      writeStandaloneHomeApp(out1, 'console.log(2)', out2)
      const b2 = readFileSync(out2)
      expect(b2.length).toBe(pe.length + 14 + HOME_APP_TRAILER_SIZE)

      const out3 = join(dir, 'out3.exe')
      const largePayload = 'console.log("' + 'x'.repeat(20_000) + '");'
      writeStandaloneHomeApp(out2, largePayload, out3, { compress: true })
      const b3 = readFileSync(out3)
      expect(b3.subarray(b3.length - 8).toString('ascii')).toBe('HOMEAPP2')
      expect(b3.length).toBeLessThan(pe.length + 512)

      const out4 = join(dir, 'out4.exe')
      writeStandaloneHomeApp(out3, largePayload, out4, { compress: 'zstd' })
      const b4 = readFileSync(out4)
      expect(b4.subarray(b4.length - 8).toString('ascii')).toBe('HOMEAPP3')
      expect(b4.length).toBeLessThan(pe.length + 256)
    }
    finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('bundleForHomeApp shims hash-wasm, bunfig, prunes packages, and routes builtins', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'home-app-bundle-'))
    try {
      const entry = join(dir, 'entry.ts')
      writeFileSync(entry, [
        'import { sha256 } from "hash-wasm"',
        'import { loadConfig } from "bunfig"',
        'import { foo } from "unused-heavy-pkg"',
        'import path from "node:path"',
        'console.log(typeof sha256, typeof loadConfig, typeof foo, typeof path.join)',
      ].join('\n'))
      const out = await bundleForHomeApp(entry, '/app/entry.js', {
        root: dir,
        prunePackages: ['unused-heavy-pkg'],
      })
      expect(out).toContain('__home_require')
      expect(out).toContain('createHash')
      expect(out).toContain('defaultConfig')
      expect(out).not.toContain('unused-heavy-pkg')
    }
    finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})
