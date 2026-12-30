#!/usr/bin/env bun

import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

/**
 * Identify native executable binary format by magic header bytes.
 */
export function detectBinaryFormat(buf) {
  if (buf.length < 4) return null

  // ELF: 0x7f 'E' 'L' 'F'
  if (buf[0] === 0x7f && buf[1] === 0x45 && buf[2] === 0x4c && buf[3] === 0x46) {
    return 'elf'
  }

  // Mach-O 64-bit LE/BE, 32-bit LE/BE, and Universal Fat binaries
  const u32be = buf.readUInt32BE(0)
  const u32le = buf.readUInt32LE(0)
  const machoMagics = new Set([0xfeedface, 0xfeedfacf, 0xcafebabe])
  if (machoMagics.has(u32be) || machoMagics.has(u32le)) {
    return 'mach-o'
  }

  // Windows PE/COFF: 'M' 'Z'
  if (buf[0] === 0x4d && buf[1] === 0x5a) {
    return 'pe'
  }

  return null
}

/**
 * Hermetic release artifact verification (format magic, size bounds, exec bit, optional UPGRADE.md).
 */
export function verifyReleaseArtifact({
  artifactPath,
  upgradeMdPath = null,
  minBytes = 4096,
  maxBytes = 512 * 1024 * 1024,
  requireExecutable = process.platform !== 'win32',
}) {
  const errors = []

  if (!existsSync(artifactPath)) {
    errors.push(`artifact not found: ${artifactPath}`)
    return { ok: false, format: null, size: 0, errors }
  }

  const st = statSync(artifactPath)
  if (!st.isFile()) {
    errors.push(`artifact is not a regular file: ${artifactPath}`)
    return { ok: false, format: null, size: 0, errors }
  }

  if (st.size < minBytes) {
    errors.push(`artifact size ${st.size} is below minBytes (${minBytes})`)
  }
  if (st.size > maxBytes) {
    errors.push(`artifact size ${st.size} exceeds maxBytes (${maxBytes})`)
  }

  const raw = readFileSync(artifactPath)
  const format = detectBinaryFormat(raw)
  if (!format) {
    errors.push('unrecognized binary magic header (expected ELF, Mach-O, or PE)')
  }

  if (requireExecutable && format !== 'pe' && (st.mode & 0o111) === 0) {
    errors.push(`artifact is missing executable permission bits (mode=0o${(st.mode & 0o777).toString(8)})`)
  }

  if (upgradeMdPath) {
    if (!existsSync(upgradeMdPath)) {
      errors.push(`missing upgrade guide: ${upgradeMdPath}`)
    }
    else {
      const md = readFileSync(upgradeMdPath, 'utf8')
      if (md.trim().length < 20 || !md.includes('#')) {
        errors.push(`UPGRADE.md at ${upgradeMdPath} is empty or lacks Markdown headings`)
      }
    }
  }

  return { ok: errors.length === 0, format, size: st.size, errors }
}

function runSelfTest() {
  const dir = mkdtempSync(join(tmpdir(), 'home-release-check-'))
  try {
    const machoPath = join(dir, 'home-darwin')
    const machoBuf = Buffer.alloc(8192)
    machoBuf.writeUInt32LE(0xfeedfacf, 0)
    writeFileSync(machoPath, machoBuf)
    chmodSync(machoPath, 0o755)

    const upgradePath = join(dir, 'UPGRADE.md')
    writeFileSync(upgradePath, '# Upgrade Guide\n\n## 0.2.0\n\nRun `home rewrite --apply`.\n')

    const okRes = verifyReleaseArtifact({ artifactPath: machoPath, upgradeMdPath: upgradePath })
    if (!okRes.ok || okRes.format !== 'mach-o') {
      throw new Error(`Expected valid Mach-O pass, got: ${JSON.stringify(okRes)}`)
    }

    // Corrupt non-executable artifact must fail on both magic and permissions
    const badPath = join(dir, 'bad-bin')
    writeFileSync(badPath, Buffer.alloc(8192, 0x41))
    chmodSync(badPath, 0o644)

    const badRes = verifyReleaseArtifact({ artifactPath: badPath })
    if (badRes.ok || badRes.errors.length < 2) {
      throw new Error(`Expected bad artifact to fail magic+exec checks, got: ${JSON.stringify(badRes)}`)
    }

    console.log('check-release-artifact self-test: PASS')
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

function main() {
  const args = process.argv.slice(2)
  if (args.includes('--self-test')) {
    runSelfTest()
    return
  }

  const artIdx = args.indexOf('--artifact')
  if (artIdx === -1 || !args[artIdx + 1]) {
    console.error('Usage: bun scripts/check-release-artifact.mjs [--self-test | --artifact <path> [--upgrade-md <path>]]')
    process.exit(1)
  }

  const upIdx = args.indexOf('--upgrade-md')
  const res = verifyReleaseArtifact({
    artifactPath: args[artIdx + 1],
    upgradeMdPath: upIdx !== -1 ? args[upIdx + 1] : null,
  })

  if (!res.ok) {
    for (const err of res.errors) console.error(`[RELEASE FAIL] ${err}`)
    process.exit(1)
  }

  console.log(`check-release-artifact: PASS (format=${res.format}, size=${res.size} bytes)`)
}

if (import.meta.main) {
  main()
}
