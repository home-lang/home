import { afterAll, beforeAll, describe, expect, test } from 'bun:test'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { describeBuild } from './fixtures/record-stylesheets.mjs'
import recorded from './fixtures/stylesheets.json'

const previous = process.cwd()
let directory: string

// Class names and comments use paths relative to the working directory.
beforeAll(() => {
  directory = fs.mkdtempSync(path.join(os.tmpdir(), 'home-build-css-'))
  process.chdir(directory)
  // Before the first build: resolvers may remember what a directory holds.
  fs.mkdirSync('node_modules/styled', { recursive: true })
  fs.writeFileSync('node_modules/styled/package.json', '{"name":"styled","exports":{".":{"style":"./s.css","default":"./s.js"}}}')
  fs.writeFileSync('node_modules/styled/s.css', 'p{color:red}')
  fs.writeFileSync('node_modules/styled/s.js', '1')
})
afterAll(() => {
  process.chdir(previous)
  fs.rmSync(directory, { recursive: true, force: true })
})

async function build(files: Record<string, string | Uint8Array>, options: Partial<Bun.BuildConfig> = {}) {
  for (const [name, contents] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(name), { recursive: true })
    fs.writeFileSync(name, contents)
  }
  return Bun.build({ entrypoints: [`./${Object.keys(files)[0]}`], throw: false, ...options })
}

async function stylesheet(files: Record<string, string | Uint8Array>, options: Partial<Bun.BuildConfig> = {}) {
  const result = await build(files, options)
  expect(result.logs.filter(log => log.level === 'error').map(log => log.message)).toEqual([])
  for (const output of result.outputs) {
    const text = output.type.startsWith('text/css') ? await output.text() : ''
    if (text) return text
  }
  throw new Error('no stylesheet')
}

describe('single stylesheets, as recorded from Bun', () => {
  for (const { source, ...expected } of recorded.cases) {
    test(JSON.stringify(source), async () => {
      fs.writeFileSync('x.css', source)
      const options = { entrypoints: ['./x.css'], external: ['*'] }
      expect({
        plain: await describeBuild(options),
        minified: await describeBuild({ ...options, minify: true }),
        bun: await describeBuild({ ...options, target: 'bun' }),
      }).toEqual(expected as any)
    })
  }
})

describe('@import', () => {
  test('nests conditions, and gives an external import its own stylesheet to carry them', async () => {
    const files = {
      'k.css': '@import "https://x.test/a.css" screen; @import "./l.css" layer(q) supports(display:grid) print; .a { .b { color: #ff0000; margin: 0px 0px 0px 0px } }',
      'l.css': '@import "https://x.test/b.css" print; .l{background:url("data:image/png,a b")}',
    }
    expect(await stylesheet(files)).toBe('@import "https://x.test/a.css" screen;\n@import "data:text/css,@import \\"https://x.test/b.css\\" print;" layer(q) supports(display: grid) print;\n\n/* l.css */\n@media print {\n  @supports (display: grid) {\n    @layer q {\n      .l {\n        background: url("data:image/png,a b");\n      }\n    }\n  }\n}\n\n/* k.css */\n.a .b {\n  color: red;\n  margin: 0;\n}\n')
    expect(await stylesheet(files, { minify: true })).toBe('@import "https://x.test/a.css" screen;@import "data:text/css,@import \\"https://x.test/b.css\\" print;" layer(q) supports(display:grid) print;@media print{@supports (display:grid){@layer q{.l{background:url("data:image/png,a b")}}}}.a .b{color:red;margin:0}\n')
  })

  test('keeps the last copy of a repeated file and the first place of its layers', async () => {
    expect(await stylesheet({
      'r.css': '@import "./p.css" layer(a); @import "./q.css"; @import "./p.css";',
      'p.css': '@layer one { a{b:c} } @layer two;',
      'q.css': '@import "./p.css" print; q{r:s}',
    })).toBe('@layer a {\n  @layer one, two;\n}\n@media print {\n  @layer one, two;\n}\n\n/* q.css */\nq {\n  r: s;\n}\n\n/* p.css */\n@layer one {\n  a {\n    b: c;\n  }\n}\n\n@layer two;\n\n/* r.css */\n\n')
  })

  test('ends cycles', async () => {
    const text = await stylesheet({ 'one.css': '@import "./two.css"; .one{a:b}', 'two.css': '@import "./one.css"; .two{a:b}' })
    expect(text).toBe('/* two.css */\n.two {\n  a: b;\n}\n\n/* one.css */\n.one {\n  a: b;\n}\n')
  })
})

describe('CSS modules', () => {
  const files = {
    'd/m.ts': 'import s from "./s.module.css"; import { b } from "./s.module.css"; globalThis.classNames = [s, b]',
    'd/s.module.css': '.a{color:red} .b{composes: a; color:blue} .c{composes: x y from "./o.module.css"} .d{composes: g from global} #i{e:f} @keyframes k{from{a:b}} .e{animation:k 1s}',
    'd/o.module.css': '.x{z:1} .y{composes:x;z:2}',
  }

  test('export class names made unique by their file', async () => {
    const result = await build(files, { outdir: './out-modules' })
    await import(path.join(directory, 'out-modules', 'm.js'))
    const [styles, b] = (globalThis as any).classNames
    expect(styles).toEqual({ a: 'a_o3-feQ', b: 'a_o3-feQ b_o3-feQ', c: 'x_XI-YMg y_XI-YMg c_o3-feQ', d: 'g d_o3-feQ', e: 'e_o3-feQ', i: 'i_o3-feQ' })
    expect(b).toBe('a_o3-feQ b_o3-feQ')
    const css = await result.outputs.find(output => output.path.endsWith('.css'))!.text()
    expect(css).toBe('/* d/o.module.css */\n.x_XI-YMg {\n  z: 1;\n}\n\n.y_XI-YMg {\n  z: 2;\n}\n\n/* d/s.module.css */\n.a_o3-feQ {\n  color: red;\n}\n\n.b_o3-feQ {\n  color: #00f;\n}\n\n.c_o3-feQ {\n}\n\n.d_o3-feQ {\n}\n\n#i_o3-feQ {\n  e: f;\n}\n\n@keyframes k_o3-feQ {\n  from {\n    a: b;\n  }\n}\n\n.e_o3-feQ {\n  animation: 1s k_o3-feQ;\n}\n')
  })

  test('report names that cannot be composed', async () => {
    const result = await build({ 'd/n.module.css': '.a{composes: nope} #q{x:y} .b{composes:q} .c .d{composes:a}' })
    expect(result.success).toBe(false)
    expect(result.logs.map(log => [log.level, log.message, log.position!.line, log.position!.column])).toEqual([
      ['warn', '"composes" only works inside single class selectors', 0, 58],
      ['error', 'The name "nope" never appears in "d/n.module.css" as a CSS modules locally scoped class name. Note that "composes" only works with single class selectors.', 1, 13],
      ['error', 'The composes property cannot be used with "q", because it is not a single class name.', 1, 40],
    ])
  })
})

describe('references', () => {
  test('inline small files and copy large ones', async () => {
    const big = new Uint8Array(200 * 1024)
    const files = { 'u.css': '.a{background:url(./i.svg)}.b{src:url(f.eot?#iefix)}.c{background:url(big.png?v=1)}.d{mask:url(#m)}', 'i.svg': '<svg/>', 'f.eot': 'x', 'big.png': big }
    const text = await stylesheet(files)
    expect(text).toContain('url("data:image/svg+xml;base64,PHN2Zy8+")')
    expect(text).toContain('url("data:application/vnd.ms-fontobject;base64,eA==#iefix")')
    expect(text).toMatch(/url\("\.\/big-[0-9a-z]{8}\.png\?v=1"\)/)
    expect(text).toContain('url("#m")')
    const result = await build(files, { publicPath: 'https://cdn.test/' })
    expect(await result.outputs[0].text()).toContain('url("https://cdn.test/big-')
    expect(result.outputs[1].size).toBe(big.length)
  })

  test('that cannot be bundled fail the build where they are written', async () => {
    const failure = async (files: Record<string, string>) => {
      const result = await build(files)
      expect(result.success).toBe(false)
      return result.logs.map(log => [log.name, log.message, log.position!.lineText, log.position!.line, log.position!.column, log.position!.length])
    }
    expect(await failure({ 'z.css': 'a{background:url(./no.png)}' })).toEqual([['ResolveMessage', 'Could not resolve: "./no.png"', 'a{background:url(./no.png)}', 1, 14, 13]])
    expect(await failure({ 'y.css': '@import "./script.ts";', 'script.ts': 'export {}' })).toEqual([['BuildMessage', 'Cannot import a ".ts" file into a CSS file', '@import "./script.ts";', 1, 1, 0]])
  })
})

describe('what a stylesheet may refer to', () => {
  const messages = (result: Bun.BuildOutput) => result.logs.map(log => log.message)

  test('every reference that cannot be resolved is reported, over its whole length', async () => {
    const result = await build({ 'r.module.css': `@font-face{src:url('/fonts/none.woff2')}\n.a{background:url("./none.png")}\n.b{composes: x from   './none.css'}` })
    expect(result.logs.map(({ position }) => position!.lineText.slice(position!.column - 1, position!.column - 1 + position!.length)))
      .toEqual([`url('/fonts/none.woff2')`, `url("./none.png")`, `'./none.css'`])
  })

  test('scripts and data files are refused, other files add nothing', async () => {
    const files = { 'bad.css': 'a{background:url(./s.js);background:url(./s.ts);background:url(./s.json)}', 's.js': '1', 's.ts': '1', 's.json': '{}' }
    const refused = await build(files)
    expect(refused.success).toBe(false)
    expect(messages(refused)).toEqual(['jsx', 'ts', 'json'].map(loader => `Cannot import a ".${loader}" file into a CSS file`))
    expect(await stylesheet({ 'ok.css': '@import "./note.txt";a{color:red}', 'note.txt': 'x' })).toBe('/* ok.css */\na {\n  color: red;\n}\n')
  })

  test('@import finds .css files, folders and the "style" condition of packages, and ignores ?query and #fragment', async () => {
    const text = await stylesheet({
      'f.css': '@import "./g";@import "./g2.css?v=1#x";@import "./dir";@import "styled";',
      'g.css': 'a{color:red}', 'g.js': '1', 'g2.css': 'b{color:red}', 'dir/index.css': 'i{color:red}',
    })
    expect(text.match(/\/\*.*\*\//g)).toEqual(['/* g.css */', '/* g2.css */', '/* dir/index.css */', '/* node_modules/styled/s.css */', '/* f.css */'])
  })

  test('a relative external is a file, however it is written', async () => {
    expect(await stylesheet({ 'src/e.css': '.a{background:url(./out.png)}.b{background:url("out.png?x")}' }, { external: ['./src/out.png'] }))
      .toBe('/* src/e.css */\n.a {\n  background: url("./out.png");\n}\n\n.b {\n  background: url("out.png?x");\n}\n')
  })

  test('url() in the env() fallback of a condition is not a reference', async () => {
    expect(await stylesheet({ 'v.css': '@import "./w.css" (min-width: env(foo, url(none.css)));', 'w.css': 'q{color:red}' }))
      .toContain('@media (min-width: env(foo, url(none.css))) {')
  })

  test('classes composed from other files must exist there', async () => {
    const result = await build({
      'k.module.css': '.a{composes: q from "./plain.txt"}.b{composes: gone id from "./other.module.css"}',
      'plain.txt': 'x', 'other.module.css': '#id{color:red}',
    })
    expect(messages(result)).toEqual([
      'The name "gone" never appears in "other.module.css" as a CSS modules locally scoped class name. Note that "composes" only works with single class selectors.',
      'Cannot use the "composes" property with the "plain.txt" file (it is not a CSS file)',
      'The composes property cannot be used with "id", because it is not a single class name.',
    ])
  })
})

describe('output files', () => {
  const names = (result: Bun.BuildOutput) => result.outputs.map(output => path.relative(path.resolve('out'), output.path)).sort()
  const files = { 'm/foo/entry.js': 'import "../both.css"', 'm/bar/entry.js': 'import "../both.css"', 'm/both.css': 'a{color:red}' }

  test('scripts that load the same stylesheets share one', async () => {
    const result = await build(files, { entrypoints: ['./m/foo/entry.js', './m/bar/entry.js'], outdir: './out' })
    expect(names(result)).toEqual(['bar/entry.js', 'foo/entry.css', 'foo/entry.js'])
  })

  test('that would share a path are named together', async () => {
    const result = await build(files, { entrypoints: ['./m/foo/entry.js', './m/bar/entry.js'], outdir: './out', naming: '[name].[ext]' })
    expect(result.success).toBe(false)
    expect(result.logs.map(log => log.message)).toEqual([
      'Multiple files share the same output path\n  ./entry.js:\n    from input m/foo/entry.js\n    from input m/bar/entry.js\n',
      "entry naming is './[name].[ext]', consider adding '[hash]' to make filenames unique",
    ])
  })

  test('copied files are named by the hash Bun uses', async () => {
    const result = await build({ 'h.css': 'a{background:url(./big.bin)}', 'big.bin': 'Z'.repeat(200_000) }, { outdir: './out' })
    expect(names(result)).toContain('big-thp0djxd.bin')
  })
})
