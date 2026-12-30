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

  test('exports every name bound by a destructuring declaration', async () => {
    const dir = makeTempDir('home-bun-build-destructure-')
    try {
      fs.writeFileSync(
        path.join(dir, 'index.ts'),
        'const key = "k";\nexport const { a, b: renamed, c = 3, [key]: computed, d: { e }, ...rest } = { a: 1, b: 2, k: 4, d: { e: 5 }, f: 6 } as any;\nexport const [first, , [third = 7], ...tail]: any[] = [8, 0, [], 9];\n',
      )
      const res = await Bun.build({ entrypoints: [path.join(dir, 'index.ts')], outdir: path.join(dir, 'dist'), target: 'bun', format: 'esm' })
      expect(res.success).toBe(true)
      const { a, renamed, c, computed, e, rest, first, third, tail, ...others } = await import(res.outputs[0].path)
      expect([a, renamed, c, computed, e, first, third]).toEqual([1, 2, 3, 4, 5, 8, 7])
      expect(rest).toEqual({ f: 6 })
      expect(tail).toEqual([9])
      expect(Object.keys(others)).toEqual([])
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

  test('fails honestly on syntax errors and rejects unsupported compile option', async () => {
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

      let unsupportedErr: any = null
      try {
        await Bun.build({
          entrypoints: [path.join(dir, 'bad.ts')],
          compile: true as any,
        })
      } catch (err) {
        unsupportedErr = err
      }
      expect(unsupportedErr).not.toBeNull()
      expect(unsupportedErr.code).toBe('ERR_HOME_UNSUPPORTED')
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
})
