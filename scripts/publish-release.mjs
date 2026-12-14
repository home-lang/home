#!/usr/bin/env bun

import { createHash } from 'node:crypto'
import { spawnSync } from 'node:child_process'
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'

export const REQUIRED_COMPILER_TARGETS = [
  { target: 'linux-x64', filename: 'home-linux-x64.tar.gz' },
  { target: 'linux-arm64', filename: 'home-linux-arm64.tar.gz' },
  { target: 'darwin-x64', filename: 'home-darwin-x64.tar.gz' },
  { target: 'darwin-arm64', filename: 'home-darwin-arm64.tar.gz' },
  { target: 'windows-x64', filename: 'home-windows-x64.zip' },
  { target: 'windows-arm64', filename: 'home-windows-arm64.zip' },
]

export const REQUIRED_AOT_RUNTIME_TARGETS = [
  { target: 'linux-x64', filename: 'libhome-aot-rt-linux-x64.tar.gz' },
  { target: 'linux-arm64', filename: 'libhome-aot-rt-linux-arm64.tar.gz' },
  { target: 'darwin-x64', filename: 'libhome-aot-rt-darwin-x64.tar.gz' },
  { target: 'darwin-arm64', filename: 'libhome-aot-rt-darwin-arm64.tar.gz' },
  { target: 'windows-x64', filename: 'libhome-aot-rt-windows-x64.tar.gz' },
  { target: 'windows-arm64', filename: 'libhome-aot-rt-windows-arm64.tar.gz' },
]

function sha256File(filePath) {
  const hash = createHash('sha256')
  hash.update(readFileSync(filePath))
  return hash.digest('hex')
}

function parseSha256File(checksumPath) {
  const text = readFileSync(checksumPath, 'utf8').trim()
  const match = /^([0-9a-fA-F]{64})\s+(.+)$/.exec(text)
  if (!match) {
    throw new Error(`Invalid sha256 checksum file format: ${checksumPath}`)
  }
  return {
    digest: match[1].toLowerCase(),
    filename: match[2].trim().replace(/^\*/, ''),
  }
}

function findArtifactPath(baseDir, subdir, filename) {
  const nested = join(baseDir, subdir, filename)
  if (existsSync(nested)) return nested
  const flat = join(baseDir, filename)
  if (existsSync(flat)) return flat
  return null
}

function runChecked(cmd, args, options = {}) {
  const result = spawnSync(cmd, args, {
    cwd: options.cwd,
    env: options.env ?? process.env,
    encoding: 'utf8',
    stdio: options.stdio ?? 'pipe',
  })
  if (result.error) {
    throw new Error(`Failed to spawn ${cmd}: ${result.error.message}`)
  }
  if (result.status !== 0) {
    const output = [result.stdout, result.stderr].filter(Boolean).join('\n').trim()
    throw new Error(`${cmd} ${args.join(' ')} exited with ${result.status}${output ? `:\n${output}` : ''}`)
  }
  return result
}

function resolveGitHead(repoRoot) {
  const gitBin = existsSync('/usr/bin/git') ? '/usr/bin/git' : 'git'
  const res = runChecked(gitBin, ['rev-parse', 'HEAD'], { cwd: repoRoot })
  return res.stdout.trim()
}

function commandExists(name) {
  const res = spawnSync('which', [name], { encoding: 'utf8' })
  return res.status === 0 && Boolean(res.stdout.trim())
}

export function verifyAndPrepareRelease(options) {
  const repoRoot = resolve(options.repoRoot ?? resolve(import.meta.dir, '..'))
  const packageDir = resolve(repoRoot, options.packageDir ?? 'packages/home-sdk')
  const binariesDir = resolve(repoRoot, options.binariesDir ?? 'home-binaries')
  const aotRtDir = options.aotRtDir ? resolve(repoRoot, options.aotRtDir) : null
  const requireAotRt = options.requireAotRt ?? Boolean(aotRtDir)
  const dryRun = options.dryRun ?? false

  // 1. Refuse publishing the private repo root or non-SDK workspace packages.
  if (packageDir === repoRoot) {
    throw new Error('Refusing to publish the private repository root; must target packages/home-sdk')
  }
  const pkgJsonPath = join(packageDir, 'package.json')
  if (!existsSync(pkgJsonPath)) {
    throw new Error(`Distributable package manifest not found: ${pkgJsonPath}`)
  }

  const rootPkg = JSON.parse(readFileSync(join(repoRoot, 'package.json'), 'utf8'))
  const pantryManifest = JSON.parse(readFileSync(join(repoRoot, 'pantry.json'), 'utf8'))
  const sdkPkg = JSON.parse(readFileSync(pkgJsonPath, 'utf8'))

  if (rootPkg.private !== true) {
    throw new Error('Expected repository root package.json to remain private: true')
  }
  if (sdkPkg.private === true) {
    throw new Error(`Target package ${sdkPkg.name} is marked private: true and cannot be published`)
  }
  if (sdkPkg.name !== '@home-lang/home') {
    throw new Error(`Refusing to substitute unexpected package "${sdkPkg.name}"; expected "@home-lang/home"`)
  }

  // 2. Verify version alignment across root package.json, pantry.json, SDK package.json, and tag.
  const version = sdkPkg.version
  if (!version || !/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/.test(version)) {
    throw new Error(`Invalid semantic version in ${pkgJsonPath}: ${String(version)}`)
  }
  if (rootPkg.version !== version) {
    throw new Error(`Version mismatch: root package.json is ${rootPkg.version} but @home-lang/home is ${version}`)
  }
  if (pantryManifest.version !== version) {
    throw new Error(`Version mismatch: pantry.json is ${pantryManifest.version} but @home-lang/home is ${version}`)
  }

  const tag = options.tag || `v${version}`
  if (tag !== `v${version}`) {
    throw new Error(`Release tag mismatch: tag is ${tag} but package version is ${version} (expected v${version})`)
  }

  // 3. Verify Git source SHA.
  const headSha = options.sourceShaOverride ?? resolveGitHead(repoRoot)
  if (!/^[0-9a-f]{40}$/i.test(headSha)) {
    throw new Error(`Invalid Git source SHA: ${headSha}`)
  }
  if (options.expectedSha && options.expectedSha.toLowerCase() !== headSha.toLowerCase()) {
    throw new Error(`Source SHA mismatch: expected ${options.expectedSha} but HEAD is ${headSha}`)
  }

  // 4. Verify all 6 required compiler archives and matching .sha256 files BEFORE any publish.
  if (!existsSync(binariesDir)) {
    throw new Error(`Compiler release binaries directory not found: ${binariesDir}. Download matrix artifacts before publishing.`)
  }

  const artifacts = []
  for (const entry of REQUIRED_COMPILER_TARGETS) {
    const subdir = `home-${entry.target}`
    const archivePath = findArtifactPath(binariesDir, subdir, entry.filename)
    if (!archivePath) {
      throw new Error(`Missing required compiler release archive for ${entry.target}: ${entry.filename}`)
    }
    const checksumPath = findArtifactPath(binariesDir, subdir, `${entry.filename}.sha256`)
    if (!checksumPath) {
      throw new Error(`Missing required SHA-256 checksum file for ${entry.target}: ${entry.filename}.sha256`)
    }
    const recorded = parseSha256File(checksumPath)
    if (recorded.filename !== entry.filename) {
      throw new Error(
        `Checksum filename mismatch in ${checksumPath}: recorded "${recorded.filename}", expected "${entry.filename}"`,
      )
    }
    const actualDigest = sha256File(archivePath)
    if (actualDigest !== recorded.digest) {
      throw new Error(
        `SHA-256 mismatch for ${entry.filename}: expected ${recorded.digest}, actual ${actualDigest}`,
      )
    }
    const stats = statSync(archivePath)
    if (stats.size <= 0) {
      throw new Error(`Release archive is empty: ${archivePath}`)
    }
    artifacts.push({
      kind: 'compiler',
      target: entry.target,
      filename: entry.filename,
      sha256: actualDigest,
      size: stats.size,
    })
  }

  // 5. Verify 6-target hermetic libhome-aot-rt archives when present or required (#1093, #1098).
  if (requireAotRt) {
    if (!aotRtDir || !existsSync(aotRtDir)) {
      throw new Error(`libhome-aot-rt archives directory not found: ${String(aotRtDir)}`)
    }
    for (const entry of REQUIRED_AOT_RUNTIME_TARGETS) {
      const archivePath = findArtifactPath(aotRtDir, `aot-rt-${entry.target}`, entry.filename)
      if (!archivePath) {
        throw new Error(`Missing required libhome-aot-rt archive for ${entry.target}: ${entry.filename}`)
      }
      const stats = statSync(archivePath)
      if (stats.size <= 0) {
        throw new Error(`libhome-aot-rt archive is empty: ${archivePath}`)
      }
      artifacts.push({
        kind: 'aot-rt',
        target: entry.target,
        filename: entry.filename,
        sha256: sha256File(archivePath),
        size: stats.size,
      })
    }
  }

  // 6. Write release-manifest.json and build @home-lang/home.
  const manifest = {
    packageName: sdkPkg.name,
    version,
    tag,
    sourceSha: headSha,
    repository: 'https://github.com/home-lang/home',
    artifacts,
  }
  const manifestPath = join(packageDir, 'release-manifest.json')
  writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8')

  runChecked('bun', ['run', 'build'], { cwd: packageDir })

  // 7. Pack canonical tarball and verify in an isolated consumer before any registry write.
  const workDir = mkdtempSync(join(tmpdir(), 'home-sdk-verify-'))
  const tarballPath = join(workDir, `home-lang-home-${version}.tgz`)

  try {
    const usePantryPack = !options.disablePantry && commandExists('pantry')
    if (usePantryPack) {
      runChecked('pantry', ['pack', packageDir, '--ignore-scripts', '--filename', tarballPath], {
        cwd: repoRoot,
      })
    }
    else {
      runChecked('bun', ['pm', 'pack', '--filename', tarballPath], { cwd: packageDir })
    }

    if (!existsSync(tarballPath)) {
      throw new Error(`Canonical package archive was not created at ${tarballPath}`)
    }

    const tarList = runChecked('tar', ['-tzf', tarballPath]).stdout
      .split('\n')
      .map(line => line.trim())
      .filter(Boolean)

    const requiredEntries = [
      'package/package.json',
      'package/dist/index.js',
      'package/dist/index.d.ts',
      'package/bin/home.mjs',
      'package/release-manifest.json',
    ]
    for (const req of requiredEntries) {
      if (!tarList.includes(req)) {
        throw new Error(`Packed archive is missing required file "${req}". Contents:\n${tarList.join('\n')}`)
      }
    }

    // Independent consumer smoke test: extract into clean dir and import via Node/Bun.
    const consumerDir = join(workDir, 'consumer')
    mkdirSync(consumerDir, { recursive: true })
    runChecked('tar', ['-xzf', tarballPath, '-C', consumerDir])
    const consumerScript = [
      `import { readReleaseManifest, resolveHostTarget, getPackageVersion, editConfigSource } from ${JSON.stringify(join(consumerDir, 'package/dist/index.js'))};`,
      `const m = readReleaseManifest();`,
      `if (m.version !== ${JSON.stringify(version)}) throw new Error('version mismatch');`,
      `if (m.sourceSha !== ${JSON.stringify(headSha)}) throw new Error('sha mismatch');`,
      `if (getPackageVersion() !== ${JSON.stringify(version)}) throw new Error('pkg version mismatch');`,
      `if (typeof editConfigSource !== 'function') throw new Error('missing editConfigSource export');`,
      `resolveHostTarget();`,
      `console.log(JSON.stringify({ ok: true, version: m.version, tag: m.tag, artifacts: m.artifacts.length }));`,
    ].join('\n')
    const smokeRes = runChecked('bun', ['-e', consumerScript], { cwd: consumerDir })
    const smokeOut = JSON.parse(smokeRes.stdout.trim())
    if (!smokeOut.ok) {
      throw new Error('Independent consumer verification failed')
    }

    const proof = {
      packageName: sdkPkg.name,
      version,
      tag,
      sourceSha: headSha,
      tarballSha256: sha256File(tarballPath),
      tarballSize: statSync(tarballPath).size,
      entries: tarList,
      artifacts,
      dryRun,
      published: false,
    }

    if (!dryRun) {
      if (!commandExists('pantry')) {
        throw new Error('pantry CLI is required for live npm publication (pantry publish --npm --access public)')
      }
      runChecked('pantry', ['publish', '--npm', '--access', 'public'], {
        cwd: packageDir,
        stdio: 'inherit',
      })
      proof.published = true
    }

    if (options.proofOutput) {
      const proofPath = resolve(repoRoot, options.proofOutput)
      mkdirSync(resolve(proofPath, '..'), { recursive: true })
      writeFileSync(proofPath, `${JSON.stringify(proof, null, 2)}\n`, 'utf8')
    }

    return proof
  }
  finally {
    rmSync(workDir, { recursive: true, force: true })
    if (dryRun && options.cleanupManifestOnDryRun) {
      rmSync(manifestPath, { force: true })
    }
  }
}

function parseCliArgs(argv) {
  const opts = {
    dryRun: false,
    binariesDir: 'home-binaries',
    aotRtDir: null,
    requireAotRt: false,
    tag: process.env.RELEASE_TAG || (process.env.GITHUB_REF_NAME?.startsWith('v') ? process.env.GITHUB_REF_NAME : ''),
    expectedSha: process.env.EXPECTED_SOURCE_SHA || process.env.GITHUB_SHA || '',
    proofOutput: process.env.PUBLISH_PROOF_PATH || '',
  }

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--dry-run') opts.dryRun = true
    else if (arg === '--binaries-dir') opts.binariesDir = argv[++i]
    else if (arg === '--aot-rt-dir') {
      opts.aotRtDir = argv[++i]
      opts.requireAotRt = true
    }
    else if (arg === '--require-aot-rt') opts.requireAotRt = true
    else if (arg === '--tag') opts.tag = argv[++i]
    else if (arg === '--expected-sha') opts.expectedSha = argv[++i]
    else if (arg === '--proof') opts.proofOutput = argv[++i]
    else if (arg === '--package-dir') opts.packageDir = argv[++i]
    else throw new Error(`Unknown argument: ${arg}`)
  }

  return opts
}

if (import.meta.main) {
  try {
    const opts = parseCliArgs(process.argv.slice(2))
    const proof = verifyAndPrepareRelease(opts)
    console.log(JSON.stringify(proof, null, 2))
  }
  catch (error) {
    console.error(`publish-release failed: ${error instanceof Error ? error.message : String(error)}`)
    process.exit(1)
  }
}
