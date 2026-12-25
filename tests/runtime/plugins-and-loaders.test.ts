import { afterAll, afterEach, describe, expect, test } from 'bun:test'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const directory = mkdtempSync(join(tmpdir(), 'home-loaders-'))
afterAll(() => rmSync(directory, { recursive: true, force: true }))
const file = (name: string, source: string) => {
  const path = join(directory, name)
  writeFileSync(path, source)
  return path
}

describe('Bun.plugin', () => {
  afterEach(() => Bun.plugin.clearAll())

  test('onLoad supplies modules for matching files', async () => {
    Bun.plugin({ name: 'shout', setup(build) {
      build.onLoad({ filter: /\.shout$/ }, async ({ path }) => ({ contents: `export default ${JSON.stringify((await Bun.file(path).text()).toUpperCase())}`, loader: 'js' }))
      build.onLoad({ filter: /\.numbers$/ }, () => ({ exports: { one: 1, default: [1] }, loader: 'object' }))
    } })
    expect((await import(file('a.shout', 'hello'))).default).toBe('HELLO')
    const numbers = await import(file('a.numbers', ''))
    expect(numbers.one).toBe(1)
    expect(numbers.default).toEqual([1])
  })

  test('onResolve redirects, and namespaces hold virtual files', async () => {
    const target = file('target.ts', 'export const value: number = 7')
    Bun.plugin({ name: 'virtual', setup(build) {
      build.onResolve({ filter: /^redirected\.x$/ }, () => ({ path: target }))
      build.onLoad({ filter: /.*/, namespace: 'made' }, ({ path }) => ({ contents: `export const name: string = ${JSON.stringify(path)}`, loader: 'ts' }))
      build.module('entirely-virtual', () => ({ exports: { yes: true }, loader: 'object' }))
    } })
    // @ts-expect-error Supplied by the plugin.
    expect((await import('redirected.x')).value).toBe(7)
    // @ts-expect-error Supplied by the plugin.
    expect((await import('made:thing')).name).toBe('thing')
    // @ts-expect-error Supplied by the plugin.
    expect((await import('entirely-virtual')).yes).toBe(true)
  })

  test('definitions are checked', () => {
    expect(() => Bun.plugin(undefined as any)).toThrow('plugin needs an object as first argument')
    expect(() => Bun.plugin({ name: 'x' } as any)).toThrow('plugin needs a setup() function')
  })
})

describe('imports that are not JavaScript', () => {
  const run = (source: string, name = 'main.ts') => {
    file(name, source)
    const child = Bun.spawnSync([process.execPath, name], { cwd: directory, stdin: 'ignore' })
    return child.stdout.toString() + child.stderr.toString()
  }
  test('are loaded by extension', () => {
    file('data.json', '{"a":[1]}')
    file('data.toml', 'b = 2\n[c]\nd = "x"')
    file('data.yaml', 'e:\n  - 3\n')
    file('data.jsonc', '{ /* note */ "f": 4, }')
    file('notes.txt', 'text\n')
    file('query.sql', 'select 1')
    expect(run(`import json, { a } from './data.json'; import toml, { b } from './data.toml'; import yaml from './data.yaml'; import jsonc from './data.jsonc'; import text from './notes.txt'; import path from './query.sql';
      console.log(JSON.stringify([json, a, toml, b, yaml, jsonc, text, path.endsWith('/query.sql')]));`)).toBe(
      `${JSON.stringify([{ a: [1] }, [1], { b: 2, c: { d: 'x' } }, 2, { e: [3] }, { f: 4 }, 'text\n', true])}\n`)
  })
  test('take their type from the attribute', () => {
    file('code.js', 'export default 1')
    file('settings.conf', '{"x":1}')
    file('asset.js', 'export default 2')
    expect(run(`import text from './code.js' with { type: 'text' }; import code from './code.js'; import conf from './settings.conf' with { type: 'json' };
      const file = await import('./asset.js', { with: { type: 'file' } }); console.log(JSON.stringify([text, code, conf, file.default.endsWith('/asset.js')]));`)).toBe(
      `${JSON.stringify(['export default 1', 1, { x: 1 }, true])}\n`)
  })
})
