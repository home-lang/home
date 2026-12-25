import { afterAll, describe, expect, test } from 'bun:test'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'

const root = mkdtempSync(join(tmpdir(), 'home-runner-'))
afterAll(() => rmSync(root, { recursive: true, force: true }))
let count = 0
function project(files: Record<string, string>) {
  const directory = join(root, String(count++))
  for (const [name, source] of Object.entries(files)) {
    mkdirSync(dirname(join(directory, name)), { recursive: true })
    writeFileSync(join(directory, name), source)
  }
  return directory
}
function run(cwd: string, args: string[], env: Record<string, string> = {}) {
  const { CLAUDECODE, AGENT, CI, NODE_ENV, ...inherited } = process.env
  const result = Bun.spawnSync([process.execPath, ...args], { cwd, env: { ...inherited, ...env } as Record<string, string>, stdin: 'ignore' })
  const stdout = result.stdout.toString(), stderr = result.stderr.toString()
  return { code: result.exitCode, stdout, stderr, all: stdout + stderr, log: stdout.split('\n').filter(line => line.startsWith('> ')).map(line => line.slice(2)) }
}
const counts = (text: string) => Object.fromEntries([...text.matchAll(/^\s*(\d+) (pass|fail|skip|todo)$/gm)].map(match => [match[2], Number(match[1])]))
const HEAD = `import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, test } from 'bun:test'; const log = text => console.log('> ' + text);\n`

describe('running', () => {
  test('tests and hooks run in the order they are written', () => {
    const cwd = project({ 'a.test.ts': `${HEAD}
      beforeAll(() => log('all')); afterAll(() => log('done')); beforeEach(() => log('each')); afterEach(() => log('after'));
      describe('one', () => { beforeAll(() => log('one all')); beforeEach(() => log('one each')); test('x', () => log('x')); afterAll(() => log('one done')); });
      test('middle', () => log('middle'));
      describe('two', () => { test('y', () => log('y')); });` })
    const { code, log } = run(cwd, ['test', './a.test.ts'])
    expect(code).toBe(0)
    expect(log).toEqual(['all', 'one all', 'each', 'one each', 'x', 'after', 'one done', 'each', 'middle', 'after', 'each', 'y', 'after', 'done'])
  })

  test('timeouts, retries and repeats', () => {
    const cwd = project({ 'a.test.ts': `${HEAD}
      test('slow', async () => { await Bun.sleep(400); }, 10);
      let tries = 0; test('retried', () => { log('try ' + ++tries); expect(tries).toBe(3); }, { retry: 3 });
      let runs = 0; test('repeated', () => { log('run ' + ++runs); }, { repeats: 2 });` })
    const { code, log, all } = run(cwd, ['test', './a.test.ts'])
    expect(code).toBe(1)
    expect(log).toEqual(['try 1', 'try 2', 'try 3', 'run 1', 'run 2', 'run 3'])
    expect(all).toContain('timed out after 10ms')
    expect(counts(all)).toMatchObject({ pass: 2, fail: 1 })
  })

  test('only, skip, todo and failing', () => {
    const cwd = project({
      'only.test.ts': `${HEAD} test('a', () => log('a')); test.only('b', () => log('b')); describe.only('c', () => { test('d', () => log('d')); });`,
      'kinds.test.ts': `${HEAD} test.skip('a', () => log('a')); test.todo('b', () => log('b')); test.failing('c', () => { throw new Error('x'); }); test.failing('d', () => {});`,
    })
    expect(run(cwd, ['test', './only.test.ts']).log).toEqual(['b', 'd'])
    const kinds = run(cwd, ['test', './kinds.test.ts'])
    expect(kinds.log).toEqual([])
    expect(counts(kinds.all)).toEqual({ pass: 1, skip: 1, todo: 1, fail: 1 })
    expect(run(cwd, ['test', './only.test.ts'], { CI: 'true' }).code).toBe(1)
  })

  test('selecting by name', () => {
    const cwd = project({ 'a.test.ts': `${HEAD} describe('d1', () => { test('a', () => log('a')); test('b', () => log('b')); });` })
    expect(run(cwd, ['test', '-t', 'd1 a$', './a.test.ts']).log).toEqual(['a'])
    const none = run(cwd, ['test', '-t', 'nomatch', './a.test.ts'])
    expect(none.code).toBe(1)
    expect(none.all).toContain('regex "nomatch" matched 0 tests')
  })

  test('each names its tests from their values', () => {
    const cwd = project({ 'a.test.ts': `${HEAD} test.each([[1, 'x'], [2, 'y']])('%i is %s', (n, s) => log(n + s)); test.each([{ a: 5 }])('has $a', row => log(row.a));` })
    const { log, all } = run(cwd, ['test', './a.test.ts'])
    expect(log).toEqual(['1x', '2y', '5'])
    for (const name of ['1 is x', '2 is y', 'has 5']) expect(all).toContain(name)
  })
})

describe('files', () => {
  const files = { 'a.test.ts': `${HEAD} test('a', () => log('a'));`, 'sub/b_spec.js': `require('bun:test').test('b', () => console.log('> b'));`, 'c.ts': `${HEAD} test('c', () => log('c'));`, 'node_modules/x/d.test.ts': `${HEAD} test('d', () => log('d'));` }
  test('are found by name, or given by path', () => {
    const cwd = project(files)
    expect(run(cwd, ['test']).log.sort()).toEqual(['a', 'b'])
    expect(run(cwd, ['test', 'sub']).log).toEqual(['b'])
    expect(run(cwd, ['test', './c.ts']).log).toEqual(['c'])
    expect(run(cwd, ['test', 'zzz']).code).toBe(1)
  })
  test('--rerun-each and --bail', () => {
    const cwd = project({ 'a.test.ts': `${HEAD} let n = 0; test('a', () => log(++n));`, 'b.test.ts': `${HEAD} test('x', () => { log('x'); throw 1; }); test('y', () => log('y'));` })
    expect(run(cwd, ['test', '--rerun-each=3', './a.test.ts']).log).toHaveLength(3)
    expect(run(cwd, ['test', '--bail', './b.test.ts']).log).toEqual(['x'])
  })
})

describe('bunfig.toml', () => {
  test('preloads run before the program; tests only take those of [test] or the command line', () => {
    const cwd = project({
      'bunfig.toml': `preload = ["./top.ts"]\n`, 'top.ts': `globalThis.top = 'top'; console.log('> top');`, 'cli.ts': `console.log('> cli');`,
      'main.ts': `console.log('> main ' + globalThis.top);`, 'a.test.ts': `${HEAD} test('a', () => log('test ' + globalThis.top));`,
    })
    expect(run(cwd, ['main.ts']).log).toEqual(['top', 'main top'])
    expect(run(cwd, ['--preload', './cli.ts', 'main.ts']).log).toEqual(['top', 'cli', 'main top'])
    expect(run(cwd, ['test', './a.test.ts']).log).toEqual(['test undefined'])
    expect(run(cwd, ['test', '--preload', './top.ts', './a.test.ts']).log).toEqual(['top', 'test top'])
    const missing = run(cwd, ['-r', './nope.ts', 'main.ts'])
    expect(missing.code).toBe(1)
    expect(missing.stderr).toContain('preload not found "./nope.ts"')
  })
  test('[test] has its own preload, root and hooks for every file', () => {
    const cwd = project({
      'bunfig.toml': `preload = ["./top.ts"]\n[test]\nroot = "tests"\npreload = ["./setup.ts"]\n`, 'top.ts': `console.log('> top');`,
      'setup.ts': `import { beforeEach } from 'bun:test'; console.log('> setup ' + process.env.NODE_ENV); beforeEach(() => console.log('> each'));`,
      'tests/a.test.ts': `${HEAD} test('a', () => log('a'));`, 'other.test.ts': `${HEAD} test('o', () => log('o'));`,
    })
    expect(run(cwd, ['test']).log).toEqual(['setup test', 'each', 'a'])
  })
})

describe('snapshots', () => {
  const source = `import { expect, test } from 'bun:test'
test('values', () => {
  expect({ b: [1, 'x'], a: new Map([['k', new Date(0)]]), n: null }).toMatchSnapshot()
  expect(new Uint8Array([1])).toMatchSnapshot('named')
})
test('inline', () => {
  expect({ a: 1 }).toMatchInlineSnapshot()
  expect('text').toMatchInlineSnapshot(\`"text"\`)
})
`
  test('are written once, then compared, then updated', () => {
    const cwd = project({ 'a.test.ts': source })
    const path = join(cwd, '__snapshots__/a.test.ts.snap')
    expect(run(cwd, ['test', './a.test.ts']).code).toBe(0)
    expect(readFileSync(path, 'utf8')).toBe(`// Bun Snapshot v1, https://bun.sh/docs/test/snapshots

exports[\`values 1\`] = \`
{
  "a": 
Map {
    "k" => 1970-01-01T00:00:00.000Z,
  }
,
  "b": [
    1,
    "x",
  ],
  "n": null,
}
\`;

exports[\`values: named 1\`] = \`
Uint8Array [
  1,
]
\`;
`)
    const written = readFileSync(join(cwd, 'a.test.ts'), 'utf8')
    expect(written).toContain('toMatchInlineSnapshot(`\n    {\n      "a": 1,\n    }\n  `)')
    expect(run(cwd, ['test', './a.test.ts']).code).toBe(0)
    writeFileSync(join(cwd, 'a.test.ts'), written.replace('b: [1', 'b: [2').replace('{ a: 1 }', '{ a: 2 }'))
    expect(counts(run(cwd, ['test', './a.test.ts']).all)).toMatchObject({ fail: 2 })
    expect(run(cwd, ['test', '-u', './a.test.ts']).code).toBe(0)
    expect(readFileSync(path, 'utf8')).toContain('    2,\n')
    expect(readFileSync(join(cwd, 'a.test.ts'), 'utf8')).toContain('"a": 2')
  })
  test('are not created in CI', () => {
    const cwd = project({ 'a.test.ts': source })
    expect(run(cwd, ['test', './a.test.ts'], { CI: 'true' }).code).toBe(1)
    const path = join(cwd, '__snapshots__/a.test.ts.snap')
    expect(existsSync(path) ? readFileSync(path, 'utf8') : '').not.toContain('exports[')
    expect(readFileSync(join(cwd, 'a.test.ts'), 'utf8')).toBe(source)
  })
})
