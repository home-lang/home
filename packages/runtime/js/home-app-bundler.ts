/**
 * Reusable bundler, optimizer, and standalone packer for Home's slim
 * `home-app` runtime (`home-lang/home`).
 *
 * Centralizes all generic desktop/CLI bundle optimizations so downstream apps
 * stay minimal:
 *   - Routes Node/Bun built-ins directly to `home-app`'s native `globalThis.__home_require`
 *   - Deduplicates nested `node_modules` copies via `package.json` `exports`
 *   - Replaces heavy third-party packages with native-backed shims (`hash-wasm`, `bunfig`)
 *   - Prunes configurable server/cloud/codec packages and relative subpaths
 *   - Packs standalone `HOMEAPP1` binaries with CRC32 and Windows PE GUI patching
 */
import { Buffer } from 'node:buffer'
import { createHash } from 'node:crypto'
import * as fs from 'node:fs'
import * as path from 'node:path'
import process from 'node:process'
import { gzipSync } from 'node:zlib'

export type HomeAppTarget = 'darwin-arm64' | 'linux-x64' | 'windows-x64'

export interface HomeAppAsset {
  readonly filename: string
  readonly url: string
  readonly sha256: string
}

export const HOME_APP_TRAILER_MAGIC = Buffer.from('HOMEAPP1', 'ascii')
export const HOME_APP_TRAILER_MAGIC_GZ = Buffer.from('HOMEAPP2', 'ascii')
export const HOME_APP_TRAILER_MAGIC_ZSTD = Buffer.from('HOMEAPP3', 'ascii')
export const HOME_APP_TRAILER_SIZE = 20 // [u64 len][u32 crc32][8-byte magic]

export const HOME_APP_BUILTIN_FILTER = /^(?:node:|bun$|bun:|fs$|fs\/promises$|path$|path\/posix$|path\/win32$|os$|process$|crypto$|child_process$|events$|url$|util$|util\/types$|stream$|stream\/consumers$|stream\/promises$|zlib$|tty$|readline$|buffer$|http$|https$|http2$|net$|tls$|dns$|dns\/promises$|dgram$|cluster$|assert$|assert\/strict$|querystring$|string_decoder$|timers$|timers\/promises$|async_hooks$|module$|perf_hooks$|worker_threads$|diagnostics_channel$|v8$|vm$|inspector$|punycode$|constants$)/

/**
 * Lightweight native-backed replacements for heavy third-party packages whose
 * runtime needs are already covered by `home-app`'s native builtins.
 */
export const HOME_APP_DEFAULT_PACKAGE_SHIMS: Record<string, string> = {
  'hash-wasm': [
    'const { createHash } = globalThis.__home_require("node:crypto");',
    'const digestHex = (alg) => async (data) => {',
    '  const input = typeof data === "string" ? data : Buffer.from(data instanceof Uint8Array ? data : new Uint8Array(data));',
    '  return createHash(alg).update(input).digest("hex");',
    '};',
    'const makeHasher = (alg) => async () => {',
    '  let h = createHash(alg);',
    '  return {',
    '    init() { h = createHash(alg); return this; },',
    '    update(data) { h.update(typeof data === "string" ? data : Buffer.from(data instanceof Uint8Array ? data : new Uint8Array(data))); return this; },',
    '    digest(outputType) { return outputType === "binary" ? new Uint8Array(h.digest()) : h.digest("hex"); },',
    '  };',
    '};',
    'module.exports = {',
    '  md5: digestHex("md5"),',
    '  sha1: digestHex("sha1"),',
    '  sha256: digestHex("sha256"),',
    '  sha512: digestHex("sha512"),',
    '  createMD5: makeHasher("md5"),',
    '  createSHA1: makeHasher("sha1"),',
    '  createSHA256: makeHasher("sha256"),',
    '  createSHA512: makeHasher("sha512"),',
    '};',
  ].join('\n'),
  'bunfig': [
    'async function loadConfig(options) { return (options && options.defaultConfig) || {}; }',
    'module.exports = { loadConfig, config: loadConfig, default: { loadConfig, config: loadConfig } };',
  ].join('\n'),
}

export const PRUNED_MODULE_SHIM = [
  'const noop = () => {};',
  'const noopAsync = async () => ({});',
  'const proxy = new Proxy(function () { return {}; }, {',
  '  get(_t, prop) {',
  '    if (prop === "__esModule") return true;',
  '    if (prop === "default") return proxy;',
  '    if (prop === "then") return undefined;',
  '    return proxy;',
  '  },',
  '  apply() { return {}; },',
  '  construct() { return {}; },',
  '});',
  'module.exports = proxy;',
  'module.exports.default = proxy;',
  'module.exports.noop = noop;',
  'module.exports.noopAsync = noopAsync;',
].join('\n')

export interface CanonicalPackageRule {
  readonly name: string
  /** Optional relative candidate directories under `root` checked in order. */
  readonly candidates?: readonly string[]
  /** Optional subpath override when a bare root import is encountered (e.g. `'codecs'` for `ts-images`). */
  readonly defaultSubpath?: string
}

export interface PruneRelativeRule {
  readonly importerIncludes: string
  readonly filter: RegExp
}

export interface BundleForHomeAppOptions {
  readonly minify?: boolean
  readonly root?: string
  /** Optional per-builtin override shims (rarely needed on home-app >= 0.3.4). */
  readonly builtinShims?: Record<string, string>
  /** Native-backed third-party package shims; defaults to `HOME_APP_DEFAULT_PACKAGE_SHIMS`. */
  readonly packageShims?: Record<string, string>
  /** Package names or regexes to prune to a lightweight proxy no-op. */
  readonly prunePackages?: readonly (string | RegExp)[]
  /** Relative import prune rules scoped by importer substring. */
  readonly pruneRelative?: readonly PruneRelativeRule[]
  /** Packages to deduplicate onto a single canonical `node_modules` copy. */
  readonly dedupePackages?: readonly CanonicalPackageRule[]
  /** Optional extra prelude code prepended before the bundled entry. */
  readonly prelude?: string
}

export function sha256File(filePath: string): string {
  const hash = createHash('sha256')
  hash.update(fs.readFileSync(filePath))
  return hash.digest('hex')
}

export function resolveCanonicalPackageFile(pkgDir: string, subpath: string | undefined): string | undefined {
  const pkgJsonPath = path.join(pkgDir, 'package.json')
  if (!fs.existsSync(pkgJsonPath)) return undefined
  const pkg = JSON.parse(fs.readFileSync(pkgJsonPath, 'utf8')) as {
    main?: string
    module?: string
    exports?: Record<string, string | { import?: string, default?: string }>
  }
  const key = subpath ? `./${subpath}` : '.'
  const pickTarget = (entry: string | { import?: string, default?: string } | undefined): string | undefined => {
    if (typeof entry === 'string') return entry
    if (entry && typeof entry === 'object') return entry.import ?? entry.default
    return undefined
  }
  let target = pickTarget(pkg.exports?.[key])
  if (!target && subpath && pkg.exports?.['./*']) {
    const pattern = pickTarget(pkg.exports['./*'])
    if (pattern) target = pattern.replace('*', subpath)
  }
  if (!target && !subpath) target = pkg.module ?? pkg.main
  if (!target) return undefined
  const resolved = path.join(pkgDir, target)
  return fs.existsSync(resolved) ? resolved : undefined
}

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

/**
 * Bundle a TypeScript/JavaScript entrypoint into a single minified ESM/IIFE
 * bundle ready to execute directly under `home-app` on macOS, Linux, or Windows.
 */
export async function bundleForHomeApp(
  entrypoint: string,
  virtualOutfile: string,
  options: BundleForHomeAppOptions = {},
): Promise<string> {
  const root = options.root ?? process.cwd()
  const builtinShims = options.builtinShims ?? {}
  const packageShims = options.packageShims ?? HOME_APP_DEFAULT_PACKAGE_SHIMS
  const packageShimNames = Object.keys(packageShims)
  const packageShimFilter = packageShimNames.length > 0
    ? new RegExp(`^(?:${packageShimNames.map(escapeRegExp).join('|')})$`)
    : undefined

  const pruneStrings = (options.prunePackages ?? []).filter((p): p is string => typeof p === 'string')
  const pruneRegexes = (options.prunePackages ?? []).filter((p): p is RegExp => p instanceof RegExp)
  const pruneStringFilter = pruneStrings.length > 0
    ? new RegExp(`^(?:${pruneStrings.map(name => `${escapeRegExp(name)}(?:/.*)?`).join('|')})$`)
    : undefined

  const canonicalPackages = (options.dedupePackages ?? []).flatMap((rule) => {
    const candidates = rule.candidates?.length
      ? rule.candidates.map(rel => path.isAbsolute(rel) ? rel : path.join(root, rel))
      : [path.join(root, 'node_modules', rule.name)]
    const dir = candidates.find(candidate => fs.existsSync(path.join(candidate, 'package.json')))
    return dir ? [{ ...rule, dir }] : []
  })

  const built = await Bun.build({
    entrypoints: [entrypoint],
    target: 'browser',
    format: 'esm',
    minify: options.minify ?? true,
    define: {
      'import.meta.url': JSON.stringify(`file:///${virtualOutfile.replace(/\\/g, '/').replace(/^\/+/, '')}`),
      'import.meta.dir': JSON.stringify(path.dirname(virtualOutfile)),
      'import.meta.path': JSON.stringify(virtualOutfile),
      'import.meta.main': 'false',
    },
    plugins: [{
      name: 'home-app-bundler',
      setup(build) {
        build.onResolve({ filter: HOME_APP_BUILTIN_FILTER }, args => ({
          path: args.path,
          namespace: 'home-app-builtin',
        }))
        build.onLoad({ filter: /.*/, namespace: 'home-app-builtin' }, args => ({
          contents: builtinShims[args.path] ?? `module.exports = (globalThis.__home_require || globalThis.__zigjs_require)(${JSON.stringify(args.path)});`,
          loader: 'js',
        }))
        if (packageShimFilter) {
          build.onResolve({ filter: packageShimFilter }, args => ({
            path: args.path,
            namespace: 'home-app-pkg-shim',
          }))
          build.onLoad({ filter: /.*/, namespace: 'home-app-pkg-shim' }, args => ({
            contents: packageShims[args.path] ?? PRUNED_MODULE_SHIM,
            loader: 'js',
          }))
        }
        if (pruneStringFilter) {
          build.onResolve({ filter: pruneStringFilter }, args => ({
            path: args.path,
            namespace: 'home-app-pruned',
          }))
        }
        for (const regex of pruneRegexes) {
          build.onResolve({ filter: regex }, args => ({
            path: args.path,
            namespace: 'home-app-pruned',
          }))
        }
        for (const rule of options.pruneRelative ?? []) {
          build.onResolve({ filter: rule.filter }, (args) => {
            const normalized = args.importer.replace(/\\/g, '/')
            if (normalized.includes(rule.importerIncludes)) {
              return { path: args.path, namespace: 'home-app-pruned' }
            }
            return undefined
          })
        }
        build.onLoad({ filter: /.*/, namespace: 'home-app-pruned' }, () => ({
          contents: PRUNED_MODULE_SHIM,
          loader: 'js',
        }))
        for (const pkg of canonicalPackages) {
          const escaped = escapeRegExp(pkg.name)
          build.onResolve({ filter: new RegExp(`^${escaped}(?:/(.*))?$`) }, (args) => {
            const subpath = args.path === pkg.name ? undefined : args.path.slice(pkg.name.length + 1)
            const resolved = !subpath && pkg.defaultSubpath
              ? (resolveCanonicalPackageFile(pkg.dir, pkg.defaultSubpath) ?? resolveCanonicalPackageFile(pkg.dir, undefined))
              : resolveCanonicalPackageFile(pkg.dir, subpath)
            return resolved ? { path: resolved } : undefined
          })
        }
      },
    }],
  })
  if (!built.success) {
    throw new Error(`Bundling ${entrypoint} for home-app failed: ${built.logs.map(l => l.message).join('; ')}`)
  }
  const output = built.outputs[0]
  if (!output) {
    throw new Error(`Bundling ${entrypoint} for home-app produced no output.`)
  }

  const rawCode = (await output.text())
    .replace(/^#![^\n]*\n/, '')
    .replace(/\bimport\s+([$\w]+)\s+from\s*["'](?:node:)?process["'];?/g, 'const $1=globalThis.process;')
    .replace(/\bimport\.meta\.require\b/g, '(globalThis.__home_require||globalThis.__zigjs_require)')
    .replace(/\bimport\.meta\.resolve\b/g, '(s=>s)')
  const prelude = options.prelude ? `${options.prelude}\n` : ''
  return `(async () => {\n${prelude}${rawCode}\n})().catch(e => { console.error(e && e.stack ? e.stack : String(e)); process.exit(1); });\n`
}

export async function resolveHomeAppRuntime(
  target: HomeAppTarget,
  assets: Record<HomeAppTarget, HomeAppAsset>,
  tag: string,
  options: { root?: string, cacheDir?: string, verifyEnvHash?: boolean } = {},
): Promise<string> {
  const asset = assets[target]
  const targetEnvKey = `HOME_APP_RUNTIME_${target.toUpperCase().replace(/-/g, '_')}`
  const envOverride = [
    process.env[targetEnvKey],
    process.env.HOME_APP_RUNTIME,
    process.env.ZIG_JS_RUNTIME,
  ].find((candidate): candidate is string => Boolean(candidate && candidate.trim()))

  if (envOverride) {
    const resolved = path.resolve(envOverride.trim())
    if (!fs.existsSync(resolved)) {
      throw new Error(`Configured home-app runtime does not exist: ${resolved}`)
    }
    if (options.verifyEnvHash) {
      const actual = sha256File(resolved)
      if (actual !== asset.sha256) {
        throw new Error(`SHA-256 mismatch for ${resolved}: expected ${asset.sha256}, got ${actual}`)
      }
    }
    return resolved
  }

  const root = options.root ?? process.cwd()
  const cacheDir = options.cacheDir ?? path.join(root, 'storage/framework/cache/home-app', tag)
  const cached = path.join(cacheDir, asset.filename)

  if (fs.existsSync(cached)) {
    const actual = sha256File(cached)
    if (actual === asset.sha256) {
      if (process.platform !== 'win32' && !cached.endsWith('.exe')) {
        fs.chmodSync(cached, 0o755)
      }
      return cached
    }
    fs.rmSync(cached, { force: true })
  }

  fs.mkdirSync(cacheDir, { recursive: true })
  const response = await fetch(asset.url, { redirect: 'follow' })
  if (!response.ok) {
    throw new Error(`Could not download ${asset.url}: HTTP ${response.status}`)
  }

  const bytes = Buffer.from(await response.arrayBuffer())
  const actual = createHash('sha256').update(bytes).digest('hex')
  if (actual !== asset.sha256) {
    throw new Error(`SHA-256 mismatch for ${asset.url}: expected ${asset.sha256}, got ${actual}`)
  }

  const tmp = `${cached}.${process.pid}.tmp`
  fs.writeFileSync(tmp, bytes)
  if (process.platform !== 'win32' && !cached.endsWith('.exe')) {
    fs.chmodSync(tmp, 0o755)
  }
  fs.renameSync(tmp, cached)
  return cached
}

const CRC32_TABLE = (() => {
  const table = new Uint32Array(256)
  for (let i = 0; i < 256; i++) {
    let c = i
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1)
    table[i] = c >>> 0
  }
  return table
})()

export function crc32(data: Uint8Array): number {
  let c = 0xFFFFFFFF
  for (let i = 0; i < data.length; i++) c = CRC32_TABLE[(c ^ data[i]!) & 0xFF]! ^ (c >>> 8)
  return (c ^ 0xFFFFFFFF) >>> 0
}

export function patchPeSubsystemGui(bytes: Buffer): boolean {
  if (bytes.length < 0x40 || bytes[0] !== 0x4D || bytes[1] !== 0x5A) return false
  const peOff = bytes.readUInt32LE(0x3C)
  if (peOff + 24 + 70 > bytes.length) return false
  if (bytes[peOff] !== 0x50 || bytes[peOff + 1] !== 0x45 || bytes[peOff + 2] !== 0 || bytes[peOff + 3] !== 0) return false
  const optOff = peOff + 24
  const magic = bytes.readUInt16LE(optOff)
  if (magic !== 0x10B && magic !== 0x20B) return false
  bytes.writeUInt16LE(2, optOff + 68)
  bytes.writeUInt32LE(0, optOff + 64)
  return true
}

export function writeStandaloneHomeApp(
  runtimeBinaryPath: string,
  bundleJs: string | Uint8Array,
  outputPath: string,
  options: { windowsGui?: boolean, compress?: boolean | 'gzip' | 'zstd' } = {},
): void {
  let runtime = Buffer.from(fs.readFileSync(runtimeBinaryPath))
  if (runtime.length >= HOME_APP_TRAILER_SIZE) {
    const tailMagic = runtime.subarray(runtime.length - 8)
    if (
      tailMagic.equals(HOME_APP_TRAILER_MAGIC)
      || tailMagic.equals(HOME_APP_TRAILER_MAGIC_GZ)
      || tailMagic.equals(HOME_APP_TRAILER_MAGIC_ZSTD)
      || tailMagic.toString('ascii') === 'ZIGJSAPP'
    ) {
      const prevLen = Number(runtime.readBigUInt64LE(runtime.length - HOME_APP_TRAILER_SIZE))
      if (prevLen >= 0 && prevLen + HOME_APP_TRAILER_SIZE <= runtime.length) {
        runtime = runtime.subarray(0, runtime.length - HOME_APP_TRAILER_SIZE - prevLen)
      }
    }
  }
  if (options.windowsGui) patchPeSubsystemGui(runtime)
  const rawPayload = typeof bundleJs === 'string' ? Buffer.from(bundleJs, 'utf8') : Buffer.from(bundleJs)
  const mode = options.compress === 'zstd' ? 'zstd' : options.compress ? 'gzip' : 'none'
  const payload = mode === 'zstd'
    ? Buffer.from(Bun.zstdCompressSync(rawPayload, { level: 19 }))
    : mode === 'gzip'
      ? Buffer.from(gzipSync(rawPayload, { level: 9 }))
      : rawPayload
  const magic = mode === 'zstd'
    ? HOME_APP_TRAILER_MAGIC_ZSTD
    : mode === 'gzip'
      ? HOME_APP_TRAILER_MAGIC_GZ
      : HOME_APP_TRAILER_MAGIC
  const trailer = Buffer.alloc(HOME_APP_TRAILER_SIZE)
  trailer.writeBigUInt64LE(BigInt(payload.length), 0)
  trailer.writeUInt32LE(crc32(payload), 8)
  magic.copy(trailer, 12)
  fs.mkdirSync(path.dirname(outputPath), { recursive: true })
  fs.writeFileSync(outputPath, Buffer.concat([runtime, payload, trailer]))
  if (process.platform !== 'win32' && !outputPath.endsWith('.exe')) {
    fs.chmodSync(outputPath, 0o755)
  }
}
