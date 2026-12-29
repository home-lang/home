import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { afterEach, describe, expect, test } from 'bun:test'
import {
  REQUIRED_AOT_RUNTIME_TARGETS,
  REQUIRED_COMPILER_TARGETS,
  verifyAndPrepareRelease,
} from '../publish-release.mjs'
import {
  fetchNativeRuntimeArtifact,
  loadNativeRuntimeManifest,
  verifyArtifactBytes,
} from '../fetch-native-runtime-artifacts.mjs'

const REPO_ROOT = resolve(import.meta.dir, '../..')
const tempDirs = []

function makeTempDir(prefix) {
  const dir = mkdtempSync(join(tmpdir(), prefix))
  tempDirs.push(dir)
  return dir
}

function writeSyntheticMatrix(baseDir, aotRtDir) {
  for (const entry of REQUIRED_COMPILER_TARGETS) {
    const dir = join(baseDir, `home-${entry.target}`)
    mkdirSync(dir, { recursive: true })
    const content = Buffer.from(`synthetic-archive:${entry.target}:${entry.filename}\n`)
    const archivePath = join(dir, entry.filename)
    writeFileSync(archivePath, content)
    const digest = createHash('sha256').update(content).digest('hex')
    writeFileSync(join(dir, `${entry.filename}.sha256`), `${digest}  ${entry.filename}\n`)
  }

  if (aotRtDir) {
    mkdirSync(aotRtDir, { recursive: true })
    for (const entry of REQUIRED_AOT_RUNTIME_TARGETS) {
      writeFileSync(join(aotRtDir, entry.filename), Buffer.from(`synthetic-aot-rt:${entry.target}\n`))
    }
  }
}

afterEach(() => {
  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop(), { recursive: true, force: true })
  }
})

describe('release publisher fail-closed verification (#1062)', () => {
  test('verifies full 6-target unified home + 6-target libhome-aot-rt matrix and consumer dry-run (#1093, #1098)', () => {
    const work = makeTempDir('home-release-ok-')
    const binariesDir = join(work, 'home-binaries')
    const aotRtDir = join(work, 'aot-rt-archives')
    const proofPath = join(work, 'proof.json')
    writeSyntheticMatrix(binariesDir, aotRtDir)

    const rootPkg = JSON.parse(readFileSync(join(REPO_ROOT, 'package.json'), 'utf8'))
    const fakeSha = 'a'.repeat(40)

    const proof = verifyAndPrepareRelease({
      repoRoot: REPO_ROOT,
      binariesDir,
      aotRtDir,
      requireAotRt: true,
      tag: `v${rootPkg.version}`,
      expectedSha: fakeSha,
      sourceShaOverride: fakeSha,
      proofOutput: proofPath,
      dryRun: true,
      cleanupManifestOnDryRun: true,
      disablePantry: true,
    })

    expect(proof.packageName).toBe('@home-lang/home')
    expect(proof.version).toBe(rootPkg.version)
    expect(proof.tag).toBe(`v${rootPkg.version}`)
    expect(proof.sourceSha).toBe(fakeSha)
    expect(proof.dryRun).toBe(true)
    expect(proof.published).toBe(false)
    expect(proof.artifacts.length).toBe(12)
    expect(existsSync(proofPath)).toBe(true)
  })

  test('fails closed when targeting the private repository root', () => {
    const work = makeTempDir('home-release-root-')
    const binariesDir = join(work, 'home-binaries')
    writeSyntheticMatrix(binariesDir)

    expect(() =>
      verifyAndPrepareRelease({
        repoRoot: REPO_ROOT,
        packageDir: '.',
        binariesDir,
        sourceShaOverride: 'b'.repeat(40),
        dryRun: true,
      }),
    ).toThrow(/private repository root/i)
  })

  test('fails closed when substituting packages/action or packages/vscode-home', () => {
    const work = makeTempDir('home-release-sub-')
    const binariesDir = join(work, 'home-binaries')
    writeSyntheticMatrix(binariesDir)

    expect(() =>
      verifyAndPrepareRelease({
        repoRoot: REPO_ROOT,
        packageDir: 'packages/action',
        binariesDir,
        sourceShaOverride: 'b'.repeat(40),
        dryRun: true,
      }),
    ).toThrow(/Refusing to substitute/i)
  })

  test('fails closed on missing target archive', () => {
    const work = makeTempDir('home-release-missing-')
    const binariesDir = join(work, 'home-binaries')
    writeSyntheticMatrix(binariesDir)
    rmSync(join(binariesDir, 'home-linux-arm64', 'home-linux-arm64.tar.gz'))

    expect(() =>
      verifyAndPrepareRelease({
        repoRoot: REPO_ROOT,
        binariesDir,
        sourceShaOverride: 'c'.repeat(40),
        dryRun: true,
      }),
    ).toThrow(/Missing required compiler release archive for linux-arm64/i)
  })

  test('fails closed on corrupted SHA-256 digest', () => {
    const work = makeTempDir('home-release-sha-')
    const binariesDir = join(work, 'home-binaries')
    writeSyntheticMatrix(binariesDir)
    writeFileSync(
      join(binariesDir, 'home-darwin-arm64', 'home-darwin-arm64.tar.gz.sha256'),
      `${'0'.repeat(64)}  home-darwin-arm64.tar.gz\n`,
    )

    expect(() =>
      verifyAndPrepareRelease({
        repoRoot: REPO_ROOT,
        binariesDir,
        sourceShaOverride: 'd'.repeat(40),
        dryRun: true,
      }),
    ).toThrow(/SHA-256 mismatch for home-darwin-arm64\.tar\.gz/i)
  })

  test('fails closed on release tag / version mismatch', () => {
    const work = makeTempDir('home-release-tag-')
    const binariesDir = join(work, 'home-binaries')
    writeSyntheticMatrix(binariesDir)

    expect(() =>
      verifyAndPrepareRelease({
        repoRoot: REPO_ROOT,
        binariesDir,
        tag: 'v99.99.99',
        sourceShaOverride: 'e'.repeat(40),
        dryRun: true,
      }),
    ).toThrow(/Release tag mismatch/i)
  })

  test('fails closed on source SHA mismatch', () => {
    const work = makeTempDir('home-release-srcsha-')
    const binariesDir = join(work, 'home-binaries')
    writeSyntheticMatrix(binariesDir)

    expect(() =>
      verifyAndPrepareRelease({
        repoRoot: REPO_ROOT,
        binariesDir,
        expectedSha: '1'.repeat(40),
        sourceShaOverride: '2'.repeat(40),
        dryRun: true,
      }),
    ).toThrow(/Source SHA mismatch/i)
  })
})

describe('hermetic Linux JS/TS runtime release artifacts (#791)', () => {
  test('pinned manifest covers linux-x64, linux-arm64, darwin-arm64, darwin-x64 with checksum URLs', async () => {
    const manifest = loadNativeRuntimeManifest()
    expect(manifest.webkitVersion).toBe('cd821fecca0d39c8')
    for (const target of ['linux-x64', 'linux-arm64', 'darwin-arm64', 'darwin-x64']) {
      const dry = await fetchNativeRuntimeArtifact({ target, dryRun: true })
      expect(dry.dryRun).toBe(true)
      expect(dry.url).toContain(manifest.webkitVersion)
      expect(dry.checksumUrl).toBe(`${dry.url}.sha256`)
    }
  })

  test('verifyArtifactBytes passes on matching SHA-256 and fails closed on mismatch', () => {
    const payload = Buffer.from('home-linux-runtime-payload')
    const validHash = createHash('sha256').update(payload).digest('hex')
    expect(verifyArtifactBytes(payload, `${validHash}  bundle.tar.gz\n`, 'bundle.tar.gz')).toBe(validHash)
    expect(() => verifyArtifactBytes(payload, `${'0'.repeat(64)}  bundle.tar.gz\n`, 'bundle.tar.gz')).toThrow(
      /checksum mismatch/i,
    )
  })

  test('release workflow ships single unified home binary + 6-target libhome-aot-rt archives with zero home-app/home-tool (#1093, #1098)', () => {
    const workflow = readFileSync(join(REPO_ROOT, '.github/workflows/release.yml'), 'utf8')
    expect(workflow).not.toContain('~/Code/bun')
    expect(workflow).not.toContain('build-home-app-binaries')
    expect(workflow).not.toContain('home-app-linux-x64')
    // Every platform embeds the runtime: a `home` without it cannot launch a desktop app.
    expect(workflow).not.toContain('ship-js-runtime')
    expect(workflow.match(/zig-js-target: \S+-\S+/g)).toHaveLength(6)
    expect(workflow).toContain('-Dtool-js-engine=zig-js')
    expect(workflow).toContain('repository: zig-utils/zig-tls')
    expect(workflow).toContain('target: aarch64-macos.13.0')
    expect(workflow).toContain('build-home-aot-rt-archives')
    expect(workflow).toContain('libhome-aot-rt-linux-x64.tar.gz')
    expect(workflow).toContain('libhome-aot-rt-linux-arm64.tar.gz.sha256')
    expect(workflow).toContain('libhome-aot-rt-windows-arm64.tar.gz.sha256')
    expect(workflow).toContain('Verify Release JS/TS Runtime Smoke Test')
  })
})
