import { describe, expect, test } from 'bun:test'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix))
}

describe('Bun.build()', () => {
  test('bundles multi-file TypeScript ESM with named, default, and star exports', async () => {
    const dir = makeTempDir('home-bun-build-esm-')
    try {
      fs.mkdirSync(path.join(dir, 'src'), { recursive: true })
      fs.writeFileSync(
        path.join(dir, 'src/math.ts'),
        'export type Num = number;\nexport const PI: Num = 3.14;\nexport function add(a: number, b: number): number { return a + b; }\n',
      )
      fs.writeFileSync(
        path.join(dir, 'src/index.ts'),
        'import { add } from "./math";\nexport * from "./math";\nexport default function run(x: number): number { return add(x, 10); }\nexport const VERSION: string = "1.0.0";\n',
      )

      const outdir = path.join(dir, 'dist')
      const res = await Bun.build({
        entrypoints: [path.join(dir, 'src/index.ts')],
        outdir,
        target: 'bun',
        format: 'esm',
      })

      expect(res.success).toBe(true)
      expect(res.logs.length).toBe(0)
      expect(res.outputs.length).toBe(1)

      const artifact = res.outputs[0]
      expect(artifact.kind).toBe('entry-point')
      expect(artifact.path).toBe(path.join(outdir, 'index.js'))
      expect(artifact.size).toBeGreaterThan(0)
      expect(typeof artifact.hash).toBe('string')
      expect(fs.existsSync(artifact.path)).toBe(true)

      const mod = await import(artifact.path)
      expect(mod.VERSION).toBe('1.0.0')
      expect(mod.PI).toBe(3.14)
      expect(mod.add(2, 3)).toBe(5)
      expect(mod.default(5)).toBe(15)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('supports CJS format, custom naming template, and external builtins', async () => {
    const dir = makeTempDir('home-bun-build-cjs-')
    try {
      fs.mkdirSync(path.join(dir, 'src'), { recursive: true })
      fs.writeFileSync(
        path.join(dir, 'src/plugin.ts'),
        'import path from "node:path";\nexport function joinTwo(a: string, b: string): string { return path.join(a, b); }\n',
      )

      const outdir = path.join(dir, 'dist')
      const res = await Bun.build({
        entrypoints: [path.join(dir, 'src/plugin.ts')],
        outdir,
        target: 'node',
        format: 'cjs',
        naming: '[dir]/[name].cjs',
      })

      expect(res.success).toBe(true)
      const outPath = path.join(outdir, 'plugin.cjs')
      expect(res.outputs[0].path).toBe(outPath)
      expect(fs.existsSync(outPath)).toBe(true)

      const loaded = require(outPath)
      expect(loaded.joinTwo('foo', 'bar')).toBe(path.join('foo', 'bar'))
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('mirrors common-ancestor layout and shared chunks with splitting: true', async () => {
    const dir = makeTempDir('home-bun-build-split-')
    try {
      fs.mkdirSync(path.join(dir, 'src'), { recursive: true })
      fs.mkdirSync(path.join(dir, 'bin'), { recursive: true })
      fs.writeFileSync(
        path.join(dir, 'src/shared.ts'),
        'export const state = { count: 0 };\nexport function inc(): number { state.count += 1; return state.count; }\n',
      )
      fs.writeFileSync(
        path.join(dir, 'src/index.ts'),
        'import { inc } from "./shared";\nexport const fromIndex = () => inc();\n',
      )
      fs.writeFileSync(
        path.join(dir, 'bin/cli.ts'),
        '#!/usr/bin/env bun\nimport { inc } from "../src/shared";\nexport const fromCli = () => inc();\n',
      )

      const outdir = path.join(dir, 'dist')
      const res = await Bun.build({
        entrypoints: [path.join(dir, 'src/index.ts'), path.join(dir, 'bin/cli.ts')],
        outdir,
        target: 'bun',
        format: 'esm',
        splitting: true,
        minify: true,
        sourcemap: 'linked',
      })

      expect(res.success).toBe(true)
      const kinds = res.outputs.map(o => o.kind)
      expect(kinds).toContain('chunk')
      expect(kinds).toContain('sourcemap')
      expect(fs.existsSync(path.join(outdir, 'src/index.js'))).toBe(true)
      expect(fs.existsSync(path.join(outdir, 'src/index.js.map'))).toBe(true)
      expect(fs.existsSync(path.join(outdir, 'bin/cli.js'))).toBe(true)

      const cliText = fs.readFileSync(path.join(outdir, 'bin/cli.js'), 'utf8')
      expect(cliText.startsWith('#!/usr/bin/env bun\n')).toBe(true)

      const idxMod = await import(path.join(outdir, 'src/index.js'))
      const cliMod = await import(path.join(outdir, 'bin/cli.js'))
      // Shared chunk preserves singleton state across entrypoints
      expect(idxMod.fromIndex()).toBe(1)
      expect(cliMod.fromCli()).toBe(2)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('executes async setup(build), onResolve, onLoad virtual namespaces, and define', async () => {
    const dir = makeTempDir('home-bun-build-plugin-')
    try {
      fs.mkdirSync(path.join(dir, 'src'), { recursive: true })
      fs.writeFileSync(
        path.join(dir, 'src/entry.ts'),
        'import { greeting } from "virtual:hello";\nexport const msg = `${greeting}:${process.env.NODE_ENV}`;\n',
      )

      const events: string[] = []
      const outdir = path.join(dir, 'dist')
      const res = await Bun.build({
        entrypoints: [path.join(dir, 'src/entry.ts')],
        outdir,
        target: 'bun',
        define: {
          'process.env.NODE_ENV': '"production"',
        },
        plugins: [
          {
            name: 'virtual-test-plugin',
            async setup(build) {
              await Promise.resolve()
              events.push(`setup:${build.config.target}`)
              build.onStart(() => { events.push('start') })
              build.onResolve({ filter: /^virtual:/ }, args => ({
                path: args.path.slice('virtual:'.length),
                namespace: 'virtual-ns',
              }))
              build.onLoad({ filter: /.*/, namespace: 'virtual-ns' }, args => ({
                contents: `export const greeting = "hello-${args.path}";`,
                loader: 'ts',
              }))
              build.onEnd(output => { events.push(`end:${output.success}`) })
            },
          },
        ],
      })

      expect(res.success).toBe(true)
      expect(events).toEqual(['setup:bun', 'start', 'end:true'])
      const mod = await import(path.join(outdir, 'entry.js'))
      expect(mod.msg).toBe('hello-hello:production')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('fails honestly on syntax errors, unresolved imports and unsupported compile targets', async () => {
    const dir = makeTempDir('home-bun-build-err-')
    try {
      fs.writeFileSync(path.join(dir, 'bad.ts'), 'export const x = (;\n')
      const res = await Bun.build({
        entrypoints: [path.join(dir, 'bad.ts')],
        throw: false,
      })
      expect(res.success).toBe(false)
      expect(res.outputs.length).toBe(0)
      expect(res.logs.length).toBeGreaterThan(0)

      await expect(Bun.build({
        entrypoints: [path.join(dir, 'bad.ts')],
        compile: true as any,
      })).rejects.toBeInstanceOf(AggregateError)

      let foreign: any = null
      try {
        await Bun.build({
          entrypoints: [path.join(dir, 'bad.ts')],
          compile: { target: process.platform === 'win32' ? 'bun-linux-x64' : 'bun-windows-x64' } as any,
        })
      } catch (err) {
        foreign = err
      }
      expect(foreign.code).toBe('ERR_HOME_UNSUPPORTED')

      fs.writeFileSync(path.join(dir, 'gone.ts'), 'import "./gone-too"\n')
      const missing = await Bun.build({ entrypoints: [path.join(dir, 'gone.ts')], throw: false })
      expect(missing.success).toBe(false)
      expect(missing.logs[0].message).toStartWith('Could not resolve: "./gone-too"')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('bundles external node: imports with onLoad rewrite and virtual namespace', async () => {
    const dir = makeTempDir('home-bun-build-ext-plugin-')
    try {
      fs.mkdirSync(path.join(dir, 'node_modules/fake-pkg/dist'), { recursive: true })
      fs.mkdirSync(path.join(dir, 'src'), { recursive: true })
      fs.writeFileSync(
        path.join(dir, 'node_modules/fake-pkg/package.json'),
        JSON.stringify({ name: 'fake-pkg', main: 'dist/index.js', type: 'module' }),
      )
      fs.writeFileSync(
        path.join(dir, 'node_modules/fake-pkg/dist/index.js'),
        'import { randomBytes } from "crypto";\nexport function gen() { return randomBytes(4).length; }\n',
      )
      fs.writeFileSync(
        path.join(dir, 'src/index.ts'),
        'import { gen } from "fake-pkg";\nexport const run = () => gen();\n',
      )

      const outdir = path.join(dir, 'dist')
      const res = await Bun.build({
        entrypoints: [path.join(dir, 'src/index.ts')],
        outdir,
        target: 'bun',
        format: 'esm',
        plugins: [
          {
            name: 'lazy-builtins',
            setup(build) {
              build.onLoad({ filter: /[/\\]node_modules[/\\]fake-pkg[/\\]dist[/\\]index\.js$/ }, args => ({
                contents: fs.readFileSync(args.path, 'utf8').replace(/ from "(crypto)";/g, ' from "lazy-builtin:$1";'),
                loader: 'js',
              }))
              build.onResolve({ filter: /^lazy-builtin:/ }, args => ({
                path: args.path.slice('lazy-builtin:'.length),
                namespace: 'lazy-builtin',
              }))
              build.onLoad({ filter: /.*/, namespace: 'lazy-builtin' }, args => ({
                contents: `import * as real from "node:${args.path}"; export const randomBytes = (...a: any[]) => real.randomBytes(...a);`,
                loader: 'ts',
              }))
            },
          },
        ],
      })

      expect(res.success).toBe(true)
      const mod = await import(path.join(outdir, 'index.js'))
      expect(mod.run()).toBe(4)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('minifies large 300KB modules with nested template literals in linear time', async () => {
    const dir = makeTempDir('home-bun-build-minify-perf-')
    try {
      const blocks: string[] = []
      for (let i = 0; i < 2000; i++) {
        blocks.push(`  // comment line ${i}\n  const v${i} = \`item-\${\`nested-}-{\${${i}}}\`}-end\`;\n`)
      }
      fs.writeFileSync(
        path.join(dir, 'large.ts'),
        `export function runLarge(): string {\n${blocks.join('')}  return \`\${v0}|\${v1999}|\${__BUILD_TAG__}\`;\n}\n`,
      )
      const outdir = path.join(dir, 'dist')
      const t0 = Date.now()
      const res = await Bun.build({
        entrypoints: [path.join(dir, 'large.ts')],
        outdir,
        target: 'bun',
        minify: true,
        define: { __BUILD_TAG__: '"fast"' },
      })
      const elapsed = Date.now() - t0
      expect(res.success).toBe(true)
      expect(elapsed).toBeLessThan(5000)
      const mod = await import(path.join(outdir, 'large.js'))
      expect(mod.runLarge()).toBe('item-nested-}-{0}-end|item-nested-}-{1999}-end|fast')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('emits HTML entrypoints produced by plugin onLoad({ loader: "html" })', async () => {
    const dir = makeTempDir('home-bun-build-html-plugin-')
    try {
      const entry = path.join(dir, 'page.stx')
      const outdir = path.join(dir, 'dist')
      fs.writeFileSync(entry, '<h1>{{ greeting }}</h1>')

      const started: string[] = []
      const res = await Bun.build({
        entrypoints: [entry],
        outdir,
        plugins: [
          {
            name: 'stx-html-test',
            setup(build) {
              build.onStart(() => {
                started.push(...(build.config.entrypoints ?? []))
              })
              build.onLoad({ filter: /\.stx$/ }, async args => ({
                contents: `<!DOCTYPE html><html><body><h1>Rendered ${path.basename(args.path)}</h1></body></html>`,
                loader: 'html',
              }))
            },
          },
        ],
      })

      expect(res.success).toBe(true)
      expect(started).toEqual([entry])
      const htmlOutput = res.outputs.find(o => o.path.endsWith('.html'))
      expect(htmlOutput).toBeDefined()
      expect(htmlOutput!.loader).toBe('html')
      expect(htmlOutput!.type).toContain('text/html')
      const onDisk = await Bun.file(htmlOutput!.path).text()
      expect(onDisk).toContain('<h1>Rendered page.stx</h1>')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('resolves virtual entrypoints via plugin onResolve and omits import.meta when unused', async () => {
    const res = await Bun.build({
      entrypoints: ['virtual:app-entry'],
      format: 'esm',
      plugins: [
        {
          name: 'virtual-entry-plugin',
          setup(build) {
            build.onResolve({ filter: /^virtual:app-entry$/ }, () => ({
              path: 'entry',
              namespace: 'virtual-entry',
            }))
            build.onLoad({ filter: /.*/, namespace: 'virtual-entry' }, () => ({
              contents: 'export const answer = 21 * 2;',
              loader: 'js',
            }))
          },
        },
      ],
    })
    expect(res.success).toBe(true)
    expect(res.outputs.length).toBe(1)
    const code = await res.outputs[0].text()
    expect(code).not.toContain('import.meta')
    expect(code).toContain('answer')
    const stripped = code.replace(/export\s*\{[\s\S]*?\};?\s*$/, '')
    expect(() => new Function(stripped)).not.toThrow()
  })

  function project(prefix: string, files: Record<string, string | Uint8Array>): string {
    const dir = fs.realpathSync(makeTempDir(prefix))
    for (const [name, contents] of Object.entries(files)) {
      fs.mkdirSync(path.dirname(path.join(dir, name)), { recursive: true })
      fs.writeFileSync(path.join(dir, name), contents)
    }
    return dir
  }

  test('bundles literal import() inline, and into chunks with splitting', async () => {
    const dir = project('home-bun-build-dynamic-', {
      'a.ts': 'import { s } from "./s"; s.n++; const m = await import("./sub/b"); export const seen = [m.x, m.get(), m.default];',
      'sub/b.ts': 'import { s } from "../s"; export const x: number = 1; export const get = () => s.n; export default "d";',
      's.ts': 'export const s = { n: 1 };',
    })
    try {
      const single = await Bun.build({ entrypoints: [path.join(dir, 'a.ts')], outdir: path.join(dir, 'one'), target: 'bun' })
      expect(single.outputs.length).toBe(1)
      expect((await import(path.join(dir, 'one/a.js'))).seen).toEqual([1, 2, 'd'])

      const split = await Bun.build({ entrypoints: [path.join(dir, 'a.ts')], outdir: path.join(dir, 'many'), target: 'bun', splitting: true, minify: true })
      expect(split.outputs[0].kind).toBe('entry-point')
      expect(split.outputs.filter(o => o.kind === 'chunk').length).toBeGreaterThan(1)
      expect((await import(path.join(dir, 'many/a.js'))).seen).toEqual([1, 2, 'd'])
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('evaluates an entrypoint imported by another entrypoint once', async () => {
    const dir = project('home-bun-build-entries-', {
      'a.ts': 'import { s } from "./s"; export const a = () => ++s.n;',
      'x/b.ts': 'import { a } from "../a"; import { s } from "../s"; export const b = () => a() + s.n;',
      's.ts': 'export const s = { n: 0 };',
    })
    try {
      await Bun.build({ entrypoints: [path.join(dir, 'a.ts'), path.join(dir, 'x/b.ts')], outdir: path.join(dir, 'out'), target: 'bun', splitting: true })
      const { a } = await import(path.join(dir, 'out/a.js'))
      const { b } = await import(path.join(dir, 'out/x/b.js'))
      a()
      expect(b()).toBe(4)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  function decodeMappings(mappings: string): number[][][] {
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
    let source = 0, line = 0, column = 0
    return mappings.split(';').map((group) => {
      let generated = 0
      return group.split(',').filter(Boolean).map((segment) => {
        const values: number[] = []
        let value = 0, shift = 0
        for (const char of segment) {
          const digit = chars.indexOf(char)
          value |= (digit & 31) << shift
          shift += 5
          if (digit & 32) continue
          values.push(value & 1 ? -(value >> 1) : value >> 1)
          value = shift = 0
        }
        generated += values[0]; source += values[1]; line += values[2]; column += values[3]
        return [generated, source, line, column]
      })
    })
  }

  test('source maps point at the original text through define, minify, shebang and non-ASCII', async () => {
    const source = '#!/usr/bin/env bun\n// héllo\nconst tag: string = __TAG__; const é = "ü";\n\n  /* c */ export function boom(a: number) {\n    if (a > 1) throw new RangeError("x" + tag + é);\n}\nboom(1)\n'
    const dir = project('home-bun-build-map-', { 'a.ts': source })
    try {
      for (const minify of [false, true]) {
        const res = await Bun.build({
          entrypoints: [path.join(dir, 'a.ts')],
          outdir: path.join(dir, `out-${minify}`),
          target: 'bun',
          minify,
          sourcemap: 'external',
          define: { __TAG__: '"a much longer replacement"' },
        })
        expect(res.outputs.map(o => o.kind)).toEqual(['entry-point', 'sourcemap'])
        const map = JSON.parse(await res.outputs[0].sourcemap!.text())
        expect(map.sources).toEqual(['../a.ts'])
        expect(map.sourcesContent).toEqual([source])
        const lines = (await res.outputs[0].text()).split('\n')
        const decoded = decodeMappings(map.mappings)
        const line = lines.findIndex(text => text.includes('RangeError'))
        const at = decoded[line].filter(entry => entry[0] <= lines[line].indexOf('throw')).pop()!
        expect(source.split('\n')[at[2]].slice(at[3])).toStartWith('throw')
        const call = lines.findIndex(text => text.startsWith('boom(1)'))
        expect(decoded[call][0].slice(2)).toEqual([7, 0])
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('bundles CSS with @import conditions, inlined and copied url() assets', async () => {
    const dir = project('home-bun-build-css-', {
      'a.ts': 'import "./a.css"; export default 1;',
      'a.css': '@charset "utf-8";\n@import "./b.css" layer(base) screen;\n@import url(https://example.test/f.css);\n/* url(no.png) */ .a { background: url( "./i.svg" ); content: "url(q.png)" }\n.g { background: url(big.png?v=1) }\n',
      'b.css': '@import "c.css"; .z { x: y }',
      'c.css': '.cc { x: y }',
      'i.svg': '<svg/>',
      'big.png': new Uint8Array(200 * 1024),
    })
    try {
      for (const minify of [false, true]) {
        const res = await Bun.build({ entrypoints: [path.join(dir, 'a.ts')], outdir: path.join(dir, `out-${minify}`), minify })
        const css = res.outputs.find(o => o.loader === 'css')!
        expect(path.basename(css.path)).toBe('a.css')
        const text = await css.text()
        expect(text).toStartWith('@import "https://example.test/f.css";')
        expect(text).toContain('data:image/svg+xml;base64,')
        expect(text).toContain('"url(q.png)"')
        expect(text).toMatch(minify ? /url\(\.\/big-[0-9a-z]{8}\.png\?v=1\)/ : /url\("\.\/big-[0-9a-z]{8}\.png\?v=1"\)/)
        expect(text.indexOf('.cc')).toBeLessThan(text.indexOf('.z'))
        expect(text.indexOf('.z')).toBeLessThan(text.indexOf('.a'))
        const asset = res.outputs[res.outputs.length - 1]
        expect(asset.kind).toBe('asset')
        expect((await asset.bytes()).length).toBe(200 * 1024)
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('applies file, text and data loaders with asset naming and publicPath', async () => {
    const dir = project('home-bun-build-loaders-', {
      'a.ts': 'import u from "./x.bin"; import t from "./t.txt"; import j, { k } from "./j.json"; import c from "./c.jsonc"; import m from "./m.toml"; export default [u, t, j.k, k, c.a, m.v];',
      'x.bin': new Uint8Array([0, 255, 128]),
      't.txt': 'T',
      'j.json': '{"k":5}',
      'c.jsonc': '{/*x*/"a":"//s",}',
      'm.toml': 'v = 7\n',
    })
    try {
      const res = await Bun.build({ entrypoints: [path.join(dir, 'a.ts')], outdir: path.join(dir, 'out'), target: 'bun', naming: { entry: 'd/[name].[ext]', asset: 'as/[name]-[hash].[ext]' } })
      const [url, ...rest] = (await import(path.join(dir, 'out/d/a.js'))).default
      expect(url).toMatch(/^\.\.\/as\/x-[0-9a-z]{8}\.bin$/)
      expect(rest).toEqual(['T', 5, 5, '//s', 7])
      expect([...fs.readFileSync(path.join(dir, 'out/d', url))]).toEqual([0, 255, 128])
      const cdn = await Bun.build({ entrypoints: [path.join(dir, 'a.ts')], publicPath: 'https://cdn.example.test/' })
      expect(await cdn.outputs[0].text()).toContain('"https://cdn.example.test/x-')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('leaves caught optional requests for run time and keeps external star exports', async () => {
    const dir = project('home-bun-build-optional-', {
      'a.ts': 'export * from "node:os"; let o; try { o = require("nope-optional") } catch { o = "none" } const h = await import("nope-dynamic").catch(() => "caught"); export const got = [o, h, typeof require("node:fs").readFileSync];',
    })
    try {
      await Bun.build({ entrypoints: [path.join(dir, 'a.ts')], outdir: path.join(dir, 'out'), target: 'bun' })
      const mod = await import(path.join(dir, 'out/a.js'))
      expect(mod.got).toEqual(['none', 'caught', 'function'])
      expect(typeof mod.cpus).toBe('function')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('substitutes defines only where the identifier is a free expression', async () => {
    const dir = project('home-bun-build-define-', {
      'a.ts': 'const r = /["\']/; const o = { __A__: 1, b: [__A__, 2] }; const f = () => process.env.NODE_ENV.length; const g = { ...process.env.X as any }; export default [__A__, o.__A__, o.b[0], f(), `${__A__} __A__`, "__A__", r.test("\'"), g.p];',
    })
    try {
      await Bun.build({
        entrypoints: [path.join(dir, 'a.ts')],
        outdir: path.join(dir, 'out'),
        target: 'bun',
        define: { __A__: '"yes"', 'process.env.NODE_ENV': '"production"', 'process.env.X': '{"p":1}' },
      })
      expect((await import(path.join(dir, 'out/a.js'))).default).toEqual(['yes', 1, 'yes', 10, 'yes __A__', '__A__', true, 1])
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('orders top-level await across an import cycle', async () => {
    const dir = project('home-bun-build-tla-', {
      'a.ts': 'import { b } from "./b"; export const a = await Promise.resolve(1); export const sum = a + b();',
      'b.ts': 'import { a } from "./a"; await 0; export const b = () => a + 1;',
    })
    try {
      await Bun.build({ entrypoints: [path.join(dir, 'a.ts')], outdir: path.join(dir, 'out'), target: 'bun' })
      expect((await import(path.join(dir, 'out/a.js'))).sum).toBe(3)
      const cjs = await Bun.build({ entrypoints: [path.join(dir, 'a.ts')], format: 'cjs', throw: false })
      expect(cjs.logs[0].message).toBe('Top-level await is currently not supported with the "cjs" output format')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('links function exports before evaluation and keeps user names apart from interop helpers', async () => {
    const dir = makeTempDir('home-bun-build-link-')
    try {
      fs.writeFileSync(path.join(dir, 'a.ts'), 'import { b } from "./b";\nexport function early(): string { return "hoisted"; }\nexport let count = 0;\nexport function bump(): void { count++; }\nexport const fromB = b;\n')
      fs.writeFileSync(path.join(dir, 'b.ts'), 'import { early } from "./a";\nexport const b = early();\n')
      fs.writeFileSync(
        path.join(dir, 'index.ts'),
        'import * as os from "node:os";\nimport { bump, count, fromB } from "./a";\nfunction __importStar(): string { return "mine"; }\nconst __defProp = "also mine";\nbump();\nexport const out = [fromB, count, typeof os.EOL, __importStar(), __defProp].join();\n',
      )
      const res = await Bun.build({ entrypoints: [path.join(dir, 'index.ts')], outdir: path.join(dir, 'dist'), target: 'bun' })
      expect(res.success).toBe(true)
      expect((await import(res.outputs[0].path)).out).toBe('hoisted,1,string,mine,also mine')
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })

  test('builds from in-memory files and reports a metafile', async () => {
    const res = await Bun.build({
      entrypoints: ['/virtual/main.ts'],
      files: { '/virtual/main.ts': 'import { q } from "./q"; export const doubled = q * 2;', '/virtual/q.ts': 'export const q: number = 21;' },
      metafile: true,
    } as any)
    expect(res.success).toBe(true)
    const meta = (res as any).metafile
    expect(Object.keys(meta.inputs).length).toBe(2)
    expect((Object.values(meta.outputs)[0] as any).exports).toEqual(['doubled'])
  })

  test('compiles a standalone executable with top-level await and import.meta.main', async () => {
    const dir = project('home-bun-build-exe-', {
      'cli.ts': 'import { name } from "./lib"; const v = await Promise.resolve(name); if (import.meta.main) console.log(`main:${v}:${process.argv[2]}`);',
      'lib.ts': 'export const name = "lib"; if (import.meta.main) console.log("wrong");',
    })
    try {
      const outfile = path.join(dir, 'tool')
      const res = await Bun.build({ entrypoints: [path.join(dir, 'cli.ts')], compile: { outfile } } as any)
      expect(res.outputs[0].path).toBe(outfile)
      const run = Bun.spawnSync([outfile, 'arg'], { cwd: os.tmpdir() })
      expect(run.stdout.toString()).toBe('main:lib:arg\n')
      expect(run.exitCode).toBe(0)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  })
})
