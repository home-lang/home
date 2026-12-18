import { describe, expect, test } from 'bun:test'
import { spawn } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

describe('Wave 5 compat: YAML.stringify, Bun.resolveSync, Transpiler.scan, dot imports, --tsconfig-override/--eval, fs ENOENT, Blob.stream, child.stdin.once', () => {
  test('Bun.YAML.stringify matches block and flow YAML formatting', () => {
    const workflow = { name: 'demo', jobs: { build: { 'runs-on': 'ubuntu-latest' } } }
    expect(Bun.YAML.stringify(workflow, null, 2)).toBe(
      'name: demo\njobs:\n  build:\n    runs-on: ubuntu-latest',
    )
    expect(Bun.YAML.stringify({ a: 1, b: [2, 3] })).toBe('{a: 1,b: [2,3]}')

    const complex = {
      a: [1, 'two', true, false, null, { nested: 'x: y', empty: '', numStr: '123', boolStr: 'true' }],
      emptyObj: {},
      emptyArr: [],
    }
    const serialized = Bun.YAML.stringify(complex, null, 2)
    expect(Bun.YAML.parse(serialized)).toEqual(complex)
  })

  test('Bun.resolveSync and Bun.resolve handle builtins, directories, and files', async () => {
    expect(Bun.resolveSync('node:fs', __dirname)).toBe('node:fs')
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-resolve-sync-'))
    try {
      const target = path.join(dir, 'helper.ts')
      fs.writeFileSync(target, 'export const v = 1\n')
      const resolved = Bun.resolveSync('./helper', dir)
      expect(fs.realpathSync(resolved)).toBe(fs.realpathSync(target))
      const resolvedAsync = await Bun.resolve('./helper', dir)
      expect(fs.realpathSync(resolvedAsync)).toBe(fs.realpathSync(target))
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('Bun.Transpiler.scan reports syntax errors with line/column position', () => {
    const transpiler = new Bun.Transpiler({ loader: 'ts' })
    expect(() => transpiler.scan('export const ok = 1\n')).not.toThrow()
    let caught: any = null
    try {
      transpiler.scan('export function broken( {\n  return 1\n')
    } catch (err) {
      caught = err
    }
    expect(caught).toBeInstanceOf(Error)
    const firstErr = Array.isArray(caught?.errors) && caught.errors.length > 0 ? caught.errors[0] : caught
    expect(firstErr?.position?.line).toBe(2)
    expect(firstErr?.position?.column).toBeGreaterThan(0)
  })

  test('compat ESM supports dot directory imports (from ".")', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-dot-import-'))
    try {
      fs.writeFileSync(path.join(dir, 'index.ts'), 'export const greeting = "from-dot-index"\n')
      fs.writeFileSync(path.join(dir, 'consumer.ts'), 'import { greeting } from "."\nexport const out = greeting\n')
      const mod = await import(pathToFileURL(path.join(dir, 'consumer.ts')).href)
      expect(mod.out).toBe('from-dot-index')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('CLI --eval honors bun export condition and --tsconfig-override with static imports + TLA', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'home-eval-cond-'))
    try {
      const pkg = path.join(dir, 'node_modules', 'cond-fixture')
      fs.mkdirSync(pkg, { recursive: true })
      fs.writeFileSync(
        path.join(pkg, 'package.json'),
        JSON.stringify({
          name: 'cond-fixture',
          type: 'module',
          exports: { '.': { types: './index.d.ts', bun: './bun.js', import: './import.js', default: './default.js' } },
        }),
      )
      for (const name of ['bun', 'import', 'default']) {
        fs.writeFileSync(path.join(pkg, `${name}.js`), `export default '${name}'\n`)
      }

      const condRes = Bun.spawnSync(
        [process.execPath, '--eval', "console.log((await import('cond-fixture')).default)"],
        { cwd: dir, stdout: 'pipe', stderr: 'pipe' },
      )
      expect(condRes.exitCode).toBe(0)
      expect(condRes.stdout.toString().trim()).toBe('bun')

      fs.mkdirSync(path.join(dir, 'lib'), { recursive: true })
      fs.writeFileSync(path.join(dir, 'lib/mod.ts'), 'export const tag = "from-override"\n')
      const overrideCfg = path.join(dir, 'custom.tsconfig.json')
      fs.writeFileSync(
        overrideCfg,
        JSON.stringify({ compilerOptions: { paths: { '@custom/mod': ['./lib/mod.ts'] } } }),
      )
      const ovRes = Bun.spawnSync(
        [
          process.execPath,
          '--tsconfig-override',
          overrideCfg,
          '--eval',
          "import { tag } from '@custom/mod'; const v = await Promise.resolve(tag); console.log(v);",
        ],
        { cwd: dir, stdout: 'pipe', stderr: 'pipe' },
      )
      expect(ovRes.exitCode).toBe(0)
      expect(ovRes.stdout.toString().trim()).toBe('from-override')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('fs ENOENT errors include POSIX no such file or directory description', async () => {
    const missing = path.join(os.tmpdir(), `definitely-missing-${Date.now()}-${Math.random()}`)
    expect(() => fs.readFileSync(missing)).toThrow(/no such file/)
    await expect(fs.promises.open(missing, 'r')).rejects.toThrow(/no such file/)
  })

  test('Blob.prototype.stream yields blob bytes via ReadableStream', async () => {
    const blob = new Blob(['hello ', 'stream'])
    expect(typeof blob.stream).toBe('function')
    const reader = blob.stream().getReader()
    const chunks: Uint8Array[] = []
    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      if (value) chunks.push(value)
    }
    expect(Buffer.concat(chunks).toString('utf8')).toBe('hello stream')
  })

  test('child_process spawn stdin exposes EventEmitter once/on methods', async () => {
    const child = spawn(process.execPath, ['-e', 'process.exit(0)'], { stdio: ['pipe', 'pipe', 'pipe'] })
    expect(child.stdin).toBeTruthy()
    expect(typeof child.stdin!.once).toBe('function')
    child.stdin!.once('error', () => {})
    child.stdin!.end()
    await new Promise<void>(resolve => child.once('close', () => resolve()))
  })
})
