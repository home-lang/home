#!/usr/bin/env bun

import { createHash } from 'node:crypto'
import { spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join, resolve } from 'node:path'

const MANIFEST_PATH = resolve(import.meta.dir, 'native-runtime-artifacts.json')

export function loadNativeRuntimeManifest(manifestPath = MANIFEST_PATH) {
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'))
  if (!manifest.webkitVersion || !/^[0-9a-f]{16}$/i.test(manifest.webkitVersion)) {
    throw new Error(`Invalid pinned webkitVersion in ${manifestPath}: ${String(manifest.webkitVersion)}`)
  }
  if (!manifest.targets || typeof manifest.targets !== 'object') {
    throw new Error(`Missing targets map in ${manifestPath}`)
  }
  return manifest
}

export function sha256Buffer(buf) {
  return createHash('sha256').update(buf).digest('hex')
}

export function parseSha256Text(text) {
  const match = /^([0-9a-fA-F]{64})(?:\s+.*)?$/.exec(String(text).trim())
  if (!match) {
    throw new Error(`Invalid SHA-256 checksum text: "${String(text).trim()}"`)
  }
  return match[1].toLowerCase()
}

export function verifyArtifactBytes(bytes, expectedSha256Hex, label = 'artifact') {
  const expected = parseSha256Text(expectedSha256Hex)
  const actual = sha256Buffer(bytes)
  if (actual !== expected) {
    throw new Error(`SHA-256 checksum mismatch for ${label}: expected ${expected}, actual ${actual}`)
  }
  return actual
}

export function resolveTargetArtifactSpec(target, manifest = loadNativeRuntimeManifest()) {
  const normalized = target.replace(/^macos-/, 'darwin-')
  const entry = manifest.targets[normalized]
  if (!entry) {
    throw new Error(`Unsupported native runtime target "${target}". Supported: ${Object.keys(manifest.targets).join(', ')}`)
  }
  return { target: normalized, webkitVersion: manifest.webkitVersion, ...entry }
}

async function fetchBuffer(url) {
  const res = await fetch(url, { redirect: 'follow' })
  if (!res.ok) {
    throw new Error(`Failed to fetch ${url}: HTTP ${res.status} ${res.statusText}`)
  }
  return Buffer.from(await res.arrayBuffer())
}

export async function fetchNativeRuntimeArtifact(options) {
  const spec = resolveTargetArtifactSpec(options.target)
  const outRoot = resolve(options.outRoot ?? '.native/runtime')
  const zigSlug = spec.target.replace(/^darwin-/, 'macos-')
  const targetDir = join(outRoot, zigSlug)
  const webkitDir = join(targetDir, 'webkit')
  const archivePath = join(targetDir, spec.webkitArchive)

  if (options.dryRun) {
    return {
      target: spec.target,
      zigSlug,
      webkitVersion: spec.webkitVersion,
      url: spec.webkitReleaseUrl,
      checksumUrl: spec.checksumUrl,
      targetDir,
      dryRun: true,
    }
  }

  mkdirSync(webkitDir, { recursive: true })
  const expectedDigest = options.expectedSha256
    ? parseSha256Text(options.expectedSha256)
    : parseSha256Text((await fetchBuffer(spec.checksumUrl)).toString('utf8'))

  const archiveBytes = await fetchBuffer(spec.webkitReleaseUrl)
  const verifiedDigest = verifyArtifactBytes(archiveBytes, expectedDigest, spec.webkitArchive)
  writeFileSync(archivePath, archiveBytes)
  writeFileSync(`${archivePath}.sha256`, `${verifiedDigest}  ${spec.webkitArchive}\n`)

  const extract = spawnSync('tar', ['-xzf', archivePath, '-C', webkitDir, '--strip-components=1'], {
    encoding: 'utf8',
  })
  if (extract.status !== 0) {
    throw new Error(`tar extraction failed for ${archivePath}: ${extract.stderr || extract.stdout}`)
  }

  const headerPath = join(webkitDir, 'include/JavaScriptCore/JSType.h')
  if (!existsSync(headerPath)) {
    throw new Error(`Extracted WebKit archive is missing ${headerPath}`)
  }

  return {
    target: spec.target,
    zigSlug,
    webkitVersion: spec.webkitVersion,
    sha256: verifiedDigest,
    webkitDir,
  }
}

if (import.meta.main) {
  const args = process.argv.slice(2)
  let target = `${process.platform === 'darwin' ? 'darwin' : 'linux'}-${process.arch === 'arm64' ? 'arm64' : 'x64'}`
  let outRoot = '.native/runtime'
  let dryRun = false
  let expectedSha256 = null

  for (let i = 0; i < args.length; i++) {
    const arg = args[i]
    if (arg === '--target' || arg === '--out-root' || arg === '--sha256') {
      const value = args[i + 1]
      if (!value || value.startsWith('--')) {
        console.error(`Missing value for ${arg}`)
        process.exit(2)
      }
      i++
      if (arg === '--target') target = value
      else if (arg === '--out-root') outRoot = value
      else expectedSha256 = value
    }
    else if (arg === '--dry-run') {
      dryRun = true
    }
    else {
      console.error(`Unknown argument: ${arg}`)
      console.error('Usage: fetch-native-runtime-artifacts.mjs [--target <t>] [--out-root <dir>] [--sha256 <hex>] [--dry-run]')
      process.exit(2)
    }
  }

  fetchNativeRuntimeArtifact({ target, outRoot, dryRun, expectedSha256 })
    .then(result => console.log(JSON.stringify(result, null, 2)))
    .catch((err) => {
      console.error(`fetch-native-runtime-artifacts failed: ${err instanceof Error ? err.message : String(err)}`)
      process.exit(1)
    })
}
