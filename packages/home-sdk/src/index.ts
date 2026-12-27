import { existsSync, readFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import { homedir } from 'node:os'
import { basename, dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

export type HomeCompilerTarget =
  | 'linux-x64'
  | 'linux-arm64'
  | 'darwin-x64'
  | 'darwin-arm64'
  | 'windows-x64'
  | 'windows-arm64'

export type AotRuntimeTarget =
  | 'linux-x64'
  | 'linux-arm64'
  | 'darwin-x64'
  | 'darwin-arm64'
  | 'windows-x64'
  | 'windows-arm64'

export interface ReleaseArtifactEntry {
  kind: 'compiler' | 'aot-rt'
  target: string
  filename: string
  sha256: string
  size: number
}

export interface ReleaseManifest {
  packageName: string
  version: string
  tag: string
  sourceSha: string
  repository: string
  artifacts: ReleaseArtifactEntry[]
}

export const REQUIRED_COMPILER_TARGETS: readonly HomeCompilerTarget[] = [
  'linux-x64',
  'linux-arm64',
  'darwin-x64',
  'darwin-arm64',
  'windows-x64',
  'windows-arm64',
] as const

export const REQUIRED_AOT_RUNTIME_TARGETS: readonly AotRuntimeTarget[] = [
  'linux-x64',
  'linux-arm64',
  'darwin-x64',
  'darwin-arm64',
  'windows-x64',
  'windows-arm64',
] as const

const PACKAGE_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..')

export function getPackageVersion(): string {
  const pkgPath = join(PACKAGE_ROOT, 'package.json')
  const pkg = JSON.parse(readFileSync(pkgPath, 'utf8')) as { version?: string }
  if (!pkg.version) {
    throw new Error(`Missing version in ${pkgPath}`)
  }
  return pkg.version
}

export function resolveHostTarget(
  platform: NodeJS.Platform = process.platform,
  arch: string = process.arch,
): HomeCompilerTarget {
  const osPart = platform === 'darwin'
    ? 'darwin'
    : platform === 'linux'
      ? 'linux'
      : platform === 'win32'
        ? 'windows'
        : null
  const archPart = arch === 'x64' || arch === 'x86_64'
    ? 'x64'
    : arch === 'arm64' || arch === 'aarch64'
      ? 'arm64'
      : null

  if (!osPart || !archPart) {
    throw new Error(`Unsupported platform/arch combination: ${platform}/${arch}`)
  }

  return `${osPart}-${archPart}` as HomeCompilerTarget
}

export function compilerArchiveName(target: HomeCompilerTarget): string {
  const ext = target.startsWith('windows-') ? 'zip' : 'tar.gz'
  return `home-${target}.${ext}`
}

export function aotRuntimeArchiveName(target: AotRuntimeTarget): string {
  return `libhome-aot-rt-${target}.tar.gz`
}

const COMPILER_TARGET_TO_ZIG_TRIPLE: Record<HomeCompilerTarget, string> = {
  'linux-x64': 'x86_64-linux-gnu',
  'linux-arm64': 'aarch64-linux-gnu',
  'darwin-x64': 'x86_64-macos',
  'darwin-arm64': 'aarch64-macos',
  'windows-x64': 'x86_64-windows-msvc',
  'windows-arm64': 'aarch64-windows-msvc',
}

export function compileAot(
  entrypoint: string,
  options: { outfile?: string, target?: HomeCompilerTarget, trim?: boolean, binaryPath?: string, cwd?: string } = {},
): RunHomeResult {
  const args = ['compile']
  if (options.outfile) args.push('-o', options.outfile)
  if (options.target) {
    const zigTriple = COMPILER_TARGET_TO_ZIG_TRIPLE[options.target]
    if (!zigTriple) {
      throw new Error(`Unsupported Home compiler target: ${String(options.target)}`)
    }
    args.push('--target', zigTriple)
  }
  if (options.trim === false) {
    args.push('--trim=off')
  } else {
    args.push('--trim')
  }
  args.push('--', entrypoint)
  return runHome(args, { binaryPath: options.binaryPath, cwd: options.cwd })
}

export function readReleaseManifest(manifestPath: string = join(PACKAGE_ROOT, 'release-manifest.json')): ReleaseManifest {
  if (!existsSync(manifestPath)) {
    throw new Error(`Release manifest not found at ${manifestPath}`)
  }
  const parsed = JSON.parse(readFileSync(manifestPath, 'utf8')) as ReleaseManifest
  verifyReleaseManifest(parsed)
  return parsed
}

export function verifyReleaseManifest(manifest: ReleaseManifest): void {
  if (manifest.packageName !== '@home-lang/home') {
    throw new Error(`Unexpected packageName in release manifest: ${String(manifest.packageName)}`)
  }
  if (!/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/.test(manifest.version)) {
    throw new Error(`Invalid version in release manifest: ${String(manifest.version)}`)
  }
  if (manifest.tag !== `v${manifest.version}`) {
    throw new Error(`Release manifest tag ${manifest.tag} does not match version ${manifest.version}`)
  }
  if (!/^[0-9a-f]{40}$/i.test(manifest.sourceSha)) {
    throw new Error(`Invalid sourceSha in release manifest: ${String(manifest.sourceSha)}`)
  }
  if (!Array.isArray(manifest.artifacts) || manifest.artifacts.length === 0) {
    throw new Error('Release manifest contains no artifacts')
  }

  const compilerTargets = new Set<string>()
  const aotRuntimeTargets = new Set<string>()
  const seenKeys = new Set<string>()
  for (const artifact of manifest.artifacts) {
    if (
      typeof artifact.filename !== 'string'
      || !artifact.filename
      || artifact.filename === '.'
      || artifact.filename === '..'
      || artifact.filename.includes('/')
      || artifact.filename.includes('\\')
      || artifact.filename.includes('\0')
      || artifact.filename.includes('..')
      || basename(artifact.filename) !== artifact.filename
    ) {
      throw new Error(`Invalid artifact filename in release manifest: ${String(artifact.filename)}`)
    }
    if (artifact.kind !== 'compiler' && artifact.kind !== 'aot-rt') {
      throw new Error(`Unknown artifact kind in release manifest: ${String(artifact.kind)}`)
    }
    const key = `${artifact.kind}:${artifact.target}`
    if (seenKeys.has(key)) {
      throw new Error(`Duplicate artifact entry in release manifest: ${key}`)
    }
    seenKeys.add(key)
    if (!/^[0-9a-f]{64}$/i.test(artifact.sha256)) {
      throw new Error(`Invalid sha256 digest for ${artifact.filename}`)
    }
    if (typeof artifact.size !== 'number' || !Number.isFinite(artifact.size) || artifact.size <= 0) {
      throw new Error(`Invalid artifact size for ${artifact.filename}`)
    }
    if (artifact.kind === 'compiler') {
      compilerTargets.add(artifact.target)
    } else {
      aotRuntimeTargets.add(artifact.target)
    }
  }

  for (const target of REQUIRED_COMPILER_TARGETS) {
    if (!compilerTargets.has(target)) {
      throw new Error(`Release manifest is missing required compiler target: ${target}`)
    }
  }
  if (aotRuntimeTargets.size > 0) {
    for (const target of REQUIRED_AOT_RUNTIME_TARGETS) {
      if (!aotRuntimeTargets.has(target)) {
        throw new Error(`Release manifest is missing required AOT runtime target: ${target}`)
      }
    }
  }
}

function getUserHomeDir(): string | undefined {
  return process.env.HOME || process.env.USERPROFILE || homedir() || undefined
}

export function resolveHomeBinary(options: { binaryPath?: string } = {}): string {
  if (options.binaryPath !== undefined) {
    if (!options.binaryPath || !existsSync(options.binaryPath)) {
      throw new Error(`Explicit Home binaryPath does not exist: ${String(options.binaryPath)}`)
    }
    return options.binaryPath
  }

  const ext = process.platform === 'win32' ? '.exe' : ''
  const userHome = getUserHomeDir()
  const candidates = [
    process.env.HOME_BIN_PATH,
    process.env.HOME_BIN_DIR ? join(process.env.HOME_BIN_DIR, `home${ext}`) : undefined,
    userHome ? join(userHome, '.home', 'bin', `home${ext}`) : undefined,
    join(PACKAGE_ROOT, 'bin', `home-native${ext}`),
  ].filter((value): value is string => Boolean(value))

  for (const candidate of candidates) {
    if (existsSync(candidate)) {
      return candidate
    }
  }

  throw new Error(
    `Native Home binary not found. Checked: ${candidates.join(', ')}. Install via install.sh or set HOME_BIN_PATH.`,
  )
}

export interface RunHomeResult {
  exitCode: number
  stdout: string
  stderr: string
}

export function runHome(args: readonly string[], options: { binaryPath?: string, cwd?: string } = {}): RunHomeResult {
  const bin = resolveHomeBinary({ binaryPath: options.binaryPath })
  const result = spawnSync(bin, [...args], {
    cwd: options.cwd,
    encoding: 'utf8',
  })
  if (result.error) {
    throw result.error
  }
  return {
    exitCode: result.status ?? 1,
    stdout: result.stdout ?? '',
    stderr: result.stderr ?? '',
  }
}

export interface EditConfigSourceOptions {
  source: string
  path: readonly string[]
  value: string
  exportName?: string
  binaryPath?: string
}

export interface EditConfigSourceResult {
  source: string
  changed: boolean
}

export function resolveHomeTscBinary(options: { binaryPath?: string } = {}): { bin: string, prefixArgs: string[] } {
  if (options.binaryPath !== undefined) {
    if (!options.binaryPath || !existsSync(options.binaryPath)) {
      throw new Error(`Explicit Home tsc binaryPath does not exist: ${String(options.binaryPath)}`)
    }
    return { bin: options.binaryPath, prefixArgs: [] }
  }

  const ext = process.platform === 'win32' ? '.exe' : ''
  const userHome = getUserHomeDir()
  const tscCandidates = [
    process.env.HOME_TSC_BIN_PATH,
    process.env.HOME_BIN_DIR ? join(process.env.HOME_BIN_DIR, `home-tsc${ext}`) : undefined,
    userHome ? join(userHome, '.home', 'bin', `home-tsc${ext}`) : undefined,
  ].filter((value): value is string => Boolean(value))

  for (const candidate of tscCandidates) {
    if (existsSync(candidate)) {
      return { bin: candidate, prefixArgs: [] }
    }
  }

  return { bin: resolveHomeBinary(), prefixArgs: ['tsc'] }
}

/**
 * Source-preserving TypeScript configuration edit via Home's native frontend (#977).
 * Performs no file I/O and evaluates no user modules; callers own atomic persistence.
 */
export function editConfigSource(options: EditConfigSourceOptions): EditConfigSourceResult {
  const { bin, prefixArgs } = resolveHomeTscBinary({ binaryPath: options.binaryPath })
  const payload = JSON.stringify({
    source: options.source,
    path: options.path,
    value: options.value,
    ...(options.exportName ? { exportName: options.exportName } : {}),
  })
  const result = spawnSync(bin, [...prefixArgs, '--edit-config-source'], {
    input: payload,
    encoding: 'utf8',
    timeout: 30_000,
    maxBuffer: 32 * 1024 * 1024,
  })
  if (result.error) {
    throw result.error
  }
  const stdout = (result.stdout ?? '').trim()
  if (!stdout) {
    throw new Error(`Native config editor returned no output (exit ${result.status ?? 1}): ${result.stderr ?? ''}`)
  }
  let parsed: { ok: boolean, source?: string, error?: string }
  try {
    parsed = JSON.parse(stdout) as { ok: boolean, source?: string, error?: string }
  } catch (err) {
    throw new Error(
      `Native config editor returned invalid JSON (exit ${result.status ?? 1}): ${err instanceof Error ? err.message : String(err)}; stderr=${result.stderr ?? ''}`,
    )
  }
  if (!parsed.ok || typeof parsed.source !== 'string') {
    throw new Error(`Config source edit failed: ${parsed.error ?? `exit ${result.status ?? 1}`}`)
  }
  return {
    source: parsed.source,
    changed: parsed.source !== options.source,
  }
}
