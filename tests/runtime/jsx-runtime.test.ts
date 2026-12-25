import { afterAll, describe, expect, test } from 'bun:test'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'

const root = mkdtempSync(join(tmpdir(), 'home-jsx-'))
afterAll(() => rmSync(root, { recursive: true, force: true }))

const runtime = (name: string, helpers: string[]) => `
const show = helper => (type, props, ...rest) => [\`${name}:\${helper}\`, typeof type === 'function' ? type.name : type, props, ...rest.filter(value => value !== undefined)]
${helpers.map(helper => `exports.${helper} = show('${helper}')`).join('\n')}
exports.Fragment = '${name}:Fragment'`

let projects = 0
function project(files: Record<string, string>): string {
  const directory = join(root, String(projects++))
  for (const name of ['react', 'other']) {
    files[`node_modules/${name}/package.json`] = JSON.stringify({ name, version: '1.0.0' })
    files[`node_modules/${name}/index.js`] = runtime(name, ['createElement'])
    files[`node_modules/${name}/jsx-runtime.js`] = runtime(name, ['jsx', 'jsxs'])
    files[`node_modules/${name}/jsx-dev-runtime.js`] = runtime(name, ['jsxDEV'])
  }
  for (const [name, content] of Object.entries(files)) {
    mkdirSync(dirname(join(directory, name)), { recursive: true })
    writeFileSync(join(directory, name), content)
  }
  return directory
}
const config = (compilerOptions: object) => JSON.stringify({ compilerOptions })

function run(cwd: string, file = 'a.tsx', env: Record<string, string> = {}): any {
  const { stdout, stderr } = Bun.spawnSync([process.execPath, file], { cwd, env: { ...process.env, NODE_ENV: undefined, ...env } as any })
  const lines = stdout.toString().trim().split('\n').filter(Boolean).map(line => JSON.parse(line))
  if (lines.length === 0) throw new Error(stderr.toString())
  return lines.length === 1 ? lines[0] : lines
}

describe('JSX', () => {
  test('means what React says it means', () => {
    const elements: [string, any][] = [
      ['<p a="1" data-x={2} xlink:href="z" b c="it&apos;s \\n" />', ['p', { 'a': '1', 'data-x': 2, 'xlink:href': 'z', 'b': true, 'c': 'it\'s \\n' }]],
      ['<p>  hello   world  </p>', ['p', { children: '  hello   world  ' }]],
      ['<p>\n  one\n  two &copy; &#65;&#x42; &no;\n\n  {x} tail\n</p>', ['p', { children: ['one two \u00A9 AB &no;', 'X', ' tail'] }]],
      ['<p>{/* nothing */}</p>', ['p', {}]],
      ['<p>{}{x}</p>', ['p', { children: 'X' }]],
      ['<p>{...[1, 2]}</p>', ['p', { children: [1, 2] }]],
      ['<p {...s} q />', ['p', { s: 1, q: true }]],
      ['<o.A />', ['member', {}]],
      ['<my-el />', ['my-el', {}]],
      ['<svg:path />', ['svg:path', {}]],
      ['<Comp $x={1} />', ['Comp', { $x: 1 }]],
      ['<p>"q" \'r\' \\n `t` é 😀</p>', ['p', { children: '"q" \'r\' \\n `t` é 😀' }]],
      ['<p a="l1\n  l2" />', ['p', { a: 'l1\n  l2' }]],
    ]
    const directory = project({
      'tsconfig.json': config({ jsx: 'react-jsx' }),
      'a.tsx': `const x = 'X', s = { s: 1 }, o = { A: 'member' }; function Comp() {}\n${elements.map(([code]) => `console.log(JSON.stringify((${code}).slice(1)))`).join('\n')}`,
    })
    expect(run(directory)).toEqual(elements.map(([, expected]) => expected))
  })
  test('passes the key on its own, unless a spread may bring one', () => {
    const directory = project({
      'tsconfig.json': config({ jsx: 'react-jsx' }),
      'a.tsx': `const s = { p: 1 }
        console.log(JSON.stringify([<p key="k" a={1}>t</p>, <p key="k" {...s} />, <p {...s} key="k">t</p>]))`,
    })
    expect(run(directory)).toEqual([['react:jsx', 'p', { a: 1, children: 't' }, 'k'], ['react:jsx', 'p', { p: 1 }, 'k'], ['react:createElement', 'p', { p: 1, key: 'k' }, 't']])
  })
  test('uses the runtime the project asks for', () => {
    const source = 'const jsx = 1, _jsx = 2; console.log(JSON.stringify([<a>{jsx}</a>, <><i />{_jsx}</>]))'
    const first = (options: object | undefined, env = {}) => run(project({ 'a.tsx': source, ...(options && { 'tsconfig.json': config(options) }) }), 'a.tsx', env)[0]
    expect(first(undefined)).toEqual(['react:jsxDEV', 'a', { children: 1 }, false])
    expect(first({ jsx: 'preserve', jsxImportSource: 'other' })).toEqual(['other:jsxDEV', 'a', { children: 1 }, false])
    expect(first({ jsx: 'react-jsx' })).toEqual(['react:jsx', 'a', { children: 1 }])
    expect(first({ jsxImportSource: 'other' }, { NODE_ENV: 'production' })).toEqual(['other:jsx', 'a', { children: 1 }])
  })
  test('has classic factories', () => {
    const source = 'const h = (...a: any[]) => ["h", ...a], F = "F"; console.log(JSON.stringify(<><a b="1">{1}{2}</a></>))'
    const directory = project({ 'a.tsx': source, 'tsconfig.json': config({ jsx: 'react', jsxFactory: 'h', jsxFragmentFactory: 'F' }) })
    expect(run(directory)).toEqual(['h', 'F', null, ['h', 'a', { b: '1' }, 1, 2]])
  })
  test('listens to the comments a file opens with', () => {
    const directory = project({
      'a.tsx': '/** @jsxImportSource other */\nconsole.log(JSON.stringify(<a />))',
      'b.tsx': '/** @jsxRuntime classic @jsx h */\nconst h = (...a: any[]) => ["h", ...a]\nconsole.log(JSON.stringify(<a />))',
    })
    expect(run(directory)).toEqual(['other:jsxDEV', 'a', {}, false])
    expect(run(directory, 'b.tsx')).toEqual(['h', 'a', null])
  })
  test('works in .js and .jsx, across modules', () => {
    const directory = project({
      'a.js': 'import { b } from "./b.jsx"; export const a = () => <a>{b()}</a>; console.log(JSON.stringify(a()))',
      'b.jsx': 'export function b() { return <b /> }',
    })
    expect(run(directory, 'a.js')).toEqual(['react:jsxDEV', 'a', { children: ['react:jsxDEV', 'b', {}, false] }, false])
  })
  test('says so when the runtime is missing', () => {
    const directory = project({ 'a.jsx': 'console.log(<a />)' })
    rmSync(join(directory, 'node_modules'), { recursive: true })
    const { exitCode, stderr } = Bun.spawnSync([process.execPath, '--no-install', 'a.jsx'], { cwd: directory })
    expect(exitCode).toBe(1)
    expect(stderr.toString()).toContain('react/jsx-dev-runtime')
  })
})

describe('JSX in Bun.build', () => {
  const directory = project({
    'near/a.tsx': 'console.log(JSON.stringify(<a>{1}</a>))',
    'near/tsconfig.json': config({ jsxImportSource: 'other' }),
    'far/a.tsx': 'console.log(JSON.stringify(<a {...{ p: 1 }} key="k" />))',
    'far/b.tsx': 'console.log(JSON.stringify(<b />))',
  })
  async function built(options: any): Promise<any> {
    const result = await Bun.build({ target: 'bun', ...options })
    expect(result.success).toBe(true)
    writeFileSync(join(directory, 'out.js'), await result.outputs[0].text())
    return run(directory, 'out.js')
  }
  test('takes the settings closest to each file', async () => {
    expect(await built({ entrypoints: [join(directory, 'near/a.tsx')] })).toEqual(['other:jsxDEV', 'a', { children: 1 }, false])
    expect(await built({ entrypoints: [join(directory, 'far/a.tsx')] })).toEqual(['react:createElement', 'a', { p: 1, key: 'k' }])
  })
  test('takes from the options what no tsconfig says', async () => {
    const jsx = { runtime: 'automatic', importSource: 'react', development: false }
    expect(await built({ entrypoints: [join(directory, 'near/a.tsx')], jsx })).toEqual(['other:jsx', 'a', { children: 1 }])
    expect(await built({ entrypoints: [join(directory, 'far/b.tsx')], jsx: { ...jsx, importSource: 'other' } })).toEqual(['other:jsx', 'b', {}])
  })
})
